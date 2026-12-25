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
Real terrain: the whole Earth with little detail, which is part of the game, and region files in `data/terrain`. See package terrain for
how the Earth is divided in tiles.

Each frame we start with the largest tiles, and replace every quarter of them that is close by a more detailed tile, and so on.
This "level of detail" makes triangles about equally large on the screen, near and far. Before a tile is replaced, its shape
slowly changes into that of the other, so you don't see it happen.

Tiles are read from disk by other threads, so that flying never waits for them. Then we copy a few per frame to
the graphics card. Until the detailed ones are there, we draw the coarse one. See also ground_loader.odin.
*/
Ground :: struct {
	device:   ^gpu.Device,
	pipeline: gpu.Pipeline,
	detail:   f64, // 1 is normal, see Graphics
	indices:  gpu.Buffer,
	starts:   [4 * QUADRANT_BLOCKS + 1]int, // of each block in `indices`
	regions:  [dynamic]terrain.Region, // the first is the whole Earth
	sea:      []u8, // what the first one reads from, if there is no file of the world
	airports: Airports,

	// Memory for a fixed number of tiles. When it's full, the one that was not needed for longest makes room.
	slots:    []Slot,
	tiles:    []Terrain_Tile, // one for each slot
	buffer:   gpu.Buffer,     // a copy of `tiles`, on the graphics card
	images:   []terrain.Tile_Colors, // the colors of each slot
	colors:   gpu.Texture,    // all of them next to each other, also on the graphics card
	uploads:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // room for UPLOADS_PER_FRAME tiles on their way there, and then for their colors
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

SLOTS             :: 1024 // 520 MB, both on the graphics card and in normal memory
UPLOADS_PER_FRAME :: 8    // 4 MB
COLORS_ROW        :: 32   // how many slots next to each other in `Ground.colors`

LOADER_THREADS :: 4
MAX_LOADING    :: 32   // at a time. When the view changes, we don't want to wait for a long queue of old tiles.

// A quadrant of a tile is replaced by a more detailed tile when it's closer than this many times the width of the whole tile.
DETAIL_DISTANCE :: 1.2

Slot :: struct {
	tile:      terrain.Tile,
	state:     Slot_State, // atomic: loader threads change it too
	last_used: int,        // frame
	center:    [3]f64,
	quadrants: [4]Sphere, // around each of its parts
	blocks:    [4 * QUADRANT_BLOCKS]Sphere, // and around the parts of those
}

Sphere :: struct {
	center: [3]f64,
	radius: f64,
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
	distance: f64, // to the camera
}

// Must match shaders/terrain.slang, which explains it.
Terrain_Tile :: struct {
	positions:     [TILE_POINTS * TILE_POINTS][3]f32,
	ups:           [TILE_POINTS * TILE_POINTS][3]f32,
	height_offset: f32,
	height_scale:  f32,
	skirt:         f32,
	spacing:       f32,
	colors:        [2]f32, // the corner of its part of `Ground.colors`, in pixels. Negative if it has none.
	detail:        [TILE_POINTS * TILE_POINTS]f32,
	heights:       terrain.Heights,
	_:             u16, // the shader reads heights in pairs, and their number is odd
	cover:         terrain.Cover_Map,
	_:             [3]u8, // and this in groups of 4
	shore:         terrain.Shore,
	_:             [3]u8,
}

Terrain_Constants :: struct {
	frame:           gpu.Address,
	tile:            gpu.Address,
	center:          [3]f32,
	switch_distance: f32,
	parent:          gpu.Address,
	corner:          [2]i32,
	origin:          [2]i32,
	quad:            f32,
	soft_scale:      f32,
	soft_colors:     [2]f32,
}

// Where a tile starts for `terrain_constants`, in units of UNIT_LEVEL. It starts again after PERIOD of them, as f32 is not exact with large numbers.
UNIT_LEVEL  :: 11
UNIT_PERIOD :: 4096 // 78 km

TILE_POINTS    :: 17
QUADS_PER_CELL :: terrain.QUADS / (TILE_POINTS - 1)

/*
Each tile is drawn in 4 quadrants, as sometimes only some of them have more detail. A quadrant is 128 x 128
quads, and a skirt: a wall straight down from its edges. Where a detailed tile meets a coarse one their edges
don't match exactly, and the skirts hide the gaps.

We choose how much detail there is per quadrant, but skip what is not on the screen in smaller blocks.
*/
QUADRANT_QUADS   :: terrain.QUADS / 2
QUADRANT_INDICES :: (QUADRANT_QUADS * QUADRANT_QUADS + 4 * QUADRANT_QUADS) * 6
BLOCK_QUADS      :: 32
BLOCK_ROW        :: QUADRANT_QUADS / BLOCK_QUADS // how many next to each other
QUADRANT_BLOCKS  :: BLOCK_ROW * BLOCK_ROW

ground_create :: proc(ground: ^Ground, device: ^gpu.Device) -> gpu.Error {
	ground.device = device
	ground_open_regions(ground)

	ground.pipeline = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/terrain.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_write   = true,
		depth_compare = .Greater,
		one_sided     = true, // the back of a mountain is always hidden by its front
	}) or_return

	indices: []u32
	indices, ground.starts = ground_indices()
	defer delete(indices)
	ground.indices = gpu.buffer_create_from(device, indices) or_return

	ground.buffer = gpu.buffer_create(device, SLOTS * size_of(Terrain_Tile), gpu_only = true) or_return
	for &buffer in ground.uploads {
		buffer = gpu.buffer_create(device, UPLOADS_PER_FRAME * (size_of(Terrain_Tile) + size_of(terrain.Tile_Colors))) or_return
	}
	ground.colors = gpu.texture_create(device, {
		size   = [2]int{COLORS_ROW, SLOTS / COLORS_ROW} * terrain.TILE_COLORS_SIZE,
		format = .BC1_Srgb,
	}) or_return
	airports_create(&ground.airports, ground) or_return
	ground.slots = make([]Slot, SLOTS)
	ground.tiles = make([]Terrain_Tile, SLOTS)
	ground.images = make([]terrain.Tile_Colors, SLOTS)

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
	delete(ground.sea)
	delete(ground.slots)
	delete(ground.tiles)
	delete(ground.images)
	delete(ground.loaded)
	delete(ground.draws)
	delete(ground.queue)
}

// All triangles of a tile, block after block. The last start is the end.
ground_indices :: proc() -> (all: []u32, starts: [4 * QUADRANT_BLOCKS + 1]int) {
	indices := make([dynamic]u32, 0, 4 * QUADRANT_INDICES)

	// Between vertices `a` and `b`. Seen from outside of the tile, `a` is on the left.
	skirt :: proc(indices: ^[dynamic]u32, a, b: [2]int) {
		SKIRT :: terrain.SAMPLES * terrain.SAMPLES // added to the number of a vertex
		i, j  := u32(a.y * terrain.SAMPLES + a.x), u32(b.y * terrain.SAMPLES + b.x)
		append(indices, i, j, i + SKIRT, i + SKIRT, j, j + SKIRT)
	}
	for block in 0..<len(starts) - 1 {
		low  := block_corner(block)
		high := low + BLOCK_QUADS
		append_grid(&indices, terrain.SAMPLES, low, high)
		for i in 0..<BLOCK_QUADS {
			if low.y  % QUADRANT_QUADS == 0 { skirt(&indices, {low.x + i + 1, low.y}, {low.x + i, low.y}) }
			if high.y % QUADRANT_QUADS == 0 { skirt(&indices, {low.x + i, high.y}, {low.x + i + 1, high.y}) }
			if low.x  % QUADRANT_QUADS == 0 { skirt(&indices, {low.x, low.y + i},  {low.x, low.y + i + 1}) }
			if high.x % QUADRANT_QUADS == 0 { skirt(&indices, {high.x, low.y + i + 1}, {high.x, low.y + i}) }
		}
		starts[block + 1] = len(indices)
	}
	assert(len(indices) == 4 * QUADRANT_INDICES)
	return indices[:], starts
}

// Where a block starts in its tile. All blocks of a quadrant come after each other.
block_corner :: proc(block: int) -> [2]int {
	quadrant, i := block / QUADRANT_BLOCKS, block % QUADRANT_BLOCKS
	return [2]int{quadrant % 2, quadrant / 2} * QUADRANT_QUADS + [2]int{i % BLOCK_ROW, i / BLOCK_ROW} * BLOCK_QUADS
}

// Copies new tiles to the graphics card. Not all at once, as that would take longer than a frame.
ground_upload :: proc(ground: ^Ground, frame: gpu.Frame) {
	buffer := ground.uploads[frame.index]
	bytes  := gpu.buffer_bytes(ground.device, buffer)
	room   := ([^]Terrain_Tile)(raw_data(bytes))[:UPLOADS_PER_FRAME]
	count  := 0
	for &slot, i in ground.slots {
		if intrinsics.atomic_load(&slot.state) != .Loaded { continue }
		if count == len(room) { break }
		mem.copy_non_overlapping(&room[count], &ground.tiles[i], size_of(Terrain_Tile))
		gpu.cmd_copy_buffer(frame.cmd, buffer, count * size_of(Terrain_Tile), ground.buffer, i * size_of(Terrain_Tile), size_of(Terrain_Tile))
		if ground.tiles[i].colors.x >= 0 {
			offset := len(room) * size_of(Terrain_Tile) + count * size_of(terrain.Tile_Colors)
			copy(bytes[offset:], ground.images[i][:])
			gpu.cmd_copy_to_texture(frame.cmd, buffer, offset, ground.colors, colors_corner(i), terrain.TILE_COLORS_SIZE)
		}
		slot.state = .Ready
		count += 1
	}
}

// Where the colors of a slot are in `Ground.colors`, in pixels.
colors_corner :: proc(slot: int) -> [2]int {
	return [2]int{slot % COLORS_ROW, slot / COLORS_ROW} * terrain.TILE_COLORS_SIZE
}

/*
Decides what to draw this frame, and starts loading what is missing. There is always full detail at `focus`,
for the plane to touch, even when the camera is far from it.
*/
ground_update :: proc(ground: ^Ground, camera: Camera, focus: [3]f64, detail: f64) {
	ground.detail = detail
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

	focus_tile, _ := terrain.tile_at(focus, tile.level + 1)
	for quadrant in 0..<4 {
		child := terrain.Tile{tile.face, tile.level + 1, tile.x * 2 + u32(quadrant % 2), tile.y * 2 + u32(quadrant / 2)}
		around := slot.quadrants[quadrant]
		close  := linalg.distance(around.center, camera) - around.radius < width * DETAIL_DISTANCE * ground.detail
		if (close || child == focus_tile) && ground_has(ground, child) {
			if child_slot, ready := ground_request(ground, child); ready {
				ground_visit(ground, child_slot, camera, focus)
				continue
			}
		}
		append(&ground.draws, Draw{index, quadrant, linalg.distance(around.center, camera)})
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

// The same without runways, from the most detailed tile in memory. Not ok if there is none: then it's the open sea, or not loaded yet.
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

tile_address :: proc(ground: ^Ground, slot: int) -> gpu.Address {
	return gpu.buffer_address(ground.device, ground.buffer) + gpu.Address(slot * size_of(Terrain_Tile))
}

// For a tile that never changes into its parent. `center` is relative to the camera.
@(private="file")
terrain_constants :: proc(ground: ^Ground, frame: gpu.Address, slot: int, center: [3]f64) -> Terrain_Constants {
	constants := Terrain_Constants{frame = frame, tile = tile_address(ground, slot), center = vec3_f32(center), switch_distance = max(f32), soft_colors = -1}

	tile   := ground.slots[slot].tile
	corner := [2]int{int(tile.x), int(tile.y)} * terrain.QUADS
	level  := uint(tile.level)
	corner  = {corner.x << (UNIT_LEVEL - level), corner.y << (UNIT_LEVEL - level)} if level <= UNIT_LEVEL else {corner.x >> (level - UNIT_LEVEL), corner.y >> (level - UNIT_LEVEL)}
	constants.origin = {i32(corner.x % UNIT_PERIOD), i32(corner.y % UNIT_PERIOD)}
	constants.quad   = f32(math.pow(2, f64(UNIT_LEVEL) - f64(level)))

	// Detailed tiles use the soft colors of the larger one that they are a part of, which is always in memory.
	from := [2]f64{0, 0} // our corner in it, in its quads
	size := 1.0          // of our quads in it
	for tile.level > terrain.SOFT_COLORS_LEVEL {
		from = (from + {f64(tile.x % 2), f64(tile.y % 2)} * terrain.QUADS) / 2
		size /= 2
		tile  = terrain.tile_parent(tile)
	}
	if index, found := ground.loaded[tile]; found && ground.tiles[index].colors.x >= 0 && intrinsics.atomic_load(&ground.slots[index].state) == .Ready {
		constants.soft_colors = ground.tiles[index].colors + {f32(from.x), f32(from.y)}
		constants.soft_scale  = f32(size)
	}
	return constants
}

// The sides of what the camera sees, pointing outwards. For "frustum culling": skipping what is completely outside of them.
view_planes :: proc(camera: Camera, aspect: f64) -> [4][3]f64 {
	axes   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	return {
		linalg.normalize( axes.right - axes.forward * extent.x),
		linalg.normalize(-axes.right - axes.forward * extent.x),
		linalg.normalize( axes.up    - axes.forward * extent.y),
		linalg.normalize(-axes.up    - axes.forward * extent.y),
	}
}

visible :: proc(around: Sphere, camera: [3]f64, planes: [4][3]f64) -> bool {
	for plane in planes {
		if linalg.dot(around.center - camera, plane) > around.radius { return false }
	}
	return true
}

ground_draw :: proc(ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	gpu.cmd_set_pipeline(cmd, ground.pipeline)

	planes := view_planes(camera, aspect)

	// The Earth itself hides everything beyond the horizon. Measured in angles, as seen from its center.
	camera_radius := linalg.length(camera.position)
	camera_up     := camera.position / camera_radius
	HIGHEST       :: 9000 // m, Mount Everest
	beyond := math.acos(min(earth.POLE_RADIUS / camera_radius, 1)) + math.acos(f64(earth.POLE_RADIUS) / (earth.EQUATOR_RADIUS + HIGHEST))

	for draw in ground.draws {
		slot   := &ground.slots[draw.slot]
		around := slot.quadrants[draw.quadrant]
		if !visible(around, camera.position, planes) { continue }
		distance := linalg.length(around.center)
		angle    := math.acos(clamp(linalg.dot(around.center / distance, camera_up), -1, 1))
		if angle - math.asin(min(around.radius / distance, 1)) > beyond { continue }

		constants := terrain_constants(ground, frame, draw.slot, slot.center - camera.position)
		// The one it's a part of is always in memory, as we came from it.
		if slot.tile.level > 0 {
			if parent, found := ground.loaded[terrain.tile_parent(slot.tile)]; found {
				constants.parent          = tile_address(ground, parent)
				constants.corner          = {i32(slot.tile.x % 2), i32(slot.tile.y % 2)} * terrain.QUADS
				constants.switch_distance = f32(terrain.level_spacing(slot.tile.level - 1) * terrain.QUADS * DETAIL_DISTANCE * ground.detail)
			}
		}
		gpu.cmd_push_constants(cmd, &constants)
		// All visible blocks that are next to each other at once.
		first := draw.quadrant * QUADRANT_BLOCKS
		for i := first; i < first + QUADRANT_BLOCKS; i += 1 {
			start := i
			for i < first + QUADRANT_BLOCKS && visible(slot.blocks[i], camera.position, planes) { i += 1 }
			if i > start { gpu.cmd_draw_indexed(cmd, ground.indices, ground.starts[start], ground.starts[i] - ground.starts[start]) }
		}
	}
}

/*
The terrain in a square, seen from straight above. `frame` has a camera like that, at `center`. Uses the pipeline that is set.
What we can't see on the screen counts too, as it can throw its shadow on what we do see.

Tiles with a lot more detail than one height every `pixel` meters are replaced by the larger ones that they are a part of.
*/
ground_draw_from_above :: proc(
	ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address,
	center: [3]f64, axes: earth.Axes, half_size, pixel: f64,
) {
	drawn := make(map[Draw]bool, context.temp_allocator)
	for draw in ground.draws {
		draw := draw
		draw.distance = 0
		tile := ground.slots[draw.slot].tile
		for tile.level > 0 && terrain.level_spacing(tile.level) < pixel {
			quadrant := int(tile.x % 2 + tile.y % 2 * 2)
			tile = terrain.tile_parent(tile)
			draw.slot, draw.quadrant = ground.loaded[tile] or_break, quadrant // always there, as we came from it
		}
		if draw in drawn { continue }
		drawn[draw] = true
		slot   := &ground.slots[draw.slot]
		around := slot.quadrants[draw.quadrant]
		from   := around.center - center
		if abs(linalg.dot(from, axes.east))  > half_size + around.radius { continue }
		if abs(linalg.dot(from, axes.north)) > half_size + around.radius { continue }
		// Not the other side of the Earth.
		if linalg.dot(from, axes.up) < -earth.POLE_RADIUS / 2 - around.radius { continue }
		constants := terrain_constants(ground, frame, draw.slot, slot.center - center)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed(cmd, ground.indices, draw.quadrant * QUADRANT_INDICES, QUADRANT_INDICES)
	}
}

// Valid until the end of the frame.
ground_status :: proc(ground: ^Ground) -> string {
	return fmt.tprintf("%d in use, %d loading", len(ground.loaded), ground.loading)
}
