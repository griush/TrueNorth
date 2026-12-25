package fsim

import "astronomy"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"
import "weather"

// How the sea is now, for the whole world.
Sea_State :: struct {
	wind:       f64, // m/s, at 10 m above the water, that made the waves
	wind_from:  f64, // degrees, like a compass: 0 comes from the north
	swell:      f64, // m, height of the waves from storms far away
	swell_from: f64, // degrees
}

/*
We don't follow storms over the ocean. But when it's windy here, it probably is there too, only from another direction.

The sea takes many hours to calm down, so without wind there are still small waves of an earlier one. This hardly changes winds of more than 5 m/s.
*/
sea_state :: proc(w: weather.Weather) -> Sea_State {
	EARLIER :: 2.5 // m/s
	wind := math.pow(math.pow(w.wind, 4) + math.pow(EARLIER, 4), 0.25)
	return {wind = wind, wind_from = w.wind_from, swell = 0.25 + 0.025 * w.wind, swell_from = w.wind_from - 40}
}

// Height of the waves in m, from trough to crest, on average for the highest third. Sailors call it the "significant wave height".
sea_wave_height :: proc(s: Sea_State) -> f64 {
	wind := 0.24 * s.wind * s.wind / 9.81 // after blowing for a day or so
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
	reach:       f32,
	mirror:      u32,
	use_mirror:  f32,
	foam_start:  [2]f32,
}

@(private="file")
Waves_Constants :: struct {
	cells:     gpu.Address,
	wind:      [2]f32,
	swell:     [2]f32,
	sizes:     [3]f32,
	time:      f32,
	keep:      f32,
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
		shader        = #load("build/shaders/sky_mirror.spv", []u32),
		color_formats = {.RGBA32_Float},
	}) or_return
	s.surface_pipeline = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/sea_surface.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
		blend         = .Alpha,
	}) or_return

	texture := gpu.Texture_Desc{size = WAVE_PIXELS, format = .RGBA16_Float, mipmaps = WAVE_MIPMAPS}
	for &t in s.offsets { t = gpu.texture_create(device, texture) or_return }
	for &set in s.slopes {
		for &t in set { t = gpu.texture_create(device, texture) or_return }
	}
	s.mirror = gpu.texture_create(device, {size = MIRROR_SIZE, format = .RGBA32_Float}) or_return
	s.cells  = gpu.buffer_create(device, WAVE_SQUARES * 2 * WAVE_PIXELS * WAVE_PIXELS * size_of([4]f32), gpu_only = true) or_return
	for &buffer in s.buffers { buffer = gpu.buffer_create(device, size_of(Sea_Data)) or_return }

	// The nearest rings first, so that the GPU can skip what is behind a wave.
	indices := make([dynamic]u32, 0, RINGS * SPOKES * 6)
	defer delete(indices)
	BAND :: 8
	for ring := 0; ring < RINGS; ring += BAND { append_grid(&indices, SPOKES + 1, {0, ring}, {SPOKES, ring + BAND}) }
	s.indices = gpu.buffer_create_from(device, indices[:]) or_return
	return nil
}

// Makes the waves of this frame. Before drawing anything that uses them. Returns where the shaders find a `Sea`.
sea_update :: proc(
	s: ^Sea_Renderer, frame: gpu.Frame, frame_constants: Frame_Constants,
	camera: Camera, now: astronomy.Time, state: Sea_State, dt: f64,
) -> gpu.Address {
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
		keep      = f32(math.exp(-dt / FOAM_LIFE)),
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
		draw_full_screen(cmd, s.maps, &constants, WAVE_PIXELS, offsets, slopes)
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
	sea.reach       = f32(s.reach)
	sea.mirror      = gpu.texture_index(s.device, s.mirror)
	FOAM_PERIOD :: 1024 // m, as in shaders/common/sea.slang
	sea.foam_start  = {f32(s.place.x - math.floor(s.place.x / FOAM_PERIOD) * FOAM_PERIOD), f32(s.place.y - math.floor(s.place.y / FOAM_PERIOD) * FOAM_PERIOD)}
	sea.use_mirror  = f32(1 - math.smoothstep(15_000.0, 40_000.0, height))

	// The sky as seen from the water.
	low := camera
	low.position += axes.up * (min(height, 5) - height)
	data.mirror = frame_constants_make(low, now, frame.size)
	data.mirror.moon_light = frame_constants.moon_light
	data.mirror.sunlight = frame_constants.sunlight
	data.mirror.skylight = frame_constants.skylight
	data.mirror.shadows  = frame_constants.shadows
	data.mirror.clouds   = frame_constants.clouds
	data.mirror.haze     = frame_constants.haze
	data.mirror.beams    = frame_constants.beams

	buffer  := s.buffers[frame.index]
	address := gpu.buffer_address(s.device, buffer)
	copy(gpu.buffer_bytes(s.device, buffer), mem.ptr_to_bytes(&data))

	mirror_constants := Only_Frame{frame = address + gpu.Address(offset_of(Sea_Data, mirror))}
	draw_full_screen(cmd, s.mirror_pipeline, &mirror_constants, MIRROR_SIZE, s.mirror)
	return address
}

// The surface with waves. After the terrain, which is what is below the water.
sea_draw :: proc(s: ^Sea_Renderer, cmd: ^gpu.Command_Buffer, frame: gpu.Address) {
	if s.reach <= 0 { return }
	constants := Only_Frame{frame = frame}
	gpu.cmd_set_pipeline(cmd, s.surface_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw_indexed(cmd, s.indices, 0, RINGS * SPOKES * 6)
}
