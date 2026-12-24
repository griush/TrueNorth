package fsim

import "core:math"
import "forge:gpu"

// The light that air adds and takes away, for everything on the screen. Explained in shaders/common/atmosphere.slang.
Air_Renderer :: struct {
	device:  ^gpu.Device,
	columns: gpu.Pipeline,
	copy:    gpu.Pipeline,
	fill:    gpu.Pipeline, // the sky
	cells:   gpu.Buffer,
	light:   gpu.Texture,
	passed:  gpu.Texture,
	sky:     gpu.Texture,
}

// Must match shaders/common/frame.slang.
@(private="file") AIR_GRID  :: [3]int{160, 90, 32}
@(private="file") AIR_TILES :: [2]int{8, 4}
@(private="file") SKY_SIZE  :: [2]int{384, 192}

// Must match shaders/air.slang.
@(private="file")
Air_Constants :: struct {
	frame: gpu.Address,
	cells: gpu.Address,
}

air_create :: proc(a: ^Air_Renderer, device: ^gpu.Device) -> gpu.Error {
	a.device  = device
	shader   := #load("build/shaders/air.spv", []u32)
	a.columns = gpu.compute_pipeline_create(device, shader, "columns") or_return
	a.copy    = gpu.pipeline_create(device, {shader = shader, fragment_entry = "copy_fragment", color_formats = {.RGBA32_Float, .RGBA16_Float}}) or_return
	a.fill    = gpu.pipeline_create(device, {shader = shader, fragment_entry = "sky_fragment",  color_formats = {.RGBA32_Float}}) or_return
	a.cells   = gpu.buffer_create(device, AIR_GRID.x * AIR_GRID.y * AIR_GRID.z * 2 * size_of([4]f32), gpu_only = true) or_return
	// 32 bits, as nights are too dark for less. See WORLD_FORMAT.
	a.light   = gpu.texture_create(device, {size = AIR_GRID.xy * AIR_TILES, format = .RGBA32_Float}) or_return
	a.passed  = gpu.texture_create(device, {size = AIR_GRID.xy * AIR_TILES, format = .RGBA16_Float}) or_return
	a.sky     = gpu.texture_create(device, {size = SKY_SIZE, format = .RGBA32_Float}) or_return
	return nil
}

// Before drawing anything with air in front of it, and after the shadows. `address` is where the shaders will find `frame`.
air_update :: proc(a: ^Air_Renderer, cmd: ^gpu.Command_Buffer, frame: ^Frame_Constants, address: gpu.Address) {
	HIGHEST :: 9000 // m, Mount Everest
	height := f64(max(frame.stretched_height, 0))
	if height > 20_000 { return } // from there, most of the air is far away, where the grid has few places

	to_horizon :: proc(height: f64) -> f64 { return math.sqrt(height * (2 * ATMOSPHERE_RADIUS + height)) }
	frame.air_reach  = f32(to_horizon(height) + to_horizon(HIGHEST)) // to a mountain that is just behind the horizon
	frame.air_light  = gpu.texture_index(a.device, a.light)
	frame.air_passed = gpu.texture_index(a.device, a.passed)
	frame.air_sky    = gpu.texture_index(a.device, a.sky)

	constants := Air_Constants{frame = address, cells = gpu.buffer_address(a.device, a.cells)}
	gpu.cmd_set_pipeline(cmd, a.columns)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {(AIR_GRID.x + 7) / 8, (AIR_GRID.y + 7) / 8, 1})
	draw_full_screen(cmd, a.copy, &constants, AIR_GRID.xy * AIR_TILES, a.light, a.passed)
	draw_full_screen(cmd, a.fill, &constants, SKY_SIZE, a.sky)
}
