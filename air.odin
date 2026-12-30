package truenorth

import "core:math"
import "core:math/linalg"
import "forge:gpu"

// Aerial perspective: in-scattering and extinction, applied as a full-screen pass. See shaders/common/atmosphere.slang.
Air_Renderer :: struct {
	device:  ^gpu.Device,
	columns: gpu.Pipeline,
	copy:    gpu.Pipeline,
	fill:    gpu.Pipeline, // the sky
	cells:   gpu.Buffer,
	light:   gpu.Texture,
	passed:  gpu.Texture,
	sky:     gpu.Texture,

	// For the crepuscular rays, which are accumulated temporally.
	lit:           [2]gpu.Buffer, // ping-pong: current and history
	number:        int,           // frame index
	has_last:      bool,
	last_camera:   matrix[4, 4]f32,
	last_position: [3]f64,
	last_reach:    f32,
}

// Must match shaders/common/frame.slang.
@(private="file") AIR_GRID  :: [3]int{240, 135, 32}
@(private="file") AIR_TILES :: [2]int{8, 4}
@(private="file") SKY_SIZE  :: [2]int{384, 192}

// Must match shaders/air.slang.
@(private="file")
Air_Constants :: struct {
	last_camera:  matrix[4, 4]f32, // first, as Odin aligns it to 16 bytes and Slang doesn't
	frame:        gpu.Address,
	cells:        gpu.Address,
	lit:          gpu.Address,
	last_lit:     gpu.Address,
	camera_moved: [3]f32,
	last_reach:   f32,
	number:       u32,
	has_last:     b32,
}

air_create :: proc(a: ^Air_Renderer, device: ^gpu.Device) -> gpu.Error {
	a.device  = device
	shader   := #load("build/shaders/air.spv", []u32)
	a.columns = gpu.compute_pipeline_create(device, shader, "columns") or_return
	a.copy    = gpu.pipeline_create(device, {shader = shader, fragment_entry = "copy_fragment", color_formats = {.RGBA16_Float, .RGBA16_Float}}) or_return
	a.fill    = gpu.pipeline_create(device, {shader = shader, fragment_entry = "sky_fragment",  color_formats = {.RGBA16_Float}}) or_return
	a.cells   = gpu.buffer_create(device, AIR_GRID.x * AIR_GRID.y * AIR_GRID.z * 2 * size_of([4]f16), gpu_only = true) or_return
	for &b in a.lit { b = gpu.buffer_create(device, AIR_GRID.x * AIR_GRID.y * AIR_GRID.z * size_of([2]u16), gpu_only = true) or_return }
	a.light   = gpu.texture_create(device, {size = AIR_GRID.xy * AIR_TILES, format = .RGBA16_Float}) or_return
	a.passed  = gpu.texture_create(device, {size = AIR_GRID.xy * AIR_TILES, format = .RGBA16_Float}) or_return
	a.sky     = gpu.texture_create(device, {size = SKY_SIZE, format = .RGBA16_Float}) or_return
	return nil
}

// Call after the shadow passes and before drawing any geometry that samples aerial perspective. `address` receives the GPU address of
// `frame`, and `camera` is the view-projection matrix of the camera at `position`.
air_update :: proc(
	a: ^Air_Renderer, target: gpu.Frame, frame: ^Frame_Constants, address: gpu.Address,
	camera: matrix[4, 4]f32, position: [3]f64, jumped: bool,
) {
	HIGHEST :: 9000 // m, Mount Everest
	height := f64(max(frame.stretched_height, 0))
	if height > 20_000 { a.has_last = false; return } // above this most of the path is distant, where the froxel grid has little resolution

	to_horizon :: proc(height: f64) -> f64 { return math.sqrt(height * (2 * ATMOSPHERE_RADIUS + height)) }
	frame.air_reach  = f32(to_horizon(height) + to_horizon(HIGHEST)) // distance to a summit just beyond the horizon
	frame.air_light  = gpu.texture_index(a.device, a.light)
	frame.air_passed = gpu.texture_index(a.device, a.passed)
	frame.air_sky    = gpu.texture_index(a.device, a.sky)
	// Approximate illuminance ratio between day and dusk. The night sky is below 1e-6 of daylight.
	frame.air_scale  = math.pow(10, 6 * clamp(-linalg.dot(frame.sun_direction, frame.local_up) / 0.3, 0, 1))

	cmd := target.cmd
	constants := Air_Constants{
		frame        = address,
		cells        = gpu.buffer_address(a.device, a.cells),
		lit          = gpu.buffer_address(a.device, a.lit[a.number % 2]),
		last_lit     = gpu.buffer_address(a.device, a.lit[(a.number + 1) % 2]),
		last_camera  = a.last_camera,
		camera_moved = vec3_f32(position - a.last_position),
		last_reach   = a.last_reach,
		number       = u32(a.number % 1024),
		has_last     = b32(a.has_last && !jumped),
	}
	a.last_camera, a.last_position, a.last_reach = camera, position, frame.air_reach
	a.number  += 1
	a.has_last = true

	gpu.cmd_set_pipeline(cmd, a.columns)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {(AIR_GRID.x + 7) / 8, (AIR_GRID.y + 7) / 8, 1})
	draw_full_screen(cmd, a.copy, &constants, AIR_GRID.xy * AIR_TILES, a.light, a.passed)
	draw_full_screen(cmd, a.fill, &constants, SKY_SIZE, a.sky)
}
