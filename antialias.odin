package fsim

import "core:mem"
import "forge:gpu"

// Explained in shaders/antialias.slang.
Antialias :: struct {
	device:        ^gpu.Device,
	pipeline:      gpu.Pipeline,
	images:        [2]gpu.Texture, // this frame and the last one, in turns
	current:       int,
	number:        int,  // of the frame
	has_last:      bool,
	last_camera:   matrix[4, 4]f32,
	last_position: [3]f64,
	last_plane:    Plane_Constants,
	buffers:       [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
}

@(private="file")
Antialias_Data :: struct {
	last_camera:                matrix[4, 4]f32, // first, as Odin wants it at a multiple of 16 bytes, and Slang doesn't
	frame:                      gpu.Address,
	rotation, last_rotation:    [4]f32,
	position, last_position:    [3]f32,
	camera_moved:               [3]f32,
	shift:                      [2]f32,
	image, depth, last, clouds: u32,
	has_clouds:                 b32,
	last_adapted:               u32,
	keep:                       f32,
}

antialias_create :: proc(a: ^Antialias, device: ^gpu.Device) -> gpu.Error {
	a.device   = device
	a.pipeline = gpu.pipeline_create(device, {shader = #load("build/shaders/antialias.spv", []u32), color_formats = {.RGBA16_Float}}) or_return
	for &b in a.buffers { b = gpu.buffer_create(device, size_of(Antialias_Data)) or_return }
	return nil
}

// Call when the size of the window changes. The GPU must be done with the old ones.
antialias_resize :: proc(a: ^Antialias, size: [2]int) -> gpu.Error {
	for &t in a.images {
		if t != {} { gpu.texture_destroy(a.device, t) }
		t = {}
		t = gpu.texture_create(a.device, {size = size, format = .RGBA16_Float}) or_return
	}
	a.has_last = false
	return nil
}

// Moves the camera by a part of a pixel, another one in each frame. Returns how much: right and down, in pixels.
antialias_shift :: proc(a: ^Antialias, c: ^Frame_Constants) -> [2]f32 {
	// Points that fill a square evenly, also if you only take the first few ("Halton").
	POINTS :: [8][2]f32{{1.0/2, 1.0/3}, {1.0/4, 2.0/3}, {3.0/4, 1.0/9}, {1.0/8, 4.0/9}, {5.0/8, 7.0/9}, {3.0/8, 2.0/9}, {7.0/8, 5.0/9}, {1.0/16, 8.0/9}}
	points := POINTS
	shift  := points[a.number % len(points)] - 0.5
	x, y   := shift.x * 2 / c.screen_size.x, -shift.y * 2 / c.screen_size.y
	for i in 0..<4 {
		c.camera[0, i] += x * c.camera[3, i]
		c.camera[1, i] += y * c.camera[3, i]
	}
	c.forward -= c.right * x + c.up * y
	c.shift    = shift / c.screen_size
	return shift
}

/*
Mixes `image` with the last frames. `camera` is the one of this frame before it was shifted, and `plane` is where the plane is now.
*/
antialias_draw :: proc(
	a: ^Antialias, frame: gpu.Frame, address: gpu.Address, image, depth: gpu.Texture, clouds: ^Cloud_Renderer, picture: ^Picture,
	camera: matrix[4, 4]f32, position: [3]f64, plane: Plane_Constants, shift: [2]f32, jumped: bool,
) -> gpu.Texture {
	last := a.images[a.current]
	a.current = 1 - a.current
	now  := a.images[a.current]
	if !a.has_last {
		// The shader has to know that there is something in it.
		gpu.cmd_begin_rendering(frame.cmd, frame.size, {{texture = last, load_op = .Clear}})
		gpu.cmd_end_rendering(frame.cmd)
	}
	data := Antialias_Data{
		last_camera   = a.last_camera,
		frame         = address,
		rotation      = plane.rotation,
		last_rotation = a.last_plane.rotation,
		position      = plane.position,
		last_position = a.last_plane.position,
		camera_moved  = vec3_f32(position - a.last_position),
		shift         = shift,
		image         = gpu.texture_index(a.device, image),
		depth         = gpu.texture_index(a.device, depth),
		last          = gpu.texture_index(a.device, last),
		clouds        = gpu.texture_index(a.device, clouds.gathered[clouds.current].distances),
		has_clouds    = b32(clouds.has_last),
		last_adapted  = gpu.texture_index(a.device, picture.adapted[1 - picture.current]),
		keep          = 0.9 if a.has_last && !jumped else 0,
	}
	buffer := a.buffers[frame.index]
	copy(gpu.buffer_bytes(a.device, buffer), mem.ptr_to_bytes(&data))
	constants := Only_Frame{frame = gpu.buffer_address(a.device, buffer)}
	draw_full_screen(frame.cmd, a.pipeline, &constants, frame.size, now)

	a.last_camera   = camera
	a.last_position = position
	a.last_plane    = plane
	a.has_last      = true
	a.number       += 1
	return now
}
