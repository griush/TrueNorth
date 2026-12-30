package truenorth

import "core:mem"
import "forge:gpu"

// Screen-space reflections, for example of the skyline in windows. Rays are traced in the previous frame, see shaders/common/reflections.slang.
Reflections :: struct {
	buffers: [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Reflections_Data
}

// Must match frame.slang.
@(private="file")
Reflections_Data :: struct {
	last_camera:           matrix[4, 4]f32,
	moved:                 [3]f32,
	near:                  f32,
	image, depth, adapted: u32,
	valid:                 b32,
}

reflections_create :: proc(r: ^Reflections, device: ^gpu.Device) -> gpu.Error {
	for &buffer in r.buffers { buffer = gpu.buffer_create(device, size_of(Reflections_Data)) or_return }
	return nil
}

// The history is that of the antialiasing, so there are no reflections without it. Call before `antialias_draw`, and after `picture_begin`.
reflections_update :: proc(
	r: ^Reflections, device: ^gpu.Device, frame: gpu.Frame, history: ^Antialias, picture: ^Picture, last_depth: gpu.Texture, position: [3]f64, view: Scene_View,
) -> gpu.Address {
	data: Reflections_Data
	if history.has_last && view.graphics.antialias && view.graphics.reflections && !view.jumped && last_depth != {} {
		data = {
			last_camera = history.last_camera,
			moved       = vec3_f32(position - history.last_position),
			near        = f32(view.camera.near),
			image       = gpu.texture_index(device, history.images[history.current]),
			depth       = gpu.texture_index(device, last_depth),
			adapted     = gpu.texture_index(device, picture.adapted[1 - picture.current]),
			valid       = true,
		}
	}
	buffer := r.buffers[frame.index]
	copy(gpu.buffer_bytes(device, buffer), mem.ptr_to_bytes(&data))
	return gpu.buffer_address(device, buffer)
}
