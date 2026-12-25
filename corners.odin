package fsim

import "forge:gpu"

// Less light in corners, explained in shaders/corners.slang.
Corners :: struct {
	device:        ^gpu.Device,
	pipeline:      gpu.Pipeline,
	show_pipeline: gpu.Pipeline,
	corners:       [2]gpu.Texture, // this frame and the last one, in turns. Half as large as the image, both ways.
	current:       int,
	size:          [2]int,
	has_last:      bool,
	last_camera:   matrix[4, 4]f32,
	last_position: [3]f64,
}

@(private="file")
Corners_Constants :: struct {
	last_camera:    matrix[4, 4]f32, // first, as Odin wants it at a multiple of 16 bytes, and Slang doesn't
	frame:          gpu.Address,
	image, depth:   u32,
	corners, last:  u32,
	strength, keep: f32,
	size:           [2]f32,
	camera_moved:   [3]f32,
}

corners_create :: proc(c: ^Corners, device: ^gpu.Device) -> gpu.Error {
	c.device = device
	shader  := #load("build/shaders/corners.spv", []u32)
	c.pipeline      = gpu.pipeline_create(device, {shader = shader, fragment_entry = "corners_fragment", color_formats = {.RG32_Float}}) or_return
	c.show_pipeline = gpu.pipeline_create(device, {shader = shader, fragment_entry = "show_fragment", color_formats = {WORLD_FORMAT}, blend = .Multiply}) or_return
	return nil
}

// Call when the size of the window changes. The GPU must be done with the old ones.
corners_resize :: proc(c: ^Corners, size: [2]int) -> gpu.Error {
	c.size = {max(size.x / 2, 1), max(size.y / 2, 1)}
	for &t in c.corners {
		if t != {} { gpu.texture_destroy(c.device, t) }
		t = {}
		t = gpu.texture_create(c.device, {size = c.size, format = .RG32_Float}) or_return
	}
	c.has_last = false
	return nil
}

/*
Makes the corners in `image` darker. After everything solid, and before the sea, which has no corners. `camera` is the one of this frame before
antialias.odin shifted it. When a frame doesn't call this, set `has_last` to false.
*/
corners_draw :: proc(
	c: ^Corners, frame: gpu.Frame, address: gpu.Address, image, depth: gpu.Texture, strength: f64,
	camera: matrix[4, 4]f32, position: [3]f64, jumped: bool,
) {
	last := c.corners[c.current]
	c.current = 1 - c.current
	now  := c.corners[c.current]
	if !c.has_last {
		// The shader has to know that there is something in it.
		gpu.cmd_begin_rendering(frame.cmd, c.size, {{texture = last, load_op = .Clear}})
		gpu.cmd_end_rendering(frame.cmd)
	}
	constants := Corners_Constants{
		last_camera  = c.last_camera,
		frame        = address,
		image        = gpu.texture_index(c.device, image),
		depth        = gpu.texture_index(c.device, depth),
		last         = gpu.texture_index(c.device, last),
		strength     = f32(strength),
		keep         = 0.85 if c.has_last && !jumped else 0,
		size         = {f32(c.size.x), f32(c.size.y)},
		camera_moved = vec3_f32(position - c.last_position),
	}
	draw_full_screen(frame.cmd, c.pipeline, &constants, c.size, now)

	constants.corners = gpu.texture_index(c.device, now)
	gpu.cmd_begin_rendering(frame.cmd, frame.size, {{texture = image, load_op = .Load}})
	gpu.cmd_set_pipeline(frame.cmd, c.show_pipeline)
	gpu.cmd_push_constants(frame.cmd, &constants)
	gpu.cmd_draw(frame.cmd, 3)
	gpu.cmd_end_rendering(frame.cmd)

	c.last_camera   = camera
	c.last_position = position
	c.has_last      = true
}
