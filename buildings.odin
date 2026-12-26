package fsim

import "core:math/linalg"
import "forge:gpu"
import "terrain"

// Draws the buildings of the tiles that are on the screen, and their shadows. See building_tiles.odin for how they are made.
Building_Renderer :: struct {
	device:          ^gpu.Device,
	pipeline:        gpu.Pipeline,
	shadow_pipeline: gpu.Pipeline,
	reach:           f64,  // how many times their own size they can be away
	near:            bool, // there are some around here
}

/*
A building of 10 m is 2 pixels high from 6 km. Nobody misses it there, so it's gone: before that, it slowly sinks into the ground. This also
matches what is in the tiles, as those that are further away don't have the small ones.
*/
BUILDINGS_REACH :: 600.0

// Must match buildings.slang.
Building_Constants :: struct {
	frame:     gpu.Address,
	tile:      gpu.Address,
	corners:   gpu.Address,
	buildings: gpu.Address,
	center:    [3]f32,
	reach:     f32,
	shadow:    u32,
	_:         u32,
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
	b.pipeline = gpu.pipeline_create(device, desc) or_return
	// The view from the Sun is mirrored, so this one only draws the walls on the dark side. They make the same shadow, and what is in the
	// light can't get a shadow from itself.
	desc.vertex_entry, desc.fragment_entry, desc.color_formats = "shadow_vertex", "shadow_fragment", {}
	b.shadow_pipeline = gpu.pipeline_create(device, desc) or_return
	return nil
}

// Before anything else of these. `distance` comes from the settings: 1 is normal.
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

buildings_draw :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	if b.reach <= 0 { return }
	gpu.cmd_set_pipeline(cmd, b.pipeline)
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

// To one of the maps of near_shadows.odin.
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
}

/*
Which blocks of which slot have the buildings and lamps of a part of the ground. `count` is how many blocks per side. `slot` is -1 if there are none.

Tiles that we made ourselves have no buildings, only the larger one from the file that they are a part of. The coarsest tiles have none either.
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
		slot, found = ground.loaded[large] // always there, as we came from it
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
		buildings = start + gpu.Address(slot.building_blocks.buildings),
		center    = vec3_f32(slot.center - camera.position),
		reach     = f32(b.reach),
	}
}

// Only those that are large enough to be seen from here, and larger than `smallest`.
@(private="file")
building_block_draw :: proc(b: ^Building_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, slot: int, block: ^Building_Block, camera: Camera, smallest: f64) {
	needed := max((linalg.distance(block.around.center, camera.position) - block.around.radius) / b.reach, smallest)
	count  := block.ends[building_size_below(needed)] - block.first
	if count == 0 { return }
	s := &ground.slots[slot]
	gpu.cmd_draw_indexed(cmd, ground.memory.buffer, (s.buildings.offset + s.building_blocks.indices) / size_of(u32) + block.first, count)
}

// For the trees, which must not grow there. 0 if there are none.
covered_address :: proc(ground: ^Ground, slot: int) -> gpu.Address {
	s := &ground.slots[slot]
	if s.building_blocks == nil || s.buildings.size == 0 || s.building_blocks.covered < 0 { return 0 }
	return gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(s.buildings.offset + s.building_blocks.covered)
}
