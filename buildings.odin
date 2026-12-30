package truenorth

import "core:math/linalg"
import "forge:gpu"
import "terrain"

// Renders the buildings of the visible tiles, and their shadows. For mesh generation, see building_tiles.odin.
Building_Renderer :: struct {
	device:          ^gpu.Device,
	pipeline:        gpu.Pipeline,
	depth_pipeline:  gpu.Pipeline, // see `buildings_draw_depth`
	shadow_pipeline: gpu.Pipeline,
	box_pipeline:    gpu.Pipeline, // for Building_Box
	box_shadow_pipeline: gpu.Pipeline,
	box_indices:     gpu.Buffer, // of MOST_BOXES boxes
	reach:           f64,  // draw distance as a multiple of the building size
	near:            bool, // buildings exist near the camera
}

/*
A 10 m building covers 2 pixels at 6 km, and is culled there. Before that it is lowered into the ground gradually, to avoid popping. The
thresholds match the tile contents, as coarser tiles omit small buildings.
*/
BUILDINGS_REACH :: 600.0

// Draw distances in m of the small parts of the roofs, and of parapets, which are only 1 m high.
BOXES_REACH :: 1800.0
EDGES_REACH :: 800.0
@(private="file") MOST_BOXES :: 8192 // per draw

// Must match buildings.slang.
Building_Constants :: struct {
	frame:     gpu.Address,
	tile:      gpu.Address,
	corners:   gpu.Address,
	boxes:     gpu.Address,
	buildings: gpu.Address,
	center:    [3]f32,
	reach:     f32,
	shadow:    u32,
	_:         u32,
}

@(private="file")
box_index :: proc(i: int) -> u32 {
	// Four sides and the top, counterclockwise from outside. The upper corners are 4 to 7.
	FACES := [30]u32{0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7, 4, 5, 6, 4, 6, 7}
	return u32(i / 30 * 8) + FACES[i % 30]
}

buildings_create :: proc(b: ^Building_Renderer, device: ^gpu.Device) -> gpu.Error {
	b.device = device
	desc := gpu.Pipeline_Desc{
		shader        = #load("build/shaders/buildings.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
		one_sided     = true,
	}
	desc.depth_compare = .Greater_Equal // after the depth pass
	b.pipeline = gpu.pipeline_create(device, desc) or_return
	desc.depth_compare = .Greater
	// The light view is mirrored, so back-face culling keeps the faces turned away from the light. The shadow is identical, and lit faces can't
	// self-shadow.
	desc.vertex_entry = "box_vertex"
	b.box_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry, desc.fragment_entry, desc.color_formats = "depth_vertex", "shadow_fragment", {}
	b.depth_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry = "shadow_vertex"
	b.shadow_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry = "box_shadow_vertex"
	b.box_shadow_pipeline = gpu.pipeline_create(device, desc) or_return

	indices := make([]u32, MOST_BOXES * 30, context.temp_allocator)
	for &index, i in indices { index = box_index(i) }
	b.box_indices = gpu.buffer_create_from(device, indices) or_return
	return nil
}

// Call before the other procedures. `distance` is a scale from the graphics settings, with 1 as default.
buildings_update :: proc(b: ^Building_Renderer, ground: ^Ground, distance: f64) {
	b.reach = BUILDINGS_REACH * distance
	b.near  = false
	if b.reach <= 0 { return }
	for draw in ground.draws {
		if draw.distance - ground.slots[draw.slot].quadrants[draw.quadrant].radius > 2 * NEAR_SHADOW_DEPTH { break } // sorted by distance
		if slot, _, _ := building_blocks(ground, draw); slot >= 0 && ground.slots[slot].building_blocks.count > 0 {
			b.near = true
			return
		}
	}
}

/*
Writes only the depth. Shading a wall costs far more than its geometry, and in a dense city most walls are hidden behind others, so they are rejected
before. Call in a render pass of its own.
*/
buildings_draw_depth :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	buildings_draw_with(b, b.depth_pipeline, ground, cmd, frame, camera, aspect)
}

buildings_draw :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	buildings_draw_with(b, b.pipeline, ground, cmd, frame, camera, aspect)
	if b.reach > 0 { building_boxes_draw(b, ground, cmd, frame, camera, view_planes(camera, aspect), nil, -1) }
}

@(private="file")
buildings_draw_with :: proc(b: ^Building_Renderer, pipeline: gpu.Pipeline, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	if b.reach <= 0 { return }
	gpu.cmd_set_pipeline(cmd, pipeline)
	planes := view_planes(camera, aspect)
	for draw in ground.draws {
		if !visible(ground.slots[draw.slot].quadrants[draw.quadrant], camera.position, planes, terrain.HIGHEST_BUILDING) { continue }
		slot, from, count := building_blocks(ground, draw)
		if slot < 0 { continue }
		constants := building_constants(b, ground, frame, slot, camera)
		gpu.cmd_push_constants(cmd, &constants)
		for i in 0..<count * count {
			block := building_block(ground, slot, from, count, i)
			if visible(block.around, camera.position, planes) { building_block_draw(b, ground, cmd, slot, block, camera, 0) }
		}
	}
}

// Renders to one of the cascades of near_shadows.odin.
buildings_draw_shadow :: proc(b: ^Building_Renderer, s: ^Near_Shadow_Maps, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, index: int) {
	if !b.near { return }
	gpu.cmd_set_pipeline(cmd, b.shadow_pipeline)
	pixel := s.places[index].half_size * 2 / NEAR_SHADOW_PIXELS
	for draw in ground.draws {
		slot, from, count := building_blocks(ground, draw)
		if slot < 0 { continue }
		pushed := false
		for i in 0..<count * count {
			block := building_block(ground, slot, from, count, i)
			if !near_shadows_reach(s, index, block.around) { continue }
			if !pushed {
				constants := building_constants(b, ground, frame, slot, camera)
				constants.shadow = u32(index)
				gpu.cmd_push_constants(cmd, &constants)
				pushed = true
			}
			building_block_draw(b, ground, cmd, slot, block, camera, pixel * 1.5)
		}
	}
	if index == 0 { building_boxes_draw(b, ground, cmd, frame, camera, {}, s, index) } // the other cascades lack the resolution
}

/*
The slot and blocks that contain the buildings and lamps of a patch of terrain. `count` is the number of blocks per side. `slot` is -1 if there are
none.

Refined tiles have no buildings of their own, and refer to the ancestor from the region file. The coarsest levels have none.
*/
building_blocks :: proc(ground: ^Ground, draw: Draw) -> (slot: int, from: [2]int, count: int) {
	slot = draw.slot
	tile := ground.slots[slot].tile
	from  = [2]int{draw.quadrant % 2, draw.quadrant / 2} * BLOCK_ROW
	count = BLOCK_ROW
	if tile.level > terrain.BUILDINGS_LEVEL {
		levels := uint(tile.level - terrain.BUILDINGS_LEVEL)
		large  := terrain.Tile{tile.face, terrain.BUILDINGS_LEVEL, tile.x >> levels, tile.y >> levels}
		found: bool
		slot, found = ground.loaded[large] // always resident, as the traversal passed through it
		if !found { return -1, {}, 0 }
		corner := [2]int{int(tile.x - large.x << levels), int(tile.y - large.y << levels)} * 2 * BLOCK_ROW
		from    = (corner + from) / int(1 << levels)
		count >>= levels
	}
	if ground.slots[slot].building_blocks == nil || ground.slots[slot].buildings.size == 0 { return -1, {}, 0 }
	return
}

building_block :: proc(ground: ^Ground, slot: int, from: [2]int, count, i: int) -> ^Building_Block {
	at := (from + {i % count, i / count}) * BLOCK_QUADS
	return &ground.slots[slot].building_blocks.blocks[block_at({f64(at.x), f64(at.y)})]
}

@(private="file")
building_constants :: proc(b: ^Building_Renderer, ground: ^Ground, frame: gpu.Address, index: int, camera: Camera) -> Building_Constants {
	slot  := &ground.slots[index]
	start := gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(slot.buildings.offset)
	return {
		frame     = frame,
		tile      = tile_address(ground, index),
		corners   = start + gpu.Address(slot.building_blocks.corners),
		boxes     = start + gpu.Address(slot.building_blocks.boxes),
		buildings = start + gpu.Address(slot.building_blocks.buildings),
		center    = vec3_f32(slot.center - camera.position),
		reach     = f32(b.reach),
	}
}

// Only buildings above the size threshold for this distance, and above `smallest`.
@(private="file")
building_block_draw :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, slot: int, block: ^Building_Block, camera: Camera, smallest: f64) {
	needed := max((linalg.distance(block.around.center, camera.position) - block.around.radius) / b.reach, smallest)
	count  := block.ends[building_size_below(needed)] - block.first
	if count == 0 { return }
	s := &ground.slots[slot]
	gpu.cmd_draw_indexed(cmd, ground.memory.buffer, (s.buildings.offset + s.building_blocks.indices) / size_of(u32) + block.first, count)
}

// The small parts of the roofs. `shadow` is a cascade, or -1 for the main view.
@(private="file")
building_boxes_draw :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, planes: [4][3]f64, s: ^Near_Shadow_Maps, shadow: int) {
	gpu.cmd_set_pipeline(cmd, b.box_pipeline if shadow < 0 else b.box_shadow_pipeline)
	scale := b.reach / BUILDINGS_REACH
	for draw in ground.draws {
		if draw.distance - ground.slots[draw.slot].quadrants[draw.quadrant].radius > BOXES_REACH * scale { break } // sorted by distance
		slot, from, count := building_blocks(ground, draw)
		if slot < 0 { continue }
		constants := building_constants(b, ground, frame, slot, camera)
		constants.shadow = u32(max(shadow, 0))
		boxes := constants.boxes
		for i in 0..<count * count {
			block := building_block(ground, slot, from, count, i)
			if block.box_count + block.edge_count == 0 { continue }
			distance := linalg.distance(block.around.center, camera.position) - block.around.radius
			if distance > BOXES_REACH * scale { continue }
			if shadow < 0 ? !visible(block.around, camera.position, planes) : !near_shadows_reach(s, shadow, block.around) { continue }
			total := block.box_count + (block.edge_count if distance < EDGES_REACH * scale else 0)
			for first := 0; first < total; first += MOST_BOXES {
				constants.boxes = boxes + gpu.Address((block.first_box + first) * size_of(Building_Box))
				gpu.cmd_push_constants(cmd, &constants)
				gpu.cmd_draw_indexed(cmd, b.box_indices, 0, min(total - first, MOST_BOXES) * 30)
			}
		}
	}
}

// GPU address of the footprint mask for tree placement. 0 if there is none.
covered_address :: proc(ground: ^Ground, slot: int) -> gpu.Address {
	s := &ground.slots[slot]
	if s.building_blocks == nil || s.buildings.size == 0 || s.building_blocks.covered < 0 { return 0 }
	return gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(s.buildings.offset + s.building_blocks.covered)
}
