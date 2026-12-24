package fsim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"
import "weather"

/*
Draws the clouds, and makes what everything else needs to know about them: where they are, and where their shadows are. Explained in
shaders/common/cloud_field.slang, cloud_noise.slang, cloud_map.slang and clouds.slang.
*/
Cloud_Renderer :: struct {
	device:          ^gpu.Device,
	map_pipeline:    gpu.Pipeline,
	shadow_pipeline: gpu.Pipeline,
	march_pipeline:  gpu.Pipeline,
	gather_pipeline: gpu.Pipeline,
	show_pipeline:   gpu.Pipeline,
	shape, detail:   gpu.Texture, // 3D noise
	has_noise:       bool,
	noise_buffer:    gpu.Buffer,
	noise_pipelines: [2]gpu.Pipeline,

	clouds:          gpu.Texture, // the map
	shadow:          gpu.Texture,
	row:             int, // of the maps, to renew next
	drawn:           weather.Clouds, // what the maps were made for: the most there is around the camera
	chosen:          weather.Clouds, // by the weather, at the camera
	by_hand:         bool,
	changed:         bool, // so much that all of them have to be made again
	buffers:         [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Clouds_Data, and `cells` after it
	cells:           [CELLS * CELLS]Cloud_Cell, // the weather around the camera
	cell_row:        int, // to renew next
	planet:          [PLANET_CELLS.x * PLANET_CELLS.y]u32, // and that of the whole planet
	planet_row:      int,
	planet_rows:     int, // that have something in them
	planet_time:     f64, // of the weather in there
	planet_buffers:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,

	// The last two are the result of this frame and of the last one, in turns.
	size:            [2]int, // of those, half of the screen
	marched:         Cloud_Image,
	gathered:        [2]Cloud_Image,
	current:         int,
	number:          u32, // of the frame
	from_space:      bool,
	has_last:        bool,
	last_camera:     matrix[4, 4]f32,
	last_position:   [3]f64,
	last_drift:      [2]f64,
}

@(private="file")
Cloud_Image :: struct {
	light:     gpu.Texture,
	distances: gpu.Texture,
}

// Must match the shaders.
@(private="file") CLOUD_WRAP    :: 409_600.0 // m
@(private="file") MAP_PIXELS    :: 2048
@(private="file") CLOUD_SHADOW_PIXELS :: 1024
@(private="file") PARTS         :: 16 // frames to renew a map
@(private="file") SHAPE_SIZE    :: 128
@(private="file") DETAIL_SIZE   :: 64

@(private="file") CELLS        :: 32 // on each side of the map
@(private="file") PLANET_CELLS :: [2]int{256, 128}

@(private="file")
Cloud_Cell :: struct {
	cover:     f32,
	thickness: f32, // m
	layered:   f32,
	flat:      f32,
}

// Must match shaders/common/frame.slang.
Clouds_Data :: struct {
	last_camera:  matrix[4, 4]f32, // first, as Odin wants it at a multiple of 16 bytes, and Slang doesn't
	cells:        gpu.Address,
	planet:       gpu.Address,
	place:        [2]f32,
	square:       [2]i32,
	in_square:    [2]f32,
	lives:        f32,
	cover:        f32,
	base:         f32,
	thickness:    f32,
	rough:        f32,
	overcast:     f32,
	rising:       f32,
	high:         f32,
	high_moved:   [2]f32,
	high_wind:    [2]f32,
	map_texture:  u32,
	shadow:       u32,
	shape:        u32,
	detail:       u32,
	camera_moved: [3]f32,
}

@(private="file")
Cloud_Constants :: struct {
	frame:          gpu.Address,
	depth:          u32,
	light:          u32,
	distances:      u32,
	last_light:     u32,
	last_distances: u32,
	size:           [2]u32,
	turn:           [2]u32,
	keep:           f32,
	number:         u32,
	_:              u32,
}

clouds_create :: proc(c: ^Cloud_Renderer, device: ^gpu.Device) -> gpu.Error {
	c.device = device
	full_screen :: proc(device: ^gpu.Device, shader: []u32, entry: string, formats: []gpu.Format, blend := gpu.Blend.None) -> (gpu.Pipeline, gpu.Error) {
		return gpu.pipeline_create(device, {shader = shader, fragment_entry = entry, color_formats = formats, blend = blend})
	}
	maps, draw, noise := #load("build/shaders/cloud_map.spv", []u32), #load("build/shaders/clouds.spv", []u32), #load("build/shaders/cloud_noise.spv", []u32)
	c.map_pipeline    = full_screen(device, maps, "map_fragment",    {.RGBA8_Unorm}) or_return
	c.shadow_pipeline = full_screen(device, maps, "shadow_fragment", {.R8_Unorm}) or_return
	c.march_pipeline  = full_screen(device, draw, "march_fragment",  {.RGBA32_Float, .RG32_Float}) or_return
	c.gather_pipeline = full_screen(device, draw, "gather_fragment", {.RGBA32_Float, .RG32_Float}) or_return
	c.show_pipeline   = full_screen(device, draw, "show_fragment",   {WORLD_FORMAT}, .Alpha) or_return
	for entry, i in ([2]string{"shape", "detail"}) { c.noise_pipelines[i] = gpu.compute_pipeline_create(device, noise, entry) or_return }

	c.noise_buffer = gpu.buffer_create(device, SHAPE_SIZE * SHAPE_SIZE * SHAPE_SIZE + DETAIL_SIZE * DETAIL_SIZE * DETAIL_SIZE, gpu_only = true) or_return
	c.shape  = gpu.texture_create(device, {size = SHAPE_SIZE,  depth = SHAPE_SIZE,  format = .R8_Unorm, mipmaps = 7}) or_return
	c.detail = gpu.texture_create(device, {size = DETAIL_SIZE, depth = DETAIL_SIZE, format = .R8_Unorm, mipmaps = 6}) or_return
	c.clouds = gpu.texture_create(device, {size = MAP_PIXELS, format = .RGBA8_Unorm}) or_return
	c.shadow = gpu.texture_create(device, {size = CLOUD_SHADOW_PIXELS, format = .R8_Unorm}) or_return
	for &buffer in c.buffers        { buffer = gpu.buffer_create(device, size_of(Clouds_Data) + size_of(c.cells)) or_return }
	for &buffer in c.planet_buffers { buffer = gpu.buffer_create(device, size_of(c.planet)) or_return }
	return nil
}

// Call when the size of the window changes. The GPU must be done with the old one.
clouds_resize :: proc(c: ^Cloud_Renderer, size: [2]int) -> gpu.Error {
	images := [3]^Cloud_Image{&c.marched, &c.gathered[0], &c.gathered[1]}
	for image in images {
		if image.light     != {} { gpu.texture_destroy(c.device, image.light) }
		if image.distances != {} { gpu.texture_destroy(c.device, image.distances) }
		image^ = {}
	}
	quarter   := [2]int{max((size.x + 3) / 4, 1), max((size.y + 3) / 4, 1)}
	c.size     = quarter * 2
	c.has_last = false
	for image, i in images {
		pixels := quarter if i == 0 else c.size
		image.light     = gpu.texture_create(c.device, {size = pixels, format = .RGBA32_Float}) or_return
		image.distances = gpu.texture_create(c.device, {size = pixels, format = .RG32_Float}) or_return
	}
	return nil
}

// What the weather is, and where the camera is on its map. See Air_Map.
Cloud_View :: struct {
	planet:  ^weather.Planet, // nil when somebody chose the weather by hand: then it's the same everywhere
	weather: weather.Weather,
	place:   [2]f64,
}

// The clouds at the camera, and up to 200 km around it. Returns how they are at the camera.
@(private="file")
clouds_update_cells :: proc(c: ^Cloud_Renderer, view: Cloud_View, place: [2]f64, camera: Camera, everything: bool) -> (here: weather.Conditions) {
	clouds := view.weather.clouds
	if view.planet == nil {
		here = {cover = clouds.cover, thickness = clouds.thickness, layered = f64(int(clouds.kind == .Stratus)), flat = f64(int(clouds.kind == .Stratocumulus))}
		for &cell in c.cells { cell = {f32(here.cover), f32(here.thickness), f32(here.layered), f32(here.flat)} }
		return
	}
	SIZE :: CLOUD_WRAP / CELLS
	axes := earth.axes(camera.position)
	for row in 0..<(CELLS if everything else 1) {
		y := (c.cell_row + row) % CELLS
		for x in 0..<CELLS {
			// The closest of all places that this cell stands for.
			from := ([2]f64{f64(x), f64(y)} + 0.5) * SIZE - place
			from -= {math.round(from.x / CLOUD_WRAP), math.round(from.y / CLOUD_WRAP)} * CLOUD_WRAP
			at   := earth.location(camera.position + axes.east * from.x + axes.north * from.y)
			w    := weather.conditions_at(view.planet, weather.direction(at.latitude, at.longitude))
			c.cells[y * CELLS + x] = {f32(w.cover), f32(w.thickness), f32(w.layered), f32(w.flat)}
		}
	}
	c.cell_row = (c.cell_row + 1) % CELLS
	at := earth.location(camera.position)
	return weather.conditions_at(view.planet, weather.direction(at.latitude, at.longitude))
}

// For the clouds seen from space. All of it at once would take too long for one frame.
@(private="file")
clouds_update_planet :: proc(c: ^Cloud_Renderer, view: Cloud_View) {
	pack :: proc(cover, layered, thickness, high: f64) -> u32 {
		byte :: proc(v: f64) -> u32 { return u32(clamp(v, 0, 1) * 255 + 0.5) }
		return byte(cover) | byte(layered) << 8 | byte(thickness / 3000) << 16 | byte(high) << 24
	}
	if view.planet == nil {
		clouds := view.weather.clouds
		for &cell in c.planet { cell = pack(clouds.cover, 1 if clouds.kind == .Stratus else 0, clouds.thickness, clouds.high) }
		c.planet_rows = 0 // so that all of them are new when it's that of the planet again
		return
	}
	if abs(view.planet.time - c.planet_time) > 3600 { c.planet_rows = 0 } // somebody changed the time
	c.planet_time = view.planet.time
	rows := 1 if c.planet_rows >= PLANET_CELLS.y else PLANET_CELLS.y / 8
	for _ in 0..<rows {
		latitude := (0.5 - (f64(c.planet_row) + 0.5) / f64(PLANET_CELLS.y)) * math.PI
		for x in 0..<PLANET_CELLS.x {
			w := weather.conditions_at(view.planet, weather.direction(latitude, ((f64(x) + 0.5) / f64(PLANET_CELLS.x) * 2 - 1) * math.PI))
			c.planet[c.planet_row * PLANET_CELLS.x + x] = pack(w.cover, w.layered, w.thickness, w.high)
		}
		c.planet_row = (c.planet_row + 1) % PLANET_CELLS.y
	}
	c.planet_rows = min(c.planet_rows + rows, PLANET_CELLS.y)
}

// Whether they look the same as in the last frame. The weather changes all the time, but slowly: we don't have to draw everything again.
@(private="file")
clouds_alike :: proc(a, b: weather.Clouds) -> bool {
	return abs(a.cover - b.cover) < 0.004 && abs(a.base - b.base) < 5 && abs(a.thickness - b.thickness) < 10 && abs(a.high - b.high) < 0.01
}

// First of everything, as all light depends on it. Returns where the shaders find a `Clouds`.
clouds_prepare :: proc(c: ^Cloud_Renderer, frame: gpu.Frame, view: Cloud_View, camera: Camera, jumped: bool) -> gpu.Address {
	w, clouds := view.weather, view.weather.clouds
	if !c.has_noise {
		c.has_noise = true
		addresses  := [2]gpu.Address{gpu.buffer_address(c.device, c.noise_buffer), 0}
		addresses[1] = addresses[0] + SHAPE_SIZE * SHAPE_SIZE * SHAPE_SIZE
		for size, i in ([2]int{SHAPE_SIZE, DETAIL_SIZE}) {
			texture := c.shape if i == 0 else c.detail
			gpu.cmd_set_pipeline(frame.cmd, c.noise_pipelines[i])
			gpu.cmd_push_constants(frame.cmd, &addresses)
			gpu.cmd_dispatch(frame.cmd, {size / 16, size / 4, size / 4}) // each thread makes 4 places
			gpu.cmd_copy_to_texture(frame.cmd, c.noise_buffer, 0 if i == 0 else SHAPE_SIZE * SHAPE_SIZE * SHAPE_SIZE, texture)
			gpu.cmd_make_mipmaps(frame.cmd, texture)
		}
	}

	wrap :: proc(p: [2]f64, size: f64) -> [2]f32 { return {f32(p.x - size * math.floor(p.x / size)), f32(p.y - size * math.floor(p.y / size))} }
	from   := math.to_radians(w.wind_from)
	wind   := [2]f64{-math.sin(from), -math.cos(from)}
	place  := view.place - w.drift
	square := [2]f64{math.floor(place.x / weather.THERMAL_SPACING), math.floor(place.y / weather.THERMAL_SPACING)}
	inside := place - square * weather.THERMAL_SPACING

	far    := jumped || linalg.distance(camera.position, c.last_position) > 2000
	moved  := camera.position - c.last_position
	axes   := earth.axes(camera.position)
	// The clouds moved as well. So a cloud that is there now, was somewhere else relative to the camera.
	drift  := w.drift - c.last_drift
	moved  -= axes.east * drift.x + axes.north * drift.y

	settings  := clouds
	changed   := jumped || !clouds_alike(clouds, c.chosen) || (view.planet == nil) != c.by_hand
	c.chosen   = clouds
	c.by_hand  = view.planet == nil
	here      := clouds_update_cells(c, view, place, camera, changed)
	for cell in c.cells {
		clouds.cover     = max(clouds.cover, f64(cell.cover))
		clouds.thickness = max(clouds.thickness, f64(cell.thickness))
	}
	// Heights in the map are parts of this one. In large steps, as each time it changes the whole map has to be made again.
	clouds.thickness = math.ceil(clouds.thickness / 500) * 500
	c.changed        = changed || clouds.thickness != c.drawn.thickness
	c.drawn          = clouds

	height := earth.height(camera.position)
	planet := c.planet_buffers[frame.index]
	c.from_space = height > 15_000 // a bit before we see the clouds of the whole planet
	if c.from_space {
		clouds_update_planet(c, view)
		copy(gpu.buffer_bytes(c.device, planet), mem.slice_to_bytes(c.planet[:]))
	}

	buffer := c.buffers[frame.index]
	data := Clouds_Data{
		cells        = gpu.buffer_address(c.device, buffer) + size_of(Clouds_Data),
		planet       = gpu.buffer_address(c.device, planet),
		place        = wrap(place, CLOUD_WRAP),
		square       = {i32(square.x), i32(square.y)},
		in_square    = {f32(inside.x), f32(inside.y)},
		lives        = f32(w.age / weather.LIFE),
		cover        = f32(clouds.cover),
		base         = f32(clouds.base),
		thickness    = f32(clouds.thickness),
		rough        = f32(math.lerp(math.lerp(1.5, 1.2, here.flat), 0.6, here.layered)),
		overcast     = f32(weather.overcast(settings) * (1 - math.smoothstep(20_000.0, 45_000.0, height))),
		rising       = f32(math.mod(w.age * 0.6, CLOUD_WRAP)), // m, which makes them boil slowly
		high         = f32(clouds.high),
		high_moved   = wrap(-w.drift * 2, CLOUD_WRAP * 7), // up there the wind is faster
		high_wind    = {f32(wind.x), f32(wind.y)},
		map_texture  = gpu.texture_index(c.device, c.clouds),
		shadow       = gpu.texture_index(c.device, c.shadow),
		shape        = gpu.texture_index(c.device, c.shape),
		detail       = gpu.texture_index(c.device, c.detail),
		camera_moved = vec3_f32(moved),
		last_camera  = c.last_camera,
	}
	bytes := gpu.buffer_bytes(c.device, buffer)
	copy(bytes, mem.ptr_to_bytes(&data))
	copy(bytes[size_of(Clouds_Data):], mem.slice_to_bytes(c.cells[:]))

	c.has_last      = c.has_last && !far && !changed
	c.last_position = camera.position
	c.last_drift    = w.drift
	return gpu.buffer_address(c.device, buffer)
}

// The maps, before anything that is in the light. `address` is where the shaders will find the constants of the frame.
clouds_draw_maps :: proc(c: ^Cloud_Renderer, frame: gpu.Frame, address: gpu.Address) {
	if c.drawn.cover <= 0 && !c.changed { return }

	constants := Only_Frame{frame = address}
	draw :: proc(cmd: ^gpu.Command_Buffer, pipeline: gpu.Pipeline, texture: gpu.Texture, size, part: int, everything: bool, constants: ^Only_Frame) {
		gpu.cmd_begin_rendering(cmd, size, {{texture = texture, load_op = .Dont_Care if everything else .Load}})
		if !everything { gpu.cmd_set_scissor(cmd, {0, size / PARTS * part}, {size, size / PARTS}) }
		gpu.cmd_set_pipeline(cmd, pipeline)
		gpu.cmd_push_constants(cmd, constants)
		gpu.cmd_draw(cmd, 3)
		gpu.cmd_end_rendering(cmd)
	}
	draw(frame.cmd, c.map_pipeline,    c.clouds, MAP_PIXELS,           c.row, c.changed, &constants)
	draw(frame.cmd, c.shadow_pipeline, c.shadow, CLOUD_SHADOW_PIXELS, c.row, c.changed, &constants)
	c.row = (c.row + 1) % PARTS
}

// On top of a finished `picture`, where `depth` says how far everything is.
clouds_draw :: proc(c: ^Cloud_Renderer, frame: gpu.Frame, picture, depth: gpu.Texture, address: gpu.Address, camera: matrix[4, 4]f32) {
	defer {
		c.last_camera = camera
		c.number     += 1
	}
	if c.drawn.cover <= 0 && c.drawn.high <= 0 && !c.from_space {
		c.has_last = false
		return
	}
	cmd  := frame.cmd
	last := c.gathered[c.current]
	c.current = 1 - c.current
	now  := c.gathered[c.current]
	if !c.has_last {
		// The shader has to know that there is something in it.
		gpu.cmd_begin_rendering(cmd, c.size, {{texture = last.light, load_op = .Clear}, {texture = last.distances, load_op = .Clear}})
		gpu.cmd_end_rendering(cmd)
	}

	TURNS := [4][2]u32{{0, 0}, {1, 1}, {1, 0}, {0, 1}}
	constants := Cloud_Constants{
		frame          = address,
		depth          = gpu.texture_index(c.device, depth),
		last_light     = gpu.texture_index(c.device, last.light),
		last_distances = gpu.texture_index(c.device, last.distances),
		size           = {u32(c.size.x / 2), u32(c.size.y / 2)},
		turn           = TURNS[c.number % 4],
		keep           = 1 if c.has_last else 0,
		number         = c.number % 1024,
	}
	draw_full_screen(cmd, c.march_pipeline, &constants, c.size / 2, c.marched.light, c.marched.distances)

	constants.size      = {u32(c.size.x), u32(c.size.y)}
	constants.light     = gpu.texture_index(c.device, c.marched.light)
	constants.distances = gpu.texture_index(c.device, c.marched.distances)
	draw_full_screen(cmd, c.gather_pipeline, &constants, c.size, now.light, now.distances)

	constants.light     = gpu.texture_index(c.device, now.light)
	constants.distances = gpu.texture_index(c.device, now.distances)
	gpu.cmd_begin_rendering(cmd, frame.size, {{texture = picture, load_op = .Load}})
	gpu.cmd_set_pipeline(cmd, c.show_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw(cmd, 3)
	gpu.cmd_end_rendering(cmd)
	c.has_last = true
}
