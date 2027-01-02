package truenorth

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "terrain"

/*
Terrain renderer: the coarse global terrain that ships with the game, and region files in `data/terrain`. For the tiling scheme, see package
terrain.

Quadtree LOD: each frame, the traversal starts at the root tiles and subdivides quadrants by distance, for an approximately constant triangle size on
the screen. Geomorphing blends the vertices into the next level before each transition, to avoid popping.

Tiles are read by worker threads, see loader.odin, and uploaded to the GPU at a limited rate per frame. Only heights remain in system memory, for
collision and height queries. The parent is drawn until its children are resident. See also ground_loader.odin.
*/
Ground :: struct {
	device:   ^gpu.Device,
	loader:   ^Loader,
	pipeline: gpu.Pipeline,
	detail:   f64, // LOD scale with 1 as default, see Graphics
	indices:  gpu.Buffer,
	starts:   [Block_Detail][4 * QUADRANT_BLOCKS + 1]int, // first index of each block in `indices`
	regions:  [dynamic]terrain.Region, // region 0 is global
	files:    [dynamic]string, // file names, without region 0
	sea:      []u8, // backing data of region 0 if there is no global file
	airports: Airports,
	props:    ^Prop_Catalogue, // for the loader threads
	memory:   Tile_Memory, // GPU memory for roads and buildings

	// Fixed-size tile cache with LRU eviction.
	slots:    []Slot,
	heights:  []terrain.Heights, // per slot
	buffer:   gpu.Buffer,     // Terrain_Tile per slot, in device memory
	colors:   gpu.Texture,    // atlas with the colors of all slots
	rooms:    []Loading_Room,
	free:     [dynamic]int,   // unused slots
	uploads:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // staging: UPLOADS_PER_FRAME tiles, then their colors, then roads and buildings
	loaded:   map[terrain.Tile]int, // slot of each tile, including pending ones
	loading:  int,
	frame:    int,
	waiting:  f64, // s, see world_time
	draws:    [dynamic]Draw,
}

// Staging state of a tile between disk and GPU.
Loading_Room :: struct {
	tile:   Terrain_Tile,
	colors: terrain.Tile_Colors,
	roads:     []u8, // see road_tiles.odin. nil if there are none.
	buildings: []u8, // see building_tiles.odin. nil if there are none.
	sent:      int,  // bytes of the buildings uploaded so far
}

SLOTS             :: 1024 // 490 MB of device memory, and 140 MB of system memory
UPLOADS_PER_FRAME :: 8    // 4 MB
UPLOADS_SIZE      :: UPLOADS_PER_FRAME * (size_of(Terrain_Tile) + size_of(terrain.Tile_Colors))
COLORS_ROW        :: 32   // slots per row in `Ground.colors`

MAX_LOADING :: 32 // concurrent requests. Limited, so that camera movement doesn't leave a long queue of obsolete tiles.

// A quadrant is subdivided when it is closer than this multiple of the tile width.
DETAIL_DISTANCE :: 1.2
LEAST_QUAD      :: 12.0 // px, minimum size of a terrain quad on the screen, see `quadrant_detail`

Slot :: struct {
	tile:      terrain.Tile,
	state:     Load_State, // atomic: written by loader threads
	room:      int,        // index into `Ground.rooms` while pending, and -1 when resident
	last_used: int,        // frame index
	height_offset: f32,    // see Terrain_Tile
	height_scale:  f32,
	colors:        [2]f32,
	roads, buildings: Tile_Space, // allocations in `Ground.memory`
	building_blocks:  ^Building_Blocks, // nil if there are none
	center:    [3]f64,
	quadrants: [4]Sphere, // bounding sphere per quadrant
	coast:     [4]bool,   // quadrants that are refined beyond the file resolution, see REFINE_FROM
	sea:       bit_set[0..<4 * QUADRANT_BLOCKS], // blocks that contain sea
	details:   [4 * QUADRANT_BLOCKS]Block_Detail,
	blocks:    [4 * QUADRANT_BLOCKS]Sphere, // bounding sphere per block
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

// Must match shaders/terrain.slang, which documents it.
Terrain_Tile :: struct {
	positions:     [TILE_POINTS * TILE_POINTS][3]f32,
	ups:           [TILE_POINTS * TILE_POINTS][3]f32,
	height_offset: f32,
	height_scale:  f32,
	skirt:         f32,
	spacing:       f32,
	shore_reach:   f32,
	colors:        [2]f32, // origin of the tile in `Ground.colors`, in texels. Negative if there is none.
	detail:        [TILE_POINTS * TILE_POINTS]f32,
	cliffs:        [TILE_POINTS * TILE_POINTS]f32,
	fine_blocks:   [2]u32, // bitmask per block, row-major: refined beyond the file resolution
	heights:       terrain.Heights,
	_:             u16, // padding: the shader reads heights in pairs, and their count is odd
	cover:         terrain.Cover_Map,
	_:             [3]u8, // padding to 4 bytes
	shore:         [terrain.STRIDE * terrain.STRIDE]i8, // encoded by `shore_store`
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
	real_scale:      f32,   // also used for roads
	road_corner:     [2]f32,
	roads:           gpu.Address,
}

// Tile origin for `terrain_constants`, in units of UNIT_LEVEL. Wraps at UNIT_PERIOD, to preserve f32 precision.
UNIT_LEVEL  :: 11
UNIT_PERIOD :: 4096 // 78 km

TILE_POINTS    :: 17
QUADS_PER_CELL :: terrain.QUADS / (TILE_POINTS - 1)

/*
Each tile is drawn as 4 independent quadrants, as they can have different LODs. A quadrant is 128 x 128 quads plus a skirt: vertical geometry
along its edges, which covers the cracks between adjacent LODs.

LOD is selected per quadrant, and culling is done per block.
*/
QUADRANT_QUADS   :: terrain.QUADS / 2
QUADRANT_INDICES :: (QUADRANT_QUADS * QUADRANT_QUADS + 4 * QUADRANT_QUADS) * 6
BLOCK_QUADS      :: 32
BLOCK_ROW        :: QUADRANT_QUADS / BLOCK_QUADS // blocks per side of a quadrant
QUADRANT_BLOCKS  :: BLOCK_ROW * BLOCK_ROW

/*
Coastline refinement beyond the file resolution.

At a sample spacing of 19 m, coastlines are visibly polygonal and cliffs degrade to gentle slopes. Near the camera, those tiles are subdivided
procedurally down to a spacing of 5 m, see terrain/refine.odin. This adds no measured data, only a smooth interpolation of the coastline. It runs on
the loader threads, so it needs no disk space and works for any region.
*/
REFINE_FROM     :: 11  // Minimum source level. Below it, the position of the coastline is too inaccurate.
REFINE_TO       :: 13  // At most 2 levels above UNIT_LEVEL, or the tree placement cells don't fit in a quadrant.
REFINE_DISTANCE :: 0.7 // As DETAIL_DISTANCE. Lower, as it only refines the coastline and costs many triangles.
COAST_DETAIL    :: 20  // m to the coastline. Beyond this, refined tiles use a decimated mesh.

/*
Refined tiles only contain new detail near the coastline. Their other blocks are decimated to reproduce the surface of the source tile
exactly. Blocks with different decimation don't share edges, so each has its own skirt.
*/
Block_Detail :: enum u8 {
	Whole_Quadrant, // full resolution, skirts only along the quadrant edges
	Whole_Half,     // the same with every 2nd vertex per axis, see `quadrant_detail`
	Whole_Quarter,
	Full,
	Half,    // every 2nd vertex per axis
	Quarter, // every 4th vertex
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
		one_sided     = true, // back-face culling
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

// Also valid after `ground_create` failed. Call after the loader stopped and the GPU is idle.
ground_destroy :: proc(ground: ^Ground) {
	airports_destroy(&ground.airports)
	tile_memory_destroy(&ground.memory)
	ground_close_regions(ground)
	delete(ground.regions)
	delete(ground.files)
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

@(private="file")
ground_close_regions :: proc(ground: ^Ground) {
	for &region in ground.regions { terrain.region_close(&region) }
	for name in ground.files { delete(name) }
	delete(ground.sea)
	clear(&ground.regions)
	clear(&ground.files)
	ground.sea = nil
}

/*
Reloads all files: no file is open between `ground_close` and `ground_open`, and the tile cache is flushed. Not during command recording, and the
GPU must be idle. Invalidates everything derived from `Ground.airports`.
*/
ground_close :: proc(ground: ^Ground) {
	loader_forget(ground.loader, ground)
	for &slot in ground.slots {
		if slot.state == .Empty { continue }
		if slot.room >= 0 { ground_leave_room(ground, &slot) }
		ground_forget(ground, &slot)
	}
	clear(&ground.loaded)
	clear(&ground.draws)
	ground.loading = 0
	airports_close(&ground.airports)
	ground_close_regions(ground)
}

ground_open :: proc(ground: ^Ground) -> gpu.Error {
	ground_open_regions(ground)
	return airports_open(&ground.airports, ground)
}

// Index buffer of a tile, block by block, for each decimation level. The last offset is the end.
ground_indices :: proc() -> (all: []u32, starts: [Block_Detail][4 * QUADRANT_BLOCKS + 1]int) {
	indices := make([dynamic]u32, 0, 12 * QUADRANT_INDICES)

	// Skirt between the vertices `a` and `b`. `a` is on the left as seen from outside.
	skirt :: proc(indices: ^[dynamic]u32, a, b: [2]int) {
		SKIRT :: terrain.SAMPLES * terrain.SAMPLES // vertex index offset
		i, j  := u32(a.y * terrain.SAMPLES + a.x), u32(b.y * terrain.SAMPLES + b.x)
		append(indices, i, j, i + SKIRT, i + SKIRT, j, j + SKIRT)
	}
	steps := [Block_Detail]int{.Whole_Quadrant = 1, .Whole_Half = 2, .Whole_Quarter = 4, .Full = 1, .Half = 2, .Quarter = 4}
	for detail in Block_Detail {
		starts[detail][0] = len(indices)
		step := steps[detail]
		for block in 0..<4 * QUADRANT_BLOCKS {
			low  := block_corner(block)
			high := low + BLOCK_QUADS
			append_grid(&indices, terrain.SAMPLES, low, high, step)
			all_around := detail > .Whole_Quarter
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

// Origin of a block in its tile. The blocks of a quadrant are contiguous.
block_corner :: proc(block: int) -> [2]int {
	quadrant, i := block / QUADRANT_BLOCKS, block % QUADRANT_BLOCKS
	return [2]int{quadrant % 2, quadrant / 2} * QUADRANT_QUADS + [2]int{i % BLOCK_ROW, i / BLOCK_ROW} * BLOCK_QUADS
}

// Block that contains a tile coordinate. Inverse of `block_corner`.
block_at :: proc(sample: [2]f64) -> int {
	x, y := clamp(int(sample.x), 0, terrain.QUADS - 1), clamp(int(sample.y), 0, terrain.QUADS - 1)
	quadrant := x / QUADRANT_QUADS + y / QUADRANT_QUADS * 2
	return quadrant * QUADRANT_BLOCKS + x % QUADRANT_QUADS / BLOCK_QUADS + y % QUADRANT_QUADS / BLOCK_QUADS * BLOCK_ROW
}

// Uploads pending tiles, limited per frame to avoid hitches.
ground_upload :: proc(ground: ^Ground, frame: gpu.Frame) {
	buffer := ground.uploads[frame.index]
	bytes  := gpu.buffer_bytes(ground.device, buffer)
	room   := ([^]Terrain_Tile)(raw_data(bytes))[:UPLOADS_PER_FRAME]
	count  := 0
	sent   := 0 // bytes of roads and buildings in this frame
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
			// Dense urban tiles take several frames.
			size := min(len(from.buildings) - from.sent, TILE_UPLOAD - sent)
			copy(bytes[UPLOADS_SIZE + sent:], from.buildings[from.sent:][:size])
			if size > 0 { gpu.cmd_copy_buffer(frame.cmd, buffer, UPLOADS_SIZE + sent, ground.memory.buffer, slot.buildings.offset + from.sent, size) }
			sent      += size
			from.sent += size
			if from.sent < len(from.buildings) { break }
		}
		if len(from.roads) > 0 && len(from.roads) <= TILE_UPLOAD {
			if sent + len(from.roads) > TILE_UPLOAD { break } // staging buffer full: continue in the next frame
			if space, ok := ground_take_space(ground, len(from.roads)); ok {
				slot.roads = space
				here := bytes[UPLOADS_SIZE + sent:][:space.size]
				copy(here, from.roads)
				road_tile_place(here, gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(space.offset))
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

// Origin of a slot in `Ground.colors`, in texels.
colors_corner :: proc(slot: int) -> [2]int {
	return [2]int{slot % COLORS_ROW, slot / COLORS_ROW} * terrain.TILE_COLORS_SIZE
}

/*
Traverses the quadtree, collects the draws of this frame and requests missing tiles. `focus` always gets full detail, for ground contact of the
aircraft independently of the camera.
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

	// Front to back, for early depth rejection.
	slice.sort_by(ground.draws[:], proc(a, b: Draw) -> bool {
		if a.distance != b.distance { return a.distance < b.distance }
		return a.slot < b.slot if a.slot != b.slot else a.quadrant < b.quadrant
	})
}

// Distance threshold for a tile to replace a quadrant of its parent.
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

// Returns the slot of a tile. Requests it if it isn't resident.
@(private="file")
ground_request :: proc(ground: ^Ground, tile: terrain.Tile) -> (index: int, ready: bool) {
	found: bool
	if index, found = ground.loaded[tile]; found {
		ground.slots[index].last_used = ground.frame
		return index, load_state(&ground.slots[index].state) == .Ready
	}
	if len(ground.free) == 0 { return }

	// Slots of frames in flight can't be evicted.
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
	loader_add(ground.loader, {run = ground_load, owner = ground, index = index})
	return index, false
}

// Terrain height MSL at this location, including runways.
@(require_results)
ground_height :: proc(ground: ^Ground, position: [3]f64) -> (height: f64, ok: bool) #optional_ok {
	runway, on_it, near := runway_height(&ground.airports, position)
	if on_it { return runway, true } // takes precedence over the terrain, which may still be at a coarse LOD
	height, ok = terrain_height(ground, position)
	if near { height, ok = max(height, runway) if ok else runway, true }
	return
}

// As above without runways, from the finest resident tile. Not ok if there is none: open sea, or not loaded yet.
terrain_height :: proc(ground: ^Ground, position: [3]f64) -> (height: f64, ok: bool) #optional_ok {
	location  := earth.location(position)
	from_file := false
	for level := i32(terrain.MAX_LEVEL); level >= 0; level -= 1 {
		tile, sample := terrain.tile_at(location, u8(level))
		index := ground.loaded[tile] or_continue
		slot  := &ground.slots[index]
		state := load_state(&slot.state)
		if state != .Ready && state != .Loaded { continue }

		// Where a refined tile is decimated, its surface is that of the source tile.
		detail := slot.details[block_at(sample)]
		if detail == .Half || detail == .Quarter { from_file = true }
		if from_file && detail != .Whole_Quadrant { continue }

		header := terrain.Header{height_offset = slot.height_offset, height_scale = slot.height_scale}
		height = terrain.height_in_tile(header, &ground.heights[index], sample)
		if !math.is_nan(height) { return height, true }
	}
	return 0, false
}

// Mean terrain normal below the aircraft.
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

// 0 if there is none.
roads_address :: proc(ground: ^Ground, slot: int) -> gpu.Address {
	space := ground.slots[slot].roads
	return gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(space.offset) if space.size > 0 else 0
}

// For tiles without geomorphing. `center` is camera-relative.
@(private="file")
terrain_constants :: proc(ground: ^Ground, frame: gpu.Address, slot: int, center: [3]f64) -> Terrain_Constants {
	constants := Terrain_Constants{frame = frame, tile = tile_address(ground, slot), center = vec3_f32(center), switch_distance = max(f32), soft_colors = -1}

	tile   := ground.slots[slot].tile
	corner := [2]int{int(tile.x), int(tile.y)} * terrain.QUADS
	level  := uint(tile.level)
	corner  = {corner.x << (UNIT_LEVEL - level), corner.y << (UNIT_LEVEL - level)} if level <= UNIT_LEVEL else {corner.x >> (level - UNIT_LEVEL), corner.y >> (level - UNIT_LEVEL)}
	constants.origin = {i32(corner.x % UNIT_PERIOD), i32(corner.y % UNIT_PERIOD)}
	constants.quad   = f32(math.pow(2, f64(UNIT_LEVEL) - f64(level)))

	// Fine tiles use the smoothed colors of an ancestor, which is always resident.
	from := [2]f64{0, 0} // origin in the ancestor, in its quads
	size := 1.0          // size of a quad in the ancestor
	for tile.level > terrain.SOFT_COLORS_LEVEL {
		from = (from + {f64(tile.x % 2), f64(tile.y % 2)} * terrain.QUADS) / 2
		size /= 2
		tile  = terrain.tile_parent(tile)
	}
	if index, found := ground.loaded[tile]; found && ground.slots[index].colors.x >= 0 && load_state(&ground.slots[index].state) == .Ready {
		constants.soft_colors = ground.slots[index].colors + {f32(from.x), f32(from.y)}
		constants.soft_scale  = f32(size)
	}

	// Likewise for the satellite colors and roads: refined tiles use those of their source tile.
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

// Side planes of the view frustum with outward normals, for frustum culling.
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

// `more` is a margin in meters.
visible :: proc(around: Sphere, camera: [3]f64, planes: [4][3]f64, more := 0.0) -> bool {
	for plane in planes {
		if linalg.dot(around.center - camera, plane) > around.radius + more { return false }
	}
	return true
}

/*
Decimation of a quadrant by the size of its quads on the screen, which is only a few pixels from altitude, and less at grazing angles. The GPU shades whole
blocks of 2 x 2 pixels per triangle, so small triangles multiply the shading cost. Colors, land cover and roads are evaluated per pixel and keep their detail.
*/
@(private="file")
quadrant_detail :: proc(slot: ^Slot, distance, pixel: f64) -> Block_Detail {
	size := terrain.level_spacing(slot.tile.level) / (max(distance, 1) * pixel) // px
	switch {
	case size * 4 < LEAST_QUAD: return .Whole_Quarter
	case size * 2 < LEAST_QUAD: return .Whole_Half
	}
	return .Whole_Quadrant
}

ground_draw :: proc(ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, size: [2]int) {
	gpu.cmd_set_pipeline(cmd, ground.pipeline)

	aspect := aspect_ratio(size)
	planes := view_planes(camera, aspect)
	pixel  := 2 * camera_extent(camera, aspect).y / f64(size.y) // radians

	// Horizon culling: occlusion by the Earth, computed with angles at its center.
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
		// The parent is always resident, as the traversal passed through it.
		if slot.tile.level > 0 {
			if parent, found := ground.loaded[terrain.tile_parent(slot.tile)]; found {
				constants.parent          = tile_address(ground, parent)
				constants.corner          = {i32(slot.tile.x % 2), i32(slot.tile.y % 2)} * terrain.QUADS
				constants.switch_distance = f32(ground_switch_distance(ground, slot.tile))
			}
		}
		gpu.cmd_push_constants(cmd, &constants)
		whole := quadrant_detail(slot, draw.distance - around.radius, pixel)
		// Merges runs of adjacent visible blocks into single draws.
		first := draw.quadrant * QUADRANT_BLOCKS
		for i := first; i < first + QUADRANT_BLOCKS; {
			start  := i
			detail := slot.details[i]
			for i < first + QUADRANT_BLOCKS && slot.details[i] == detail && visible(slot.blocks[i], camera.position, planes) { i += 1 }
			if i == start {
				i += 1 // culled
				continue
			}
			starts := &ground.starts[whole if detail == .Whole_Quadrant else detail]
			gpu.cmd_draw_indexed(cmd, ground.indices, starts[start], starts[i] - starts[start])
		}
	}
}

// Whether there is sea in the view, at a distance of less than `reach`.
ground_sees_sea :: proc(ground: ^Ground, camera: Camera, aspect, reach: f64) -> bool {
	planes := view_planes(camera, aspect)
	for draw in ground.draws {
		slot := &ground.slots[draw.slot]
		if slot.sea == {} || draw.distance - slot.quadrants[draw.quadrant].radius > reach { continue }
		first := draw.quadrant * QUADRANT_BLOCKS
		for around, i in slot.blocks[first:first + QUADRANT_BLOCKS] {
			if first + i in slot.sea && linalg.distance(around.center, camera.position) - around.radius < reach && visible(around, camera.position, planes) { return true }
		}
	}
	return false
}

/*
Renders a square of terrain orthographically from above. `frame` contains the camera, at `center`. Uses the bound pipeline. Blocks outside
of the view frustum are included, as they can cast shadows into it.

Tiles much finer than `pixel` meters per sample are replaced by their ancestors.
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
			draw.slot, draw.quadrant = ground.loaded[tile] or_break, quadrant // always resident, as the traversal passed through it
		}
		if draw in drawn { continue }
		drawn[draw] = true
		slot   := &ground.slots[draw.slot]
		around := slot.quadrants[draw.quadrant]
		from   := around.center - center
		if abs(linalg.dot(from, axes.east))  > half_size + around.radius { continue }
		if abs(linalg.dot(from, axes.north)) > half_size + around.radius { continue }
		// Reject the far side of the Earth.
		if linalg.dot(from, axes.up) < -earth.POLE_RADIUS / 2 - around.radius { continue }
		constants := terrain_constants(ground, frame, draw.slot, slot.center - center)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed(cmd, ground.indices, draw.quadrant * QUADRANT_INDICES, QUADRANT_INDICES)
	}
}

// Valid until the end of the frame.
ground_status :: proc(ground: ^Ground) -> string {
	return fmt.tprintf("%d resident, %d pending", len(ground.loaded), ground.loading)
}
