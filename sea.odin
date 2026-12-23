package fsim

import "astronomy"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"

/*
How the sea is now. For the whole world, and set in the graphics panel. Once there is weather, it will decide the wind and the
swell instead: everything else follows from them.
*/
Sea_State :: struct {
	wind:           f64, // m/s, at 10 m above the water
	wind_from:      f64, // degrees, like a compass: 0 comes from the north
	swell:          f64, // m, height of the waves from storms far away
	swell_from:     f64, // degrees
	height:         f64, // of the waves: 1 is what this wind makes in reality
	sharpness:      f64, // of the crests: 0 is round, 1 is real
	foam:           f64, // 1 is real
}

SEA_NORMAL :: Sea_State{wind = 7, wind_from = 150, swell = 0.4, swell_from = 110, height = 1, sharpness = 1, foam = 1}

// Height of the waves in m, from trough to crest, on average for the highest third. Sailors call it the "significant wave height".
sea_wave_height :: proc(s: Sea_State) -> f64 {
	wind := 0.24 * s.wind * s.wind / 9.81 * s.height // after blowing for a day or so
	return math.sqrt(wind * wind + s.swell * s.swell)
}

@(private="file") WAVE_SQUARES :: 3
@(private="file") WAVE_PIXELS  :: 256
@(private="file") WAVE_MIPMAPS :: 9
@(private="file") MIRROR_SIZE  :: [2]int{128, 64}
@(private="file") WAVE_SIZES := [WAVE_SQUARES]f64{1021, 131, 17} // m
@(private="file") RINGS  :: 640
@(private="file") SPOKES :: 448

// Drawn with waves until this far, in m. Seen from high up they are too small for that, so it gets less.
@(private="file") SEA_REACH :: 15_000.0

// From here on: must match shaders/common/frame.slang and waves.slang.
@(private="file")
Wave_Square :: struct {
	start:   [2]f32,
	size:    f32,
	offsets: u32,
	slopes:  u32,
}

@(private="file")
Sea :: struct {
	squares:     [WAVE_SQUARES]Wave_Square,
	time:        f32,
	wave_height: f32,
	roughness:   f32,
	foam:        f32,
	reach:       f32,
	middle:      f32,
	width:       f32,
	mirror:      u32,
	use_mirror:  f32,
}

@(private="file")
Waves_Constants :: struct {
	cells:     gpu.Address,
	wind:      [2]f32,
	swell:     [2]f32,
	sizes:     [3]f32,
	time:      f32,
	height:    f32,
	sharpness: f32,
	keep:      f32,
	foam:      f32,
	square:    u32,
	before:    u32,
}

@(private="file")
Sea_Data :: struct {
	sea:    Sea,
	mirror: Frame_Constants, // of a camera just above the water
}

Sea_Renderer :: struct {
	device:           ^gpu.Device,
	rows:             gpu.Pipeline,
	columns:          gpu.Pipeline,
	maps:             gpu.Pipeline,
	mirror_pipeline:  gpu.Pipeline,
	surface_pipeline: gpu.Pipeline,
	cells:            gpu.Buffer,
	indices:          gpu.Buffer,
	offsets:          [WAVE_SQUARES]gpu.Texture,
	slopes:           [2][WAVE_SQUARES]gpu.Texture, // this frame and the last one, in turns
	mirror:           gpu.Texture,
	buffers:          [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Sea_Data
	current:          int,
	started:          bool,

	// Where the camera is on the water, in m. Not measured from any point on Earth: we only add up how much it moves. A map of the
	// whole Earth would be stretched somewhere, or have a place where the waves don't fit together.
	place:            [2]f64,
	camera:           [3]f64, // in the last frame
	reach:            f64,
}

sea_create :: proc(s: ^Sea_Renderer, device: ^gpu.Device) -> gpu.Error {
	s.device  = device
	waves    := #load("build/shaders/waves.spv", []u32)
	s.rows    = gpu.compute_pipeline_create(device, waves, "rows")    or_return
	s.columns = gpu.compute_pipeline_create(device, waves, "columns") or_return
	s.maps    = gpu.pipeline_create(device, {
		shader         = waves,
		vertex_entry   = "maps_vertex",
		fragment_entry = "maps_fragment",
		color_formats  = {.RGBA16_Float, .RGBA16_Float},
	}) or_return
	s.mirror_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/sky_mirror.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {.RGBA32_Float},
	}) or_return
	s.surface_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/sea_surface.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {WORLD_FORMAT},
		depth_format   = .D32_Float,
		depth_compare  = .Greater,
		depth_write    = true,
		blend          = .Alpha,
	}) or_return

	texture := gpu.Texture_Desc{size = WAVE_PIXELS, format = .RGBA16_Float, mipmaps = WAVE_MIPMAPS}
	for &t in s.offsets { t = gpu.texture_create(device, texture) or_return }
	for &set in s.slopes {
		for &t in set { t = gpu.texture_create(device, texture) or_return }
	}
	s.mirror = gpu.texture_create(device, {size = MIRROR_SIZE, format = .RGBA32_Float}) or_return
	s.cells  = gpu.buffer_create(device, WAVE_SQUARES * 2 * WAVE_PIXELS * WAVE_PIXELS * size_of([4]f32), gpu_only = true) or_return
	for &buffer in s.buffers { buffer = gpu.buffer_create(device, size_of(Sea_Data)) or_return }

	// The nearest rings first, so that the GPU can skip what is behind a wave. In strips, as in `ground_indices`.
	indices := make([dynamic]u32, 0, RINGS * SPOKES * 6)
	defer delete(indices)
	BAND  :: 8
	STRIP :: 16
	for band := 0; band < RINGS; band += BAND {
		for strip := 0; strip < SPOKES; strip += STRIP {
			for ring in band..<band + BAND {
				for spoke in strip..<strip + STRIP {
					a := u32(ring * (SPOKES + 1) + spoke)
					b := a + SPOKES + 1
					append(&indices, a, a + 1, b, b, a + 1, b + 1)
				}
			}
		}
	}
	s.indices = gpu.buffer_create(device, len(indices) * size_of(u32)) or_return
	copy(gpu.buffer_bytes(device, s.indices), mem.slice_to_bytes(indices[:]))
	return nil
}

// Makes the waves of this frame. Before drawing anything that uses them. Returns where the shaders find a `Sea`.
sea_update :: proc(s: ^Sea_Renderer, frame: gpu.Frame, frame_constants: Frame_Constants, camera: Camera, now: astronomy.Time, state: Sea_State, dt: f64) -> gpu.Address {
	cmd     := frame.cmd
	axes    := earth.axes(camera.position)
	moved   := camera.position - s.camera
	jumped  := !s.started || linalg.length(moved) > 10_000
	if !jumped { s.place += {linalg.dot(moved, axes.east), linalg.dot(moved, axes.north)} }
	s.camera = camera.position
	before  := s.current
	s.current = 1 - before

	if !s.started {
		// The shader reads the last ones, so they have to exist.
		for t in s.slopes[before] {
			gpu.cmd_begin_rendering(cmd, WAVE_PIXELS, {{texture = t, load_op = .Clear}})
			gpu.cmd_end_rendering(cmd)
		}
		s.started = true
	}

	toward :: proc(from, length: f64) -> [2]f32 {
		sin, cos := math.sincos(math.to_radians(from))
		return {f32(-sin * length), f32(-cos * length)}
	}
	PERIOD    :: 2048 // s, as in waves.slang
	FOAM_LIFE :: 3.5  // s
	constants := Waves_Constants{
		cells     = gpu.buffer_address(s.device, s.cells),
		wind      = toward(state.wind_from, state.wind),
		swell     = toward(state.swell_from, state.swell),
		sizes     = {f32(WAVE_SIZES[0]), f32(WAVE_SIZES[1]), f32(WAVE_SIZES[2])},
		time      = f32(math.mod(f64(now), PERIOD)),
		height    = f32(state.height),
		sharpness = f32(state.sharpness),
		keep      = f32(math.exp(-dt / FOAM_LIFE)),
		foam      = 1 if state.foam > 0 else 0,
	}
	gpu.cmd_set_pipeline(cmd, s.rows)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {WAVE_PIXELS, WAVE_SQUARES, 1})
	gpu.cmd_set_pipeline(cmd, s.columns)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {WAVE_PIXELS, WAVE_SQUARES, 1})

	data: Sea_Data
	sea := &data.sea
	for i in 0..<WAVE_SQUARES {
		offsets, slopes := s.offsets[i], s.slopes[s.current][i]
		constants.square = u32(i)
		constants.before = gpu.texture_index(s.device, s.slopes[before][i])
		gpu.cmd_begin_rendering(cmd, WAVE_PIXELS, {{texture = offsets, load_op = .Dont_Care}, {texture = slopes, load_op = .Dont_Care}})
		gpu.cmd_set_pipeline(cmd, s.maps)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, 3)
		gpu.cmd_end_rendering(cmd)
		gpu.cmd_make_mipmaps(cmd, offsets)
		gpu.cmd_make_mipmaps(cmd, slopes)

		start := s.place / WAVE_SIZES[i]
		start -= {math.floor(start.x), math.floor(start.y)}
		sea.squares[i] = {
			start   = {f32(start.x), f32(start.y)},
			size    = f32(WAVE_SIZES[i]),
			offsets = gpu.texture_index(s.device, offsets),
			slopes  = gpu.texture_index(s.device, slopes),
		}
	}

	height := earth.height(camera.position)
	s.reach = SEA_REACH * (1 - math.smoothstep(2500.0, 5000.0, height))
	sea.time        = constants.time
	sea.wave_height = f32(sea_wave_height(state))
	sea.roughness   = f32(0.0008 + 0.0006 * state.wind) // Cox and Munk measured 0.003 + 0.005 * wind for all waves together
	sea.foam        = f32(state.foam)
	sea.reach       = f32(s.reach)
	sea.mirror      = gpu.texture_index(s.device, s.mirror)
	sea.use_mirror  = f32(1 - math.smoothstep(15_000.0, 40_000.0, height))
	sea.middle, sea.width = sea_directions(camera, axes, f64(frame.size.x) / f64(frame.size.y))

	// The sky as seen from the water.
	low := camera
	low.position += axes.up * (min(height, 5) - height)
	data.mirror = frame_constants_make(low, now, frame.size)
	data.mirror.sunlight = frame_constants.sunlight
	data.mirror.skylight = frame_constants.skylight
	data.mirror.shadows  = frame_constants.shadows

	buffer  := s.buffers[frame.index]
	address := gpu.buffer_address(s.device, buffer)
	copy(gpu.buffer_bytes(s.device, buffer), mem.ptr_to_bytes(&data))

	mirror_constants := Sky_Constants{frame = address + gpu.Address(offset_of(Sea_Data, mirror))}
	gpu.cmd_begin_rendering(cmd, MIRROR_SIZE, {{texture = s.mirror, load_op = .Dont_Care}})
	gpu.cmd_set_pipeline(cmd, s.mirror_pipeline)
	gpu.cmd_push_constants(cmd, &mirror_constants)
	gpu.cmd_draw(cmd, 3)
	gpu.cmd_end_rendering(cmd)
	return address
}

// The surface with waves. After the terrain, which is what is below the water.
sea_draw :: proc(s: ^Sea_Renderer, cmd: ^gpu.Command_Buffer, frame: gpu.Address) {
	if s.reach <= 0 { return }
	constants := Sky_Constants{frame = frame}
	gpu.cmd_set_pipeline(cmd, s.surface_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw_indexed(cmd, s.indices, 0, RINGS * SPOKES * 6)
}

// Which directions are on the screen, as an angle from north to east and how far that goes to both sides.
@(private="file")
sea_directions :: proc(camera: Camera, axes: earth.Axes, aspect: f64) -> (middle, width: f32) {
	look   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	// If we see the point below us, or nearly, it's all directions.
	below := -axes.up
	ahead := linalg.dot(below, look.forward)
	MARGIN :: 0.1
	if ahead > 0 && abs(linalg.dot(below, look.right)) < ahead * extent.x + MARGIN && abs(linalg.dot(below, look.up)) < ahead * extent.y + MARGIN {
		return f32(camera.heading), math.PI
	}
	furthest := 0.0
	for x in ([2]f64{-1, 1}) {
		for y in ([2]f64{-1, 1}) {
			corner := look.forward + look.right * extent.x * x + look.up * extent.y * y
			angle  := math.atan2(linalg.dot(corner, axes.east), linalg.dot(corner, axes.north)) - camera.heading
			furthest = max(furthest, abs(math.remainder(angle, math.TAU)))
		}
	}
	return f32(camera.heading), f32(min(furthest + 0.05, math.PI)) // a bit more, as waves also move sideways
}
