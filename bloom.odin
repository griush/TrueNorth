package truenorth

import "core:math"
import "forge:gpu"

// See shaders/bloom.slang.
Bloom :: struct {
	device:          ^gpu.Device,
	opening_rows:    gpu.Pipeline,
	opening_columns: gpu.Pipeline,
	pattern_rows:    gpu.Pipeline,
	pattern_columns: gpu.Pipeline,
	picture_rows:    gpu.Pipeline,
	columns:         gpu.Pipeline,
	back:            gpu.Pipeline,
	cells:           gpu.Buffer,
	pattern:         gpu.Buffer,
	made_for:        Bloom_Constants, // parameters that `pattern` was computed for
}

// Inputs of the tone mapping shader.
Bloom_Result :: struct {
	cells: gpu.Address,
	size:  [2]f32,
}

// Must match shaders/common/bloom_cells.slang.
BLOOM_GRID :: [2]int{2048, 1024}

// Must match bloom.slang.
Bloom_Constants :: struct {
	cells:     gpu.Address,
	pattern:   gpu.Address,
	size:      [2]u32,
	image:     u32,
	is_eye:    b32,
	blades:    f32,
	roundness: f32,
	reach:     f32,
}

// Maximum extent of the image inside the FFT grid. The remainder is padding for glare beyond the screen edges.
@(private="file") LARGEST :: [2]f64{1280, 640}

bloom_create :: proc(b: ^Bloom, device: ^gpu.Device) -> gpu.Error {
	b.device = device
	create :: proc(device: ^gpu.Device, entry: string) -> (gpu.Pipeline, gpu.Error) {
		return gpu.compute_pipeline_create(device, #load("build/shaders/bloom.spv", []u32), entry)
	}
	b.opening_rows    = create(device, "opening_rows")    or_return
	b.opening_columns = create(device, "opening_columns") or_return
	b.pattern_rows    = create(device, "pattern_rows")    or_return
	b.pattern_columns = create(device, "pattern_columns") or_return
	b.picture_rows    = create(device, "picture_rows")    or_return
	b.columns         = create(device, "columns")         or_return
	b.back            = create(device, "back")            or_return

	bytes := BLOOM_GRID.x * BLOOM_GRID.y * size_of([4]f16)
	b.cells   = gpu.buffer_create(device, bytes, gpu_only = true) or_return
	b.pattern = gpu.buffer_create(device, bytes, gpu_only = true) or_return
	return nil
}

// Convolves `image`, of `size` pixels, with the glare point spread function.
bloom_draw :: proc(b: ^Bloom, cmd: ^gpu.Command_Buffer, image: gpu.Texture, size: [2]int, g: Graphics) -> Bloom_Result {
	full  := [2]f64{f64(size.x), f64(size.y)}
	scale := min(LARGEST.x / full.x, LARGEST.y / full.y, 1)
	small := [2]int{max(int(math.round(full.x * scale)), 1), max(int(math.round(full.y * scale)), 1)}
	space := BLOOM_GRID - small

	constants := Bloom_Constants{
		cells     = gpu.buffer_address(b.device, b.cells),
		pattern   = gpu.buffer_address(b.device, b.pattern),
		size      = {u32(small.x), u32(small.y)},
		image     = gpu.texture_index(b.device, image),
		is_eye    = g.view == .Eye,
		blades    = f32(math.round(g.blades)),
		roundness = f32(g.roundness),
		reach     = f32(min(f64(small.y) * 0.6, f64(min(space.x, space.y)))),
	}
	run :: proc(cmd: ^gpu.Command_Buffer, pipeline: gpu.Pipeline, constants: ^Bloom_Constants, groups: int) {
		gpu.cmd_set_pipeline(cmd, pipeline)
		gpu.cmd_push_constants(cmd, constants)
		gpu.cmd_dispatch(cmd, {groups, 1, 1})
	}
	pattern := constants
	pattern.image = 0 // the kernel is independent of the image
	if b.made_for != pattern {
		b.made_for = pattern
		run(cmd, b.opening_rows,    &constants, BLOOM_GRID.y)
		run(cmd, b.opening_columns, &constants, BLOOM_GRID.x / 2)
		run(cmd, b.pattern_rows,    &constants, BLOOM_GRID.y)
		run(cmd, b.pattern_columns, &constants, BLOOM_GRID.x / 2)
	}
	run(cmd, b.picture_rows, &constants, small.y)
	run(cmd, b.columns,      &constants, BLOOM_GRID.x / 2 + 1)
	run(cmd, b.back,         &constants, small.y)
	return {cells = constants.cells, size = {f32(small.x), f32(small.y)}}
}
