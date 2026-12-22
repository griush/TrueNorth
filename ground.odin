package fsim

import "base:intrinsics"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "earth"
import "forge:gpu"
import "terrain"

/*
Real terrain: the whole Earth with little detail, which is part of the game, and region files in `data/`. See package terrain for how the Earth is divided in tiles.

Each frame we start with the largest tiles, and replace every tile that is close by the 4 more detailed ones
inside it, and so on. This "level of detail" makes triangles about equally large on the screen, near and far.

Tiles are read from disk by other threads, so that flying never waits for them. Until the detailed ones are
there, we draw the coarse one.
*/
Ground :: struct {
	device:   ^gpu.Device,
	pipeline: gpu.Pipeline,
	indices:  gpu.Buffer,
	regions:  [dynamic]terrain.Region, // the first is the whole Earth

	// Memory for a fixed number of tiles. When it's full, the one that was not needed for longest makes room.
	buffer:   gpu.Buffer, // of Terrain_Tile
	slots:    []Slot,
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

// A height every 5 km. Made by `build/terrain world`.
WORLD := #load("assets/world.terrain")

SLOTS          :: 1024 // 145 MB of memory on the graphics card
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
	heights:       terrain.Heights,
	_:             u16, // the shader reads heights in pairs, and their number is odd
}

Terrain_Constants :: struct {
	frame:  gpu.Address,
	tile:   gpu.Address,
	center: [3]f32,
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

ground_create :: proc(ground: ^Ground, device: ^gpu.Device, color_format: gpu.Format) -> gpu.Error {
	ground.device = device
	ground_open_regions(ground)

	ground.pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/terrain.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {color_format},
		depth_format   = .D32_Float,
		depth_write    = true,
		depth_compare  = .Greater,
	}) or_return

	indices := ground_indices()
	defer delete(indices)
	ground.indices = gpu.buffer_create(device, len(indices) * size_of(u32)) or_return
	copy(gpu.buffer_bytes(device, ground.indices), mem.slice_to_bytes(indices))

	ground.buffer = gpu.buffer_create(device, SLOTS * size_of(Terrain_Tile)) or_return
	ground.slots  = make([]Slot, SLOTS)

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
	for &region in ground.regions { terrain.region_close(&region) }
	delete(ground.regions)
	delete(ground.slots)
	delete(ground.loaded)
	delete(ground.draws)
	delete(ground.queue)
}

ground_open_regions :: proc(ground: ^Ground) {
	world, world_err := terrain.region_open_memory(WORLD)
	assert(world_err == nil, "assets/world.terrain is broken")
	append(&ground.regions, world)

	files, err := os.read_all_directory_by_path("data", context.temp_allocator)
	if err != nil { return } // nobody generated any terrain, which is fine
	for file in files {
		if !strings.has_suffix(file.name, ".terrain") { continue }
		region, region_err := terrain.region_open(file.fullpath)
		if region_err != nil {
			log.errorf("Cannot use %s: %v", file.fullpath, region_err)
			continue
		}
		log.infof("Terrain: %s, %d tiles", file.name, len(region.tiles))
		append(&ground.regions, region)
	}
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

// The tile in a slot, in memory of the graphics card: fine to write, but slow to read more than a few numbers.
ground_tile :: proc(ground: ^Ground, slot: int) -> ^Terrain_Tile {
	return &([^]Terrain_Tile)(raw_data(gpu.buffer_bytes(ground.device, ground.buffer)))[slot]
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

// Runs on the loader threads.
@(private="file")
ground_loader :: proc(ground: ^Ground) {
	tile := new(Terrain_Tile)
	defer free(tile)
	for {
		index: int
		{
			sync.guard(&ground.mutex)
			for len(ground.queue) == 0 && !ground.quit { sync.cond_wait(&ground.wake, &ground.mutex) }
			if ground.quit { return }
			index = pop_front(&ground.queue)
		}

		slot := &ground.slots[index]
		if err := ground_load(ground, slot, tile); err != nil {
			log.errorf("Cannot load terrain tile %v: %v", slot.tile, err)
			intrinsics.atomic_store(&slot.state, .Failed)
		} else {
			mem.copy_non_overlapping(ground_tile(ground, index), tile, size_of(Terrain_Tile))
			intrinsics.atomic_store(&slot.state, .Ready) // last, as from now on others read it
		}
		free_all(context.temp_allocator)
	}
}

@(private="file")
ground_load :: proc(ground: ^Ground, slot: ^Slot, out: ^Terrain_Tile) -> terrain.Error {
	// Large tiles can be in several regions, each with another part of them.
	header: terrain.Header
	parts := 0
	for region in ground.regions {
		if slot.tile not_in region.tiles { continue }
		if parts == 0 {
			header = region.header
			terrain.region_read_tile(region, slot.tile, &out.heights) or_return
		} else {
			other := new(terrain.Heights, context.temp_allocator)
			terrain.region_read_tile(region, slot.tile, other) or_return
			for &h, i in out.heights {
				if h == terrain.NO_DATA {
					h = terrain.height_to_sample(header, terrain.sample_to_height(region.header, other[i]))
				}
			}
		}
		parts += 1
	}
	if slot.tile.level > terrain.WORLD_MAX_LEVEL {
		ground_blend_with_world(ground, header, slot.tile, &out.heights) or_return
	}

	lowest, highest := terrain.NO_DATA, u16(0)
	for h in out.heights {
		if h != terrain.NO_DATA { lowest, highest = min(lowest, h), max(highest, h) }
	}
	low, high := 0.0, 0.0
	if lowest <= highest {
		low, high = terrain.sample_to_height(header, lowest), terrain.sample_to_height(header, highest)
	}

	middle := terrain.tile_location(slot.tile, terrain.QUADS / 2)
	middle.height = (low + high) / 2
	slot.center = earth.position(middle)
	slot.radius = 0
	for y in 0..<TILE_POINTS {
		for x in 0..<TILE_POINTS {
			position := earth.position(terrain.tile_location(slot.tile, {f64(x), f64(y)} * QUADS_PER_CELL))
			up       := earth.axes(position).up
			i        := y * TILE_POINTS + x
			out.positions[i] = vec3_f32(position - slot.center)
			out.ups[i]       = vec3_f32(up)
			slot.radius = max(slot.radius,
				linalg.distance(position + up * low,  slot.center),
				linalg.distance(position + up * high, slot.center),
			)
		}
	}

	spacing := terrain.level_spacing(slot.tile.level)
	out.height_offset = header.height_offset
	out.height_scale  = header.height_scale
	out.skirt         = f32(spacing * 2) // enough for slopes of 45 degrees, next to a tile that is one level coarser
	slot.radius      += spacing * 2
	return nil
}

/*
Regions end somewhere, and the world outside of them is much coarser: without this there would be cliffs all
around them. So over the last BLEND_DISTANCE before the edge, the region changes gradually into the world.
Where the region has no data at all, it's only the world.
*/
BLEND_DISTANCE :: 10_000 // m

@(private="file")
ground_blend_with_world :: proc(ground: ^Ground, header: terrain.Header, tile: terrain.Tile, heights: ^terrain.Heights) -> terrain.Error {
	// Most tiles are not near an edge. Checking that at some points is enough, as areas are rectangles.
	needed := slice.contains(heights[:], terrain.NO_DATA)
	STEP :: terrain.QUADS / 8
	for y := 0; y <= terrain.QUADS && !needed; y += STEP {
		for x := 0; x <= terrain.QUADS && !needed; x += STEP {
			needed = ground_edge_distance(ground, terrain.tile_location(tile, {f64(x), f64(y)})) < BLEND_DISTANCE
		}
	}
	if !needed { return nil }

	levels := tile.level - terrain.WORLD_MAX_LEVEL
	parent := terrain.Tile{tile.face, terrain.WORLD_MAX_LEVEL, tile.x >> levels, tile.y >> levels}
	corner := [2]f64{f64(tile.x - (parent.x << levels)), f64(tile.y - (parent.y << levels))} * terrain.QUADS
	size   := f64(u32(1) << levels) // of a sample of the parent, in our samples

	world         := ground.regions[0]
	world_heights := new(terrain.Heights, context.temp_allocator)
	terrain.region_read_tile(world, parent, world_heights) or_return
	// 1 for land and 0 for sea. In between we need to know where the coast is, as in terrain.slang.
	land := new(terrain.Heights, context.temp_allocator)
	for &l, i in land { l = 1 if terrain.sample_to_height(world.header, world_heights[i]) != 0 else 0 }
	LAND :: terrain.Header{height_offset = 0, height_scale = 1}

	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			sample := &heights[terrain.sample_index(x, y)]
			here   := [2]f64{f64(x), f64(y)}
			amount := 0.0 // of the region
			if sample^ != terrain.NO_DATA {
				amount = math.smoothstep(0.0, 1.0, ground_edge_distance(ground, terrain.tile_location(tile, here)) / BLEND_DISTANCE)
				if amount == 1 { continue }
			}

			// At the coast this goes down to 0, or it would be a cliff.
			in_parent    := (corner + here) / size
			above_coast  := clamp(terrain.height_in_tile(LAND, land, in_parent) * 2 - 1, 0, 1)
			world_height := terrain.height_in_tile(world.header, world_heights, in_parent) * above_coast
			height       := world_height
			if amount > 0 {
				region_height := terrain.sample_to_height(header, sample^)
				height = math.lerp(world_height, region_height, amount)
				if (region_height if amount > 0.5 else world_height) == 0 { height = 0 } // stays sea
			}
			sample^ = terrain.height_to_sample(header, height)
		}
	}
	return nil
}

// How far a place is from the nearest edge of the regions, in meters. 0 if it's not in any. Where two regions touch,
// there is no edge.
@(private="file")
ground_edge_distance :: proc(ground: ^Ground, place: earth.Location) -> f64 {
	METERS :: 111_200 // per degree
	here  := [2]f64{math.to_degrees(place.longitude), math.to_degrees(place.latitude)}
	scale := [2]f64{METERS * math.cos(place.latitude), METERS}

	nearest := math.inf_f64(1)
	for axis in 0..<2 {
		for side in ([2]f64{-1, 1}) {
			// Go in this direction until we leave all areas.
			at := here
			for {
				further := false
				for region in ground.regions[1:] {
					a := region.header.area
					low, high := [2]f64{a.west, a.south}, [2]f64{a.east, a.north}
					if at.x < low.x || at.y < low.y || at.x > high.x || at.y > high.y { continue }
					edge := high[axis] if side > 0 else low[axis]
					if (edge - at[axis]) * side > 0 {
						at[axis] = edge
						further  = true
					}
				}
				if !further || abs(at[axis] - here[axis]) * scale[axis] >= BLEND_DISTANCE { break }
			}
			nearest = min(nearest, abs(at[axis] - here[axis]) * scale[axis])
		}
	}
	return nearest
}

// Height of the ground above the sea at this place, from the most detailed tile in memory. Not ok if there is
// none: then it's the open sea, or not loaded yet.
@(require_results)
ground_height :: proc(ground: ^Ground, position: [3]f64) -> (height: f64, ok: bool) #optional_ok {
	location := earth.location(position)
	for level := i32(terrain.MAX_LEVEL); level >= 0; level -= 1 {
		tile, sample := terrain.tile_at(location, u8(level))
		index := ground.loaded[tile] or_continue
		if intrinsics.atomic_load(&ground.slots[index].state) != .Ready { continue }

		data := ground_tile(ground, index)
		header := terrain.Header{height_offset = data.height_offset, height_scale = data.height_scale}
		height = terrain.height_in_tile(header, &data.heights, sample)
		if !math.is_nan(height) { return height, true }
	}
	return 0, false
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
		}
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed(cmd, ground.indices, draw.quadrant * QUADRANT_INDICES, count * QUADRANT_INDICES)
	}
}

// Valid until the end of the frame.
ground_status :: proc(ground: ^Ground) -> string {
	return fmt.tprintf("%d in use, %d loading", len(ground.loaded), ground.loading)
}
