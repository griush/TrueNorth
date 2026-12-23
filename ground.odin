package fsim

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:thread"
import "earth"
import "forge:gpu"
import "terrain"

/*
Real terrain: the whole Earth with little detail, which is part of the game, and region files in `data/`. See package terrain for how the Earth is divided in tiles.

Each frame we start with the largest tiles, and replace every tile that is close by the 4 more detailed ones
inside it, and so on. This "level of detail" makes triangles about equally large on the screen, near and far. Before a
tile is replaced, its shape slowly changes into that of the other, so you don't see it happen.

Tiles are read from disk by other threads, so that flying never waits for them. Then we copy a few per frame to
the graphics card. Until the detailed ones are there, we draw the coarse one. See also ground_loader.odin.
*/
Ground :: struct {
	device:   ^gpu.Device,
	pipeline: gpu.Pipeline,
	indices:  gpu.Buffer,
	regions:  [dynamic]terrain.Region, // the first is the whole Earth
	airports: Airports,

	// Memory for a fixed number of tiles. When it's full, the one that was not needed for longest makes room.
	slots:    []Slot,
	tiles:    []Terrain_Tile, // one for each slot
	buffer:   gpu.Buffer,     // a copy of `tiles`, on the graphics card
	uploads:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // room for UPLOADS_PER_FRAME tiles on their way there
	loaded:   map[terrain.Tile]int, // which slot. Also those that are still loading.
	loading:  int,
	frame:    int,
	draws:    [dynamic]Draw,

	threads:  [LOADER_THREADS]^thread.Thread,
	queue:    [dynamic]int, // slots to load. Only with `mutex`.
	mutex:    sync.Mutex,
	wake:     sync.Cond,
	quit:     bool,
}

SLOTS             :: 1024 // 490 MB, both on the graphics card and in normal memory
UPLOADS_PER_FRAME :: 8    // 3 MB

LOADER_THREADS :: 4
MAX_LOADING    :: 32   // at a time. When the view changes, we don't want to wait for a long queue of old tiles.

// A tile is replaced by more detailed ones when it's closer than this many times its width.
DETAIL_DISTANCE :: 1.2

Slot :: struct {
	tile:      terrain.Tile,
	state:     Slot_State, // atomic: loader threads change it too
	last_used: int,        // frame
	// A sphere around the whole tile.
	center:    [3]f64,
	radius:    f64,
}

Slot_State :: enum {
	Empty,
	Loading,
	Loaded, // in `tiles`, but not on the graphics card yet
	Ready,
	Failed, // could not be read. Stays like this, so that we don't try again every frame.
}

Draw :: struct {
	slot:     int,
	quadrant: int,
	distance: f64, // of the tile to the camera
}

// Must match shaders/terrain.slang, which explains it.
Terrain_Tile :: struct {
	positions:     [TILE_POINTS * TILE_POINTS][3]f32,
	ups:           [TILE_POINTS * TILE_POINTS][3]f32,
	height_offset: f32,
	height_scale:  f32,
	skirt:         f32,
	spacing:       f32,
	detail:        [TILE_POINTS * TILE_POINTS]f32,
	heights:       terrain.Heights,
	_:             u16, // the shader reads heights in pairs, and their number is odd
	cover:         terrain.Cover_Map,
	_:             [3]u8, // and this in groups of 4
	shore:         terrain.Shore,
	_:             [3]u8,
}

Terrain_Constants :: struct {
	frame:  gpu.Address,
	tile:   gpu.Address,
	center: [3]f32,
	switch_distance: f32,
	parent: gpu.Address,
	corner: [2]i32,
}

TILE_POINTS    :: 17
QUADS_PER_CELL :: terrain.QUADS / (TILE_POINTS - 1)

/*
Each tile is drawn in 4 quadrants, as sometimes only some of them have more detail. A quadrant is 128 x 128
quads, and a skirt: a wall straight down from its edges. Where a detailed tile meets a coarse one their edges
don't match exactly, and the skirts hide the gaps.
*/
QUADRANT_QUADS   :: terrain.QUADS / 2
QUADRANT_INDICES :: (QUADRANT_QUADS * QUADRANT_QUADS + 4 * QUADRANT_QUADS) * 6

ground_create :: proc(ground: ^Ground, device: ^gpu.Device) -> gpu.Error {
	ground.device = device
	ground_open_regions(ground)

	ground.pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/terrain.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {WORLD_FORMAT},
		depth_format   = .D32_Float,
		depth_write    = true,
		depth_compare  = .Greater,
	}) or_return

	indices := ground_indices()
	defer delete(indices)
	ground.indices = gpu.buffer_create(device, len(indices) * size_of(u32)) or_return
	copy(gpu.buffer_bytes(device, ground.indices), mem.slice_to_bytes(indices))

	ground.buffer = gpu.buffer_create(device, SLOTS * size_of(Terrain_Tile), gpu_only = true) or_return
	for &buffer in ground.uploads {
		buffer = gpu.buffer_create(device, UPLOADS_PER_FRAME * size_of(Terrain_Tile)) or_return
	}
	airports_create(&ground.airports, ground) or_return
	ground.slots = make([]Slot, SLOTS)
	ground.tiles = make([]Terrain_Tile, SLOTS)

	for &t in ground.threads {
		t = thread.create_and_start_with_poly_data(ground, ground_loader, context)
	}
	return nil
}

// Also needed when `ground_create` failed. The GPU must be done with it.
ground_destroy :: proc(ground: ^Ground) {
	sync.mutex_lock(&ground.mutex)
	ground.quit = true
	sync.mutex_unlock(&ground.mutex)
	sync.cond_broadcast(&ground.wake)
	for t in ground.threads {
		if t == nil { continue }
		thread.join(t)
		thread.destroy(t)
	}
	airports_destroy(&ground.airports)
	for &region in ground.regions { terrain.region_close(&region) }
	delete(ground.regions)
	delete(ground.slots)
	delete(ground.tiles)
	delete(ground.loaded)
	delete(ground.draws)
	delete(ground.queue)
}

ground_indices :: proc() -> []u32 {
	indices := make([dynamic]u32, 0, 4 * QUADRANT_INDICES)
	SKIRT :: u32(terrain.SAMPLES * terrain.SAMPLES) // added to the number of a vertex

	vertex :: proc(x, y: int) -> u32 { return u32(y * terrain.SAMPLES + x) }
	quad :: proc(indices: ^[dynamic]u32, a, b, c, d: u32) { append(indices, a, b, c, c, b, d) }

	for quadrant in 0..<4 {
		x0, y0 := quadrant % 2 * QUADRANT_QUADS, quadrant / 2 * QUADRANT_QUADS
		x1, y1 := x0 + QUADRANT_QUADS, y0 + QUADRANT_QUADS

		// In narrow strips, so that the GPU still remembers the vertices of the row before.
		STRIP :: 16
		for left := x0; left < x1; left += STRIP {
			for y in y0..<y1 {
				for x in left..<left + STRIP {
					quad(&indices, vertex(x, y), vertex(x + 1, y), vertex(x, y + 1), vertex(x + 1, y + 1))
				}
			}
		}
		for i in 0..<QUADRANT_QUADS {
			edges := [4][2]u32{
				{vertex(x0 + i, y0), vertex(x0 + i + 1, y0)},
				{vertex(x0 + i, y1), vertex(x0 + i + 1, y1)},
				{vertex(x0, y0 + i), vertex(x0, y0 + i + 1)},
				{vertex(x1, y0 + i), vertex(x1, y0 + i + 1)},
			}
			for e in edges { quad(&indices, e[0], e[1], e[0] + SKIRT, e[1] + SKIRT) }
		}
	}
	assert(len(indices) == 4 * QUADRANT_INDICES)
	return indices[:]
}

// Copies new tiles to the graphics card. Not all at once, as that would take longer than a frame.
ground_upload :: proc(ground: ^Ground, frame: gpu.Frame) {
	buffer := ground.uploads[frame.index]
	room   := ([^]Terrain_Tile)(raw_data(gpu.buffer_bytes(ground.device, buffer)))[:UPLOADS_PER_FRAME]
	count  := 0
	for &slot, i in ground.slots {
		if intrinsics.atomic_load(&slot.state) != .Loaded { continue }
		if count == len(room) { break }
		mem.copy_non_overlapping(&room[count], &ground.tiles[i], size_of(Terrain_Tile))
		gpu.cmd_copy_buffer(frame.cmd, buffer, count * size_of(Terrain_Tile), ground.buffer, i * size_of(Terrain_Tile), size_of(Terrain_Tile))
		slot.state = .Ready
		count += 1
	}
}

/*
Decides what to draw this frame, and starts loading what is missing. There is always full detail at `focus`,
for the plane to touch, even when the camera is far from it.
*/
ground_update :: proc(ground: ^Ground, camera: Camera, focus: [3]f64) {
	ground.frame += 1
	clear(&ground.draws)

	ground.loading = 0
	for &slot in ground.slots {
		if intrinsics.atomic_load(&slot.state) == .Loading { ground.loading += 1 }
	}

	focus_location := earth.location(focus)
	for face in terrain.Face {
		if slot, ready := ground_request(ground, {face = face}); ready {
			ground_visit(ground, slot, camera.position, focus_location)
		}
	}

	// Closest first: then the GPU can skip the pixels of what is behind it.
	slice.sort_by(ground.draws[:], proc(a, b: Draw) -> bool {
		if a.distance != b.distance { return a.distance < b.distance }
		return a.slot < b.slot if a.slot != b.slot else a.quadrant < b.quadrant
	})
}

@(private="file")
ground_visit :: proc(ground: ^Ground, index: int, camera: [3]f64, focus: earth.Location) {
	slot  := &ground.slots[index]
	tile  := slot.tile
	width := terrain.level_spacing(tile.level) * terrain.QUADS
	close := linalg.distance(slot.center, camera) - slot.radius < width * DETAIL_DISTANCE

	focus_tile, _ := terrain.tile_at(focus, tile.level + 1)
	for quadrant in 0..<4 {
		child := terrain.Tile{tile.face, tile.level + 1, tile.x * 2 + u32(quadrant % 2), tile.y * 2 + u32(quadrant / 2)}
		if (close || child == focus_tile) && ground_has(ground, child) {
			if child_slot, ready := ground_request(ground, child); ready {
				ground_visit(ground, child_slot, camera, focus)
				continue
			}
		}
		append(&ground.draws, Draw{index, quadrant, linalg.distance(slot.center, camera)})
	}
}

@(private="file")
ground_has :: proc(ground: ^Ground, tile: terrain.Tile) -> bool {
	for region in ground.regions {
		if tile in region.tiles { return true }
	}
	return false
}

// Where a tile is in memory. If it isn't there yet, starts loading it.
@(private="file")
ground_request :: proc(ground: ^Ground, tile: terrain.Tile) -> (index: int, ready: bool) {
	found: bool
	if index, found = ground.loaded[tile]; found {
		ground.slots[index].last_used = ground.frame
		return index, intrinsics.atomic_load(&ground.slots[index].state) == .Ready
	}
	if ground.loading >= MAX_LOADING { return }

	// The GPU may still be drawing the previous frames, so leave what those used alone.
	index = -1
	oldest := ground.frame - gpu.FRAMES_IN_FLIGHT
	for &slot, i in ground.slots {
		state := intrinsics.atomic_load(&slot.state)
		if state == .Empty {
			index = i
			break
		}
		if state != .Loading && slot.last_used < oldest {
			index, oldest = i, slot.last_used
		}
	}
	if index < 0 { return }

	slot := &ground.slots[index]
	if slot.state != .Empty { delete_key(&ground.loaded, slot.tile) }
	slot^ = {tile = tile, state = .Loading, last_used = ground.frame}
	ground.loaded[tile] = index
	ground.loading += 1

	sync.guard(&ground.mutex)
	append(&ground.queue, index)
	sync.cond_signal(&ground.wake)
	return index, false
}

// Height of the ground above the sea at this place, also on runways.
@(require_results)
ground_height :: proc(ground: ^Ground, position: [3]f64) -> (height: f64, ok: bool) #optional_ok {
	runway, on_it, near := runway_height(&ground.airports, position)
	if on_it { return runway, true } // whatever the terrain says, which may still be a coarse version
	height, ok = terrain_height(ground, position)
	if near { height, ok = max(height, runway) if ok else runway, true }
	return
}

// From the most detailed tile in memory. Not ok if there is none: then it's the open sea, or not loaded yet.
@(private="file")
terrain_height :: proc(ground: ^Ground, position: [3]f64) -> (height: f64, ok: bool) #optional_ok {
	location := earth.location(position)
	for level := i32(terrain.MAX_LEVEL); level >= 0; level -= 1 {
		tile, sample := terrain.tile_at(location, u8(level))
		index := ground.loaded[tile] or_continue
		state := intrinsics.atomic_load(&ground.slots[index].state)
		if state != .Ready && state != .Loaded { continue }

		data := &ground.tiles[index]
		header := terrain.Header{height_offset = data.height_offset, height_scale = data.height_scale}
		height = terrain.height_in_tile(header, &data.heights, sample)
		if !math.is_nan(height) { return height, true }
	}
	return 0, false
}

// Which way the ground faces, on average, below a plane.
ground_normal :: proc(ground: ^Ground, position: [3]f64) -> [3]f64 {
	DISTANCE :: 3 // m
	axes  := earth.axes(position)
	east  := ground_height(ground, position + axes.east  * DISTANCE) - ground_height(ground, position - axes.east  * DISTANCE)
	north := ground_height(ground, position + axes.north * DISTANCE) - ground_height(ground, position - axes.north * DISTANCE)
	return linalg.normalize(axes.up - axes.east * east / (2 * DISTANCE) - axes.north * north / (2 * DISTANCE))
}

ground_draw :: proc(ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	gpu.cmd_set_pipeline(cmd, ground.pipeline)
	tiles := gpu.buffer_address(ground.device, ground.buffer)

	// "Frustum culling": skip tiles that are completely outside of what the camera sees.
	axes   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	planes := [4][3]f64{ // the sides of the view, pointing outwards
		linalg.normalize( axes.right - axes.forward * extent.x),
		linalg.normalize(-axes.right - axes.forward * extent.x),
		linalg.normalize( axes.up    - axes.forward * extent.y),
		linalg.normalize(-axes.up    - axes.forward * extent.y),
	}

	// The Earth itself hides everything beyond the horizon. Measured in angles, as seen from its center.
	camera_radius := linalg.length(camera.position)
	camera_up     := camera.position / camera_radius
	HIGHEST       :: 9000 // m, Mount Everest
	beyond := math.acos(min(earth.POLE_RADIUS / camera_radius, 1)) + math.acos(f64(earth.POLE_RADIUS) / (earth.EQUATOR_RADIUS + HIGHEST))

	outer: for i := 0; i < len(ground.draws); {
		draw := ground.draws[i]
		count := 1 // draw neighboring quadrants together
		for i + count < len(ground.draws) && ground.draws[i + count] == {draw.slot, draw.quadrant + count, draw.distance} { count += 1 }
		i += count

		slot   := ground.slots[draw.slot]
		center := slot.center - camera.position
		for plane in planes {
			if linalg.dot(center, plane) > slot.radius { continue outer }
		}
		tile_distance := linalg.length(slot.center)
		tile_angle    := math.acos(clamp(linalg.dot(slot.center / tile_distance, camera_up), -1, 1))
		if tile_angle - math.asin(min(slot.radius / tile_distance, 1)) > beyond { continue }
		constants := Terrain_Constants{
			frame  = frame,
			tile   = tiles + gpu.Address(draw.slot * size_of(Terrain_Tile)),
			center = vec3_f32(center),
			switch_distance = max(f32),
		}
		// The one it's a part of is always in memory, as we came from it.
		if slot.tile.level > 0 {
			if parent, found := ground.loaded[terrain.tile_parent(slot.tile)]; found {
				constants.parent          = tiles + gpu.Address(parent * size_of(Terrain_Tile))
				constants.corner          = {i32(slot.tile.x % 2), i32(slot.tile.y % 2)} * terrain.QUADS
				constants.switch_distance = f32(terrain.level_spacing(slot.tile.level - 1) * terrain.QUADS * DETAIL_DISTANCE)
			}
		}
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed(cmd, ground.indices, draw.quadrant * QUADRANT_INDICES, count * QUADRANT_INDICES)
	}
}

/*
The terrain in a square, seen from straight above. `frame` has a camera like that, at `center`. Uses the pipeline that is set.
What we can't see on the screen counts too, as it can throw its shadow on what we do see.

Tiles with a lot more detail than one height every `pixel` meters are replaced by the larger ones that they are a part of.
*/
ground_draw_from_above :: proc(ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, center: [3]f64, axes: earth.Axes, half_size, pixel: f64) {
	tiles := gpu.buffer_address(ground.device, ground.buffer)
	drawn := make(map[Draw]bool, context.temp_allocator)
	for draw in ground.draws {
		draw := draw
		draw.distance = 0
		tile := ground.slots[draw.slot].tile
		for tile.level > 0 && terrain.level_spacing(tile.level) < pixel / 2 {
			quadrant := int(tile.x % 2 + tile.y % 2 * 2)
			tile = {tile.face, tile.level - 1, tile.x / 2, tile.y / 2}
			draw.slot, draw.quadrant = ground.loaded[tile] or_break, quadrant // always there, as we came from it
		}
		if draw in drawn { continue }
		drawn[draw] = true
		slot := ground.slots[draw.slot]
		from := slot.center - center
		if abs(linalg.dot(from, axes.east))  > half_size + slot.radius { continue }
		if abs(linalg.dot(from, axes.north)) > half_size + slot.radius { continue }
		// Not the other side of the Earth.
		if linalg.dot(from, axes.up) < -earth.POLE_RADIUS / 2 - slot.radius { continue }
		constants := Terrain_Constants{
			frame  = frame,
			tile   = tiles + gpu.Address(draw.slot * size_of(Terrain_Tile)),
			center = vec3_f32(from),
			switch_distance = max(f32),
		}
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed(cmd, ground.indices, draw.quadrant * QUADRANT_INDICES, QUADRANT_INDICES)
	}
}

// Valid until the end of the frame.
ground_status :: proc(ground: ^Ground) -> string {
	return fmt.tprintf("%d in use, %d loading", len(ground.loaded), ground.loading)
}
