package fsim

import "core:math"
import "forge:gpu"

/*
Lights at night. Windows are a part of the walls, see shaders/buildings.slang. Lamps are only points: from any distance, nearly all of them
are smaller than a pixel. So each is a small spot, with as much light as really gets here. See shaders/lights.slang.
*/
Light_Renderer :: struct {
	pipeline: gpu.Pipeline,
}

// Must match shaders/lights.slang.
Light_Point :: struct {
	at:     [2]f32, // in quads of the tile
	height: f32,    // m above the sea
	kind:   u32,    // Light_Kind, and then 8 random bits
}
Light_Kind :: enum u32 { Tower }

// From here on, buildings have a red light on top, for planes.
TOWER_HEIGHT :: 100.0 // m

Light_Constants :: struct {
	frame:  gpu.Address,
	tile:   gpu.Address,
	points: gpu.Address,
	center: [3]f32,
	_:      u32,
}

// How many windows are lit when it's dark, for every hour that clocks say.
@(private="file", rodata)
HOMES_LIT := [24]f64{
	0.20, 0.11, 0.07, 0.05, 0.05, 0.08, 0.18, 0.28, 0.25, 0.18, 0.15, 0.15,
	0.15, 0.15, 0.15, 0.17, 0.21, 0.30, 0.42, 0.52, 0.58, 0.58, 0.48, 0.33,
}
@(private="file", rodata)
OFFICES_LIT := [24]f64{
	0.12, 0.10, 0.08, 0.08, 0.08, 0.10, 0.20, 0.42, 0.70, 0.85, 0.85, 0.85,
	0.85, 0.85, 0.85, 0.85, 0.85, 0.75, 0.56, 0.42, 0.32, 0.25, 0.19, 0.15,
}

// `hour` is from 0 to 24.
windows_lit :: proc(hour: f64) -> (homes, offices: f64) {
	from, part := math.modf(hour)
	a, b := int(from) %% 24, (int(from) + 1) %% 24
	return math.lerp(HOMES_LIT[a], HOMES_LIT[b], part), math.lerp(OFFICES_LIT[a], OFFICES_LIT[b], part)
}

lights_create :: proc(l: ^Light_Renderer, device: ^gpu.Device) -> (err: gpu.Error) {
	l.pipeline, err = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/lights.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		blend         = .Add,
	})
	return
}

// After everything that isn't transparent.
lights_draw :: proc(l: ^Light_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	gpu.cmd_set_pipeline(cmd, l.pipeline)
	planes := view_planes(camera, aspect)
	for draw in ground.draws {
		if !visible(ground.slots[draw.slot].quadrants[draw.quadrant], camera.position, planes, HIGHEST_LIGHT) { continue }
		index, from, count := building_blocks(ground, draw)
		if index < 0 { continue }
		slot  := &ground.slots[index]
		start := gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(slot.buildings.offset + slot.building_blocks.lights)
		constants := Light_Constants{
			frame  = frame,
			tile   = tile_address(ground, index),
			center = vec3_f32(slot.center - camera.position),
		}
		for i in 0..<count * count {
			block := building_block(ground, index, from, count, i)
			if block.light_count == 0 || !visible(block.around, camera.position, planes) { continue }
			constants.points = start + gpu.Address(block.first_light * size_of(Light_Point))
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw(cmd, block.light_count * 6)
		}
	}
}
@(private="file") HIGHEST_LIGHT :: 900.0 // m
