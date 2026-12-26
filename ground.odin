package fsim

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "terrain"

/*
Real terrain: the whole Earth with little detail, which is part of the game, and region files in `data/terrain`. See package terrain for
how the Earth is divided in tiles.

Each frame we start with the largest tiles, and replace every quarter of them that is close by a more detailed tile, and so on.
This "level of detail" makes triangles about equally large on the screen, near and far. Before a tile is replaced, its shape
slowly changes into that of the other, so you don't see it happen.

Tiles are read from disk by other threads, see loader.odin. Then we copy a few per frame to the graphics card. In normal memory only their
heights stay, to stand on. Until the detailed ones are there, we draw the coarse one. See also ground_loader.odin.
*/
Ground :: struct {
	device:   ^gpu.Device,
	loader:   ^Loader,
	pipeline: gpu.Pipeline,
	detail:   f64, // 1 is normal, see Graphics
	indices:  gpu.Buffer,
	starts:   [Block_Detail][4 * QUADRANT_BLOCKS + 1]int, // of each block in `indices`
	regions:  [dynamic]terrain.Region, // the first is the whole Earth
	sea:      []u8, // what the first one reads from, if there is no file of the world
	airports: Airports,
	memory:   Tile_Memory, // of roads and buildings

	// Memory for a fixed number of tiles. When it's full, the one that was not needed for longest makes room.
	slots:    []Slot,
	heights:  []terrain.Heights, // of each slot
	buffer:   gpu.Buffer,     // Terrain_Tile of each slot, on the graphics card
	colors:   gpu.Texture,    // of all slots next to each other, also there
	rooms:    []Loading_Room,
	free:     [dynamic]int,   // which of those nobody uses
	uploads:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // room for UPLOADS_PER_FRAME tiles on their way there, then for their colors, and then for roads and buildings
	loaded:   map[terrain.Tile]int, // which slot. Also those that are still loading.
	loading:  int,
	frame:    int,
	draws:    [dynamic]Draw,
}

// Where a tile is on its way from the disk to the graphics card.
Loading_Room :: struct {
	tile:   Terrain_Tile,
	colors: terrain.Tile_Colors,
	roads:     []u8, // see road_tiles.odin. nil if it has none.
	buildings: []u8, // the same, see building_tiles.odin
	sent:      int,  // bytes of the buildings that are on the graphics card already
}

SLOTS             :: 1024 // 490 MB on the graphics card, and 140 MB of normal memory
UPLOADS_PER_FRAME :: 8    // 4 MB
UPLOADS_SIZE      :: UPLOADS_PER_FRAME * (size_of(Terrain_Tile) + size_of(terrain.Tile_Colors))
COLORS_ROW        :: 32   // how many slots next to each other in `Ground.colors`

MAX_LOADING :: 32 // at a time. When the view changes, we don't want to wait for a long queue of old tiles.

// A quadrant of a tile is replaced by a more detailed tile when it's closer than this many times the width of the whole tile.
DETAIL_DISTANCE :: 1.2

Slot :: struct {
	tile:      terrain.Tile,
	state:     Load_State, // atomic: loader threads change it too
	room:      int,        // in `Ground.rooms`, until it's ready. Then -1.
	last_used: int,        // frame
	height_offset: f32,    // as in Terrain_Tile
	height_scale:  f32,
	colors:        [2]f32,
	roads, buildings: Tile_Space, // in `Ground.memory`
	building_blocks:  ^Building_Blocks, // nil if it has none
	center:    [3]f64,
	quadrants: [4]Sphere, // around each of its parts
	coast:     [4]bool,   // which of those get more detail than there is in the files, see REFINE_FROM
	details:   [4 * QUADRANT_BLOCKS]Block_Detail,
	blocks:    [4 * QUADRANT_BLOCKS]Sphere, // and around the parts of those
}

Sphere :: struct {
	center: [3]f64,
	radius: f64,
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
	shore_reach:   f32,
	colors:        [2]f32, // the corner of its part of `Ground.colors`, in pixels. Negative if it has none.
	detail:        [TILE_POINTS * TILE_POINTS]f32,
	cliffs:        [TILE_POINTS * TILE_POINTS]f32,
	fine_blocks:   [2]u32, // a bit for each block, row by row: is there more detail than in the file?
	heights:       terrain.Heights,
	_:             u16, // the shader reads heights in pairs, and their number is odd
	cover:         terrain.Cover_Map,
	_:             [3]u8, // and this in groups of 4
	shore:         [terrain.STRIDE * terrain.STRIDE]i8, // see `shore_store`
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
	real_colors:     [2]f32,
	real_scale:      f32,   // also for the roads
	road_corner:     [2]f32,
	roads:           gpu.Address,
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

/*
More detail than there is in the files, where the coast passes.

With a height every 19 m, a coast is a line of large triangles with sharp corners, and a cliff is a gentle slope. So close to the camera we
replace those tiles by more detailed ones that we make ourselves, up to a height every 5 m: see terrain/refine.odin. Nobody measured anything
new, but a smooth curve through what we do know looks a lot more like a coast. This happens while loading, on the threads for that, so it costs
no space on the disk and works for every region.
*/
REFINE_FROM     :: 11  // Tiles are made out of tiles of at least this level: with less detail, we don't really know where the coast is.
REFINE_TO       :: 13  // At most 2 more than UNIT_LEVEL, or the squares of trees don't fit in a quadrant.
REFINE_DISTANCE :: 0.7 // As DETAIL_DISTANCE. Less, as this is only about the shape of a coast, and those are a lot of triangles.
COAST_DETAIL    :: 20  // m to the coast. Further, these tiles don't need all of their points.

/*
Tiles that we made ourselves only have something new to show at the coast itself. Their other blocks skip so many points that they are exactly the
surface of the tile in the file. These blocks don't fit to each other, so each has a skirt all around.
*/
Block_Detail :: enum u8 {
	Whole_Quadrant, // full detail, and skirts only at the edges of the quadrant
	Full,
	Half,    // every second point, in both directions
	Quarter, // every fourth
}

ground_create :: proc(ground: ^Ground, device: ^gpu.Device, loader: ^Loader) -> gpu.Error {
	ground.device = device
	ground.loader = loader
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
		buffer = gpu.buffer_create(device, UPLOADS_SIZE + TILE_UPLOAD) or_return
	}
	ground.colors = gpu.texture_create(device, {
		size   = [2]int{COLORS_ROW, SLOTS / COLORS_ROW} * terrain.TILE_COLORS_SIZE,
		format = .BC1_Srgb,
	}) or_return
	airports_create(&ground.airports, ground) or_return
	tile_memory_create(&ground.memory, device) or_return
	ground.slots   = make([]Slot, SLOTS)
	ground.heights = make([]terrain.Heights, SLOTS)
	ground.rooms   = make([]Loading_Room, MAX_LOADING)
	for i in 0..<MAX_LOADING { append(&ground.free, i) }
	return nil
}

// Also needed when `ground_create` failed. After the loader stopped, and the GPU must be done with it.
ground_destroy :: proc(ground: ^Ground) {
	airports_destroy(&ground.airports)
	tile_memory_destroy(&ground.memory)
	for &region in ground.regions { terrain.region_close(&region) }
	delete(ground.regions)
	delete(ground.sea)
	for slot in ground.slots { free(slot.building_blocks) }
	delete(ground.slots)
	delete(ground.heights)
	for room in ground.rooms {
		delete(room.roads)
		delete(room.buildings)
	}
	delete(ground.rooms)
	delete(ground.free)
	delete(ground.loaded)
	delete(ground.draws)
}

// All triangles of a tile, block after block, for each amount of detail. The last start is the end.
ground_indices :: proc() -> (all: []u32, starts: [Block_Detail][4 * QUADRANT_BLOCKS + 1]int) {
	indices := make([dynamic]u32, 0, 12 * QUADRANT_INDICES)

	// Between vertices `a` and `b`. Seen from outside of the tile, `a` is on the left.
	skirt :: proc(indices: ^[dynamic]u32, a, b: [2]int) {
		SKIRT :: terrain.SAMPLES * terrain.SAMPLES // added to the number of a vertex
		i, j  := u32(a.y * terrain.SAMPLES + a.x), u32(b.y * terrain.SAMPLES + b.x)
		append(indices, i, j, i + SKIRT, i + SKIRT, j, j + SKIRT)
	}
	steps := [Block_Detail]int{.Whole_Quadrant = 1, .Full = 1, .Half = 2, .Quarter = 4}
	for detail in Block_Detail {
		starts[detail][0] = len(indices)
		step := steps[detail]
		for block in 0..<4 * QUADRANT_BLOCKS {
			low  := block_corner(block)
			high := low + BLOCK_QUADS
			append_grid(&indices, terrain.SAMPLES, low, high, step)
			all_around := detail != .Whole_Quadrant
			for i := 0; i < BLOCK_QUADS; i += step {
				if all_around || low.y  % QUADRANT_QUADS == 0 { skirt(&indices, {low.x + i + step, low.y}, {low.x + i, low.y}) }
				if all_around || high.y % QUADRANT_QUADS == 0 { skirt(&indices, {low.x + i, high.y}, {low.x + i + step, high.y}) }
				if all_around || low.x  % QUADRANT_QUADS == 0 { skirt(&indices, {low.x, low.y + i},  {low.x, low.y + i + step}) }
				if all_around || high.x % QUADRANT_QUADS == 0 { skirt(&indices, {high.x, low.y + i + step}, {high.x, low.y + i}) }
			}
			starts[detail][block + 1] = len(indices)
		}
	}
	assert(starts[.Whole_Quadrant][4 * QUADRANT_BLOCKS] == 4 * QUADRANT_INDICES)
	return indices[:], starts
}

// Where a block starts in its tile. All blocks of a quadrant come after each other.
block_corner :: proc(block: int) -> [2]int {
	quadrant, i := block / QUADRANT_BLOCKS, block % QUADRANT_BLOCKS
	return [2]int{quadrant % 2, quadrant / 2} * QUADRANT_QUADS + [2]int{i % BLOCK_ROW, i / BLOCK_ROW} * BLOCK_QUADS
}

// In which block a place in a tile is. The opposite of `block_corner`.
block_at :: proc(sample: [2]f64) -> int {
	x, y := clamp(int(sample.x), 0, terrain.QUADS - 1), clamp(int(sample.y), 0, terrain.QUADS - 1)
	quadrant := x / QUADRANT_QUADS + y / QUADRANT_QUADS * 2
	return quadrant * QUADRANT_BLOCKS + x % QUADRANT_QUADS / BLOCK_QUADS + y % QUADRANT_QUADS / BLOCK_QUADS * BLOCK_ROW
}

// Copies new tiles to the graphics card. Not all at once, as that would take longer than a frame.
ground_upload :: proc(ground: ^Ground, frame: gpu.Frame) {
	buffer := ground.uploads[frame.index]
	bytes  := gpu.buffer_bytes(ground.device, buffer)
	room   := ([^]Terrain_Tile)(raw_data(bytes))[:UPLOADS_PER_FRAME]
	count  := 0
	sent   := 0 // bytes of roads and buildings
	for &slot, i in ground.slots {
		if load_state(&slot.state) != .Loaded { continue }
		if count == len(room) { break }
		from := &ground.rooms[slot.room]
		if len(from.buildings) > 0 {
			if slot.buildings.size == 0 {
				space, ok := ground_take_space(ground, len(from.buildings))
				if !ok {
					delete(from.buildings)
					from.buildings = nil
				}
				slot.buildings = space
			}
			// Those of a city can take several frames.
			size := min(len(from.buildings) - from.sent, TILE_UPLOAD - sent)
			copy(bytes[UPLOADS_SIZE + sent:], from.buildings[from.sent:][:size])
			if size > 0 { gpu.cmd_copy_buffer(frame.cmd, buffer, UPLOADS_SIZE + sent, ground.memory.buffer, slot.buildings.offset + from.sent, size) }
			sent      += size
			from.sent += size
			if from.sent < len(from.buildings) { break }
		}
		if len(from.roads) > 0 && len(from.roads) <= TILE_UPLOAD {
			if sent + len(from.roads) > TILE_UPLOAD { break } // the next frame
			if space, ok := ground_take_space(ground, len(from.roads)); ok {
				slot.roads = space
				here := bytes[UPLOADS_SIZE + sent:][:space.size]
				copy(here, from.roads)
				tile    := (^Road_Tile)(raw_data(here))
				address := gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(space.offset)
				tile.arcs  += address
				tile.lists += address
				gpu.cmd_copy_buffer(frame.cmd, buffer, UPLOADS_SIZE + sent, ground.memory.buffer, space.offset, space.size)
				sent += space.size
			}
		}
		mem.copy_non_overlapping(&room[count], &from.tile, size_of(Terrain_Tile))
		gpu.cmd_copy_buffer(frame.cmd, buffer, count * size_of(Terrain_Tile), ground.buffer, i * size_of(Terrain_Tile), size_of(Terrain_Tile))
		if slot.colors.x >= 0 {
			offset := len(room) * size_of(Terrain_Tile) + count * size_of(terrain.Tile_Colors)
			copy(bytes[offset:], from.colors[:])
			gpu.cmd_copy_to_texture(frame.cmd, buffer, offset, ground.colors, colors_corner(i), terrain.TILE_COLORS_SIZE)
		}
		ground_leave_room(ground, &slot)
		slot.state = .Ready
		count += 1
	}
}

@(private="file")
ground_leave_room :: proc(ground: ^Ground, slot: ^Slot) {
	room := &ground.rooms[slot.room]
	delete(room.roads)
	delete(room.buildings)
	room.roads, room.buildings, room.sent = nil, nil, 0
	append(&ground.free, slot.room)
	slot.room = -1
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
		#partial switch load_state(&slot.state) {
		case .Loading, .Loaded: ground.loading += 1
		case .Failed:           if slot.room >= 0 { ground_leave_room(ground, &slot) }
		}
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

// How close the camera has to be for this tile to replace a quarter of the one that it is a part of.
@(private="file")
ground_switch_distance :: proc(ground: ^Ground, tile: terrain.Tile) -> f64 {
	width := terrain.level_spacing(tile.level - 1) * terrain.QUADS
	return width * ground.detail * (DETAIL_DISTANCE if ground_has(ground, tile) else REFINE_DISTANCE)
}

@(private="file")
ground_visit :: proc(ground: ^Ground, index: int, camera: [3]f64, focus: earth.Location) {
	slot  := &ground.slots[index]
	tile  := slot.tile

	focus_tile, _ := terrain.tile_at(focus, tile.level + 1)
	for quadrant in 0..<4 {
		child := terrain.Tile{tile.face, tile.level + 1, tile.x * 2 + u32(quadrant % 2), tile.y * 2 + u32(quadrant / 2)}
		around := slot.quadrants[quadrant]
		if !slot.coast[quadrant] && !ground_has(ground, child) {
			append(&ground.draws, Draw{index, quadrant, linalg.distance(around.center, camera)})
			continue
		}
		close  := linalg.distance(around.center, camera) - around.radius < ground_switch_distance(ground, child)
		if close || child == focus_tile {
			if child_slot, ready := ground_request(ground, child); ready {
				ground_visit(ground, child_slot, camera, focus)
				continue
			}
		}
		append(&ground.draws, Draw{index, quadrant, linalg.distance(around.center, camera)})
	}
}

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
		return index, load_state(&ground.slots[index].state) == .Ready
	}
	if len(ground.free) == 0 { return }

	// The GPU may still be drawing the previous frames, so leave what those used alone.
	index = -1
	oldest := ground.frame - gpu.FRAMES_IN_FLIGHT
	for &slot, i in ground.slots {
		state := load_state(&slot.state)
		if state == .Empty {
			index = i
			break
		}
		if state != .Loading && state != .Loaded && slot.last_used < oldest {
			index, oldest = i, slot.last_used
		}
	}
	if index < 0 { return }

	slot := &ground.slots[index]
	if slot.state != .Empty { delete_key(&ground.loaded, slot.tile) }
	ground_forget(ground, slot)
	slot^ = {tile = tile, state = .Loading, room = pop(&ground.free), last_used = ground.frame}
	ground.loaded[tile] = index
	ground.loading += 1
	loader_add(ground.loader, {ground_load, ground, index})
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
	location  := earth.location(position)
	from_file := false
	for level := i32(terrain.MAX_LEVEL); level >= 0; level -= 1 {
		tile, sample := terrain.tile_at(location, u8(level))
		index := ground.loaded[tile] or_continue
		slot  := &ground.slots[index]
		state := load_state(&slot.state)
		if state != .Ready && state != .Loaded { continue }

		// Where a tile of our own skips points, we see the surface of the tile in the file.
		detail := slot.details[block_at(sample)]
		if detail == .Half || detail == .Quarter { from_file = true }
		if from_file && detail != .Whole_Quadrant { continue }

		header := terrain.Header{height_offset = slot.height_offset, height_scale = slot.height_scale}
		height = terrain.height_in_tile(header, &ground.heights[index], sample)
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

// 0 if it has none.
roads_address :: proc(ground: ^Ground, slot: int) -> gpu.Address {
	space := ground.slots[slot].roads
	return gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(space.offset) if space.size > 0 else 0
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
	if index, found := ground.loaded[tile]; found && ground.slots[index].colors.x >= 0 && load_state(&ground.slots[index].state) == .Ready {
		constants.soft_colors = ground.slots[index].colors + {f32(from.x), f32(from.y)}
		constants.soft_scale  = f32(size)
	}

	// The same for its real colors and roads: a tile that we made ourselves has those of the one that it comes from.
	constants.real_colors, constants.real_scale = ground.slots[slot].colors, 1
	constants.roads = roads_address(ground, slot)
	tile = ground.slots[slot].tile
	from = {}
	for tile.level > REFINE_FROM && !ground_has(ground, tile) {
		from = (from + {f64(tile.x % 2), f64(tile.y % 2)} * terrain.QUADS) / 2
		constants.real_scale /= 2
		tile = terrain.tile_parent(tile)
		if index, found := ground.loaded[tile]; found {
			if ground.slots[index].colors.x >= 0 { constants.real_colors = ground.slots[index].colors + {f32(from.x), f32(from.y)} }
			constants.road_corner = {f32(from.x), f32(from.y)}
			constants.roads       = roads_address(ground, index)
		}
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

// `more` is how much larger it can be, in meters.
visible :: proc(around: Sphere, camera: [3]f64, planes: [4][3]f64, more := 0.0) -> bool {
	for plane in planes {
		if linalg.dot(around.center - camera, plane) > around.radius + more { return false }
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
				constants.switch_distance = f32(ground_switch_distance(ground, slot.tile))
			}
		}
		gpu.cmd_push_constants(cmd, &constants)
		// All visible blocks that are next to each other at once.
		first := draw.quadrant * QUADRANT_BLOCKS
		for i := first; i < first + QUADRANT_BLOCKS; {
			start  := i
			detail := slot.details[i]
			for i < first + QUADRANT_BLOCKS && slot.details[i] == detail && visible(slot.blocks[i], camera.position, planes) { i += 1 }
			if i == start {
				i += 1 // not visible
				continue
			}
			starts := &ground.starts[detail]
			gpu.cmd_draw_indexed(cmd, ground.indices, starts[start], starts[i] - starts[start])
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
