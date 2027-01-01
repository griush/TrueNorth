package truenorth

import "astronomy"
import "base:runtime"
import "core:image/jpeg"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "terrain"
import "weather"

// From here to `Scene`, structs must match those of the same name in shaders/.
Plane_Constants :: struct {
	frame:    gpu.Address,
	vertices: gpu.Address,
	rotation: [4]f32, // quaternion: x, y, z, w
	position: [3]f32, // camera-relative
}

Plane_Vertex :: struct {
	position: [3]f32, // in the design frame
	normal:   [3]f32,
	color:    [4]f32,
	gloss:    f32,
}

Only_Frame :: struct {
	frame: gpu.Address,
}

Stars_Constants :: struct {
	frame: gpu.Address,
	stars: gpu.Address,
}

Star :: struct {
	direction: [3]f32,
	magnitude: f32,
	color:     [3]f32,
}

// See shaders/common/frame.slang.
Frame_Constants :: struct {
	camera:           matrix[4, 4]f32,
	stars_rotation:   [4]f32,
	right:            [3]f32,
	near:             f32,
	up:               [3]f32,
	height:           f32,
	forward:          [3]f32,
	screen_height:    f32,
	screen_size:      [2]f32,

	stretched_up:     [3]f32,
	stretched_radius: f32,
	stretched_height: f32,
	surface_term:     f32,

	east:             [3]f32,
	local_up:         [3]f32,
	north:            [3]f32,
	from_axis:        [3]f32,
	axis_distance:    f32,
	normal_radius:    f32,
	sin_latitude:     f32,
	cos_latitude:     f32,

	sun_direction:    [3]f32,
	moon_light:       f32,
	moon_direction:   [3]f32,
	moon_size:        f32,
	moon_rotation:    [4]f32,
	moon_map:         u32,
	moon_brightness:  f32,
	moon_place:       [3]f32,
	sun_size:         f32,
	eclipse:          b32,
	shadow_moon:      [3]f32,
	shadow_umbra:     f32,
	shadow_penumbra:  f32,

	season:           f32,
	noise_offset:     [3]f32,

	place:            [2]f32,
	colors:           u32,
	city_lights:      u32,

	sunlight:         gpu.Address,
	skylight:         gpu.Address,
	shadow_light:     gpu.Address,
	shadows:          gpu.Address,
	sea:              gpu.Address,
	clouds:           gpu.Address,

	air_reach:        f32,
	air_light:        u32,
	air_passed:       u32,
	air_sky:          u32,
	air_scale:        f32,
	view_middle:      f32,
	view_width:       f32,
	beams:            f32,
	haze:             f32,
	adapted:          u32,
	shift:            [2]f32,
	snow:             gpu.Address,
	snow_shift:       f32,
	noise:            u32,
	tile_colors:      u32,
	materials:        gpu.Address,
	near_shadows:     gpu.Address,
	lamps:            gpu.Address,
	lamp_reach:       f32,
	tree_reach:       f32,
	homes_lit:        f32,
	offices_lit:      f32,
	seconds:          f32,
	tint:             f32,
	reflections:      gpu.Address,
}

// Illuminance of a full Moon relative to the Sun.
MOONLIGHT :: 1.0 / 400_000

Light_Tables :: struct {
	sun:    Sunlight_Table,
	sky:    Skylight_Table,
	shadow: Shadow_Table,
}

// See noise.slang.
NOISE_PERIOD :: 131072.0 // m
NOISE_SIZE   :: 128

Scene :: struct {
	device:             ^gpu.Device,
	screen_format:      gpu.Format,
	plane_pipeline:     gpu.Pipeline,
	propeller_pipeline: gpu.Pipeline, // as above with alpha blending
	sky_pipeline:       gpu.Pipeline,
	stars_pipeline:     gpu.Pipeline,
	stars:              gpu.Buffer, // Star
	star_count:         int,
	sunlight:           gpu.Buffer, // Light_Tables
	shadow_table:       Shadow_Table,
	colors:             gpu.Texture, // global land albedo
	city_lights:        gpu.Texture, // global night lights
	moon:               gpu.Texture,
	noise:              gpu.Texture, // white noise
	materials:          Ground_Materials,
	// Per frame in flight, as the GPU may still read the previous one.
	frame_constants:    [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	plane_vertices:     [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	shadows:            Shadow_Maps,
	near_shadows:       Near_Shadow_Maps,
	windsocks:          Windsock_Renderer,
	forests:            Forest_Renderer,
	buildings:          Building_Renderer,
	props:              Prop_Renderer,
	reflections:        Reflections,
	lights:             Light_Renderer,
	seconds:            f64, // elapsed time for blinking lights. Wraps every hour.
	sea:                Sea_Renderer,
	air:                Air_Renderer,
	clouds:             Cloud_Renderer,
	picture:            Picture,
	antialias:          Antialias,
	corners:            Corners,
	snow:               Snow_Map,
	depth:              gpu.Texture,
	depths:             [2]gpu.Texture, // `depth` is one of them, and the other is that of the previous frame, for reflections
	depth_size:         [2]int,
	screen_depth:       gpu.Texture, // depth at window resolution, only allocated if the render resolution differs
	screen_size:        [2]int,
}

// No cleanup on failure, as destroying the device releases everything.
scene_create :: proc(device: ^gpu.Device, screen_format: gpu.Format, models: ^Models) -> (scene: Scene, err: gpu.Error) {
	scene.device = device
	scene.screen_format = screen_format

	desc := gpu.Pipeline_Desc{
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater, // reversed-Z
		depth_write   = true,
	}

	desc.shader              = #load("build/shaders/plane.spv", []u32)
	desc.fragment_entry      = "solid_fragment"
	scene.plane_pipeline     = gpu.pipeline_create(device, desc) or_return
	desc.fragment_entry      = ""
	desc.blend               = .Alpha
	desc.depth_write         = false
	scene.propeller_pipeline = gpu.pipeline_create(device, desc) or_return

	desc.shader          = #load("build/shaders/sky.spv", []u32)
	desc.blend           = .None
	desc.depth_compare   = .Equal // the clear depth is 0, so this passes only for uncovered pixels
	scene.sky_pipeline   = gpu.pipeline_create(device, desc) or_return

	desc.shader          = #load("build/shaders/stars.spv", []u32)
	desc.blend           = .Add
	scene.stars_pipeline = gpu.pipeline_create(device, desc) or_return

	scene_read_assets(&scene) or_return

	tables := make([]Light_Tables, 1, context.temp_allocator)
	sunlight_table(&tables[0].sun)
	skylight_table(&tables[0].sky, &tables[0].sun)
	shadow_table(&tables[0].shadow)
	scene.shadow_table = tables[0].shadow
	scene.sunlight = gpu.buffer_create_from(device, tables) or_return

	scene.noise = noise_create(device) or_return
	materials_create(&scene.materials, device, models) or_return
	shadows_create(&scene.shadows, device) or_return
	near_shadows_create(&scene.near_shadows, device) or_return
	forests_create(&scene.forests, device, models) or_return
	buildings_create(&scene.buildings, device) or_return
	props_create(&scene.props, device) or_return
	reflections_create(&scene.reflections, device) or_return
	lights_create(&scene.lights, device) or_return
	sea_create(&scene.sea, device) or_return
	air_create(&scene.air, device) or_return
	clouds_create(&scene.clouds, device) or_return
	picture_create(&scene.picture, device, screen_format) or_return
	snow_create(&scene.snow, device) or_return
	antialias_create(&scene.antialias, device) or_return
	corners_create(&scene.corners, device) or_return
	for &buffer in scene.frame_constants {
		buffer = gpu.buffer_create(device, size_of(Frame_Constants)) or_return
	}
	for &buffer in scene.plane_vertices {
		buffer = gpu.buffer_create(device, MAX_PLANE_VERTICES * size_of(Plane_Vertex)) or_return
	}
	return
}

@(private="file")
scene_read_assets :: proc(scene: ^Scene) -> gpu.Error {
	scene.stars, scene.star_count = stars_create(scene.device) or_return
	scene.colors      = world_colors_create(scene.device) or_return
	scene.city_lights = world_lights_create(scene.device) or_return
	scene.moon        = moon_create(scene.device) or_return
	return nil
}

// Call when the assets change. The GPU must be idle.
scene_reload_assets :: proc(scene: ^Scene) -> gpu.Error {
	if scene.stars != {} { gpu.buffer_destroy(scene.device, scene.stars) }
	for texture in ([]gpu.Texture{scene.colors, scene.city_lights, scene.moon}) { gpu.texture_destroy(scene.device, texture) }
	scene.stars, scene.star_count = {}, 0
	return scene_read_assets(scene)
}

// Geometry of the aircraft in this frame. Empty without one.
Plane_Mesh :: struct {
	vertices: []Plane_Vertex, // up to MAX_PLANE_VERTICES
	solid:    int, // number of opaque vertices, at the start. The propeller follows.
}

MAX_PLANE_VERTICES :: 24 * 1024

// Per-frame scene parameters.
Scene_View :: struct {
	camera:            Camera,
	plane:             Plane_Mesh,
	plane_position:    [3]f64, // origin of the design frame
	plane_orientation: quaternion256,
	time:              astronomy.Time,
	hour:              f64, // local time below the camera, 0 to 24
	graphics:          Graphics,
	dt:                f64,  // s, since the last frame
	jumped:            bool, // discontinuous camera position
	clouds:            Cloud_View,
	sea:               Sea_State,
	models:            ^Models,
	model_version:     int, // LOD override, see models_draw
	snow:              ^weather.Snow,
	snow_shift:        f64, // m, offset of the snow line
}

scene_draw :: proc(scene: ^Scene, ground: ^Ground, screen: gpu.Frame, view: Scene_View) -> gpu.Error {
	camera, plane := view.camera, view.plane

	// Render resolution for all passes up to `picture_draw`.
	frame := screen
	part  := RESOLUTIONS[view.graphics.resolution]
	for &n in frame.size { n = max(int(math.round(f64(n) * part)), 1) }

	if scene.depth_size != frame.size || scene.screen_size != screen.size {
		if scene.depth != {} {
			gpu.device_wait_idle(scene.device) // the previous frame may still use it
			for &depth in scene.depths { gpu.texture_destroy(scene.device, depth); depth = {} }
			scene.depth = {}
			if scene.screen_depth != {} { gpu.texture_destroy(scene.device, scene.screen_depth) }
			scene.screen_depth = {}
		}
		picture_resize(&scene.picture, frame.size) or_return
		antialias_resize(&scene.antialias, frame.size) or_return
		corners_resize(&scene.corners, frame.size) or_return
		clouds_resize(&scene.clouds, frame.size) or_return
		for &depth in scene.depths { depth = gpu.texture_create(scene.device, {size = frame.size, format = .D32_Float}) or_return }
		if frame.size != screen.size { scene.screen_depth = gpu.texture_create(scene.device, {size = screen.size, format = .D32_Float}) or_return }
		scene.depth_size, scene.screen_size = frame.size, screen.size
	}

	last_depth := scene.depth
	scene.depth = scene.depths[0 if scene.depth == scene.depths[1] else 1]

	constants   := frame_constants_make(camera, view.time, frame.size)
	lunar_eclipse(&constants, &scene.shadow_table, view.time)
	real_camera := constants.camera
	shift: [2]f32
	if view.graphics.antialias { shift = antialias_shift(&scene.antialias, &constants) }
	constants.sunlight = gpu.buffer_address(scene.device, scene.sunlight)
	constants.skylight = constants.sunlight + gpu.Address(offset_of(Light_Tables, sky))
	constants.shadow_light = constants.sunlight + gpu.Address(offset_of(Light_Tables, shadow))
	constants.snow     = snow_update(&scene.snow, frame, view.snow)
	constants.snow_shift = f32(view.snow_shift)
	constants.adapted  = picture_begin(&scene.picture, frame.cmd)
	constants.moon_map = gpu.texture_index(scene.device, scene.moon)
	constants.noise    = gpu.texture_index(scene.device, scene.noise)
	constants.colors   = gpu.texture_index(scene.device, scene.colors)
	constants.city_lights = gpu.texture_index(scene.device, scene.city_lights)
	constants.tile_colors = gpu.texture_index(scene.device, ground.colors)
	constants.tint        = f32(view.graphics.tint)
	constants.reflections = reflections_update(&scene.reflections, scene.device, frame, &scene.antialias, &scene.picture, last_depth, camera.position, view)
	homes, offices := windows_lit(view.hour)
	constants.homes_lit, constants.offices_lit = f32(homes), f32(offices)
	scene.seconds         = math.mod(scene.seconds + view.dt, 3600)
	constants.seconds     = f32(scene.seconds)
	buffer        := scene.frame_constants[frame.index]
	frame_address := gpu.buffer_address(scene.device, buffer)

	cmd := frame.cmd
	gpu.cmd_time(cmd, "Uploads")
	plane_buffer := scene.plane_vertices[frame.index]
	copy(gpu.buffer_bytes(scene.device, plane_buffer), slice.to_bytes(plane.vertices))
	ground_upload(ground, frame)
	models_update(view.models, cmd, view.dt)
	constants.materials = materials_update(&scene.materials, view.models, frame, earth.height(camera.position))

	plane_constants := Plane_Constants{
		frame    = frame_address,
		vertices = gpu.buffer_address(scene.device, plane_buffer),
		rotation = quaternion_f32(view.plane_orientation),
		position = vec3_f32(view.plane_position - camera.position),
	}

	gpu.cmd_time(cmd, "Clouds")
	from_space      := math.smoothstep(10_000.0, 45_000.0, earth.height(camera.position)) // transition from local to planetary atmospheric scattering
	constants.haze   = f32(math.lerp(haze(view.clouds.weather.visibility), 1, from_space))
	constants.beams  = f32(view.graphics.beams * (1 - from_space))
	constants.clouds = clouds_prepare(&scene.clouds, frame, view.clouds, camera, view.jumped)
	clouds_draw_maps(&scene.clouds, frame, frame_address)

	gpu.cmd_time(cmd, "Shadows")
	sun := linalg.normalize(astronomy.sun_position(view.time) - camera.position)
	near_shadows_place(&scene.near_shadows, scene.device, ground, camera, sun, view.graphics.near_shadows, view.jumped)
	constants.shadows = shadows_draw(&scene.shadows, ground, frame, camera, sun, plane_constants, plane, view.graphics)

	gpu.cmd_time(cmd, "Forests")
	forest_scale := max(view.graphics.forests, 0)
	constants.tree_reach = f32(FOREST_REACH * forest_scale)
	forests_update(&scene.forests, view.models, ground, frame, frame_address, camera, &scene.near_shadows, forest_scale)

	gpu.cmd_time(cmd, "Props")
	props_update(&scene.props, view.models, ground, frame, frame_address, camera, &scene.near_shadows)

	gpu.cmd_time(cmd, "Shadows")
	buildings_update(&scene.buildings, ground, view.graphics.buildings)
	constants.near_shadows = near_shadows_draw(&scene.near_shadows, &scene.forests, &scene.buildings, &scene.props, &scene.windsocks, ground, frame, frame_address, camera)

	gpu.cmd_time(cmd, "Lights")
	constants.lamp_reach = f32(lamp_reach(ground))
	constants.lamps = lights_draw_maps(&scene.lights, ground, frame, frame_address, camera, sun, view.jumped)

	gpu.cmd_time(cmd, "Waves")
	constants.sea = sea_update(&scene.sea, frame, constants, camera, view.time, view.sea, view.dt)

	gpu.cmd_time(cmd, "Atmosphere")
	air_update(&scene.air, frame, &constants, frame_address, real_camera, camera.position, view.jumped)
	copy(gpu.buffer_bytes(scene.device, buffer), mem.ptr_to_bytes(&constants))

	gpu.cmd_time(cmd, "Buildings")
	gpu.cmd_begin_rendering(cmd, frame.size, {}, gpu.Depth_Target{texture = scene.depth, load_op = .Clear, clear_depth = 0})
	buildings_draw_depth(&scene.buildings, ground, cmd, frame_address, camera, aspect_ratio(frame.size))
	gpu.cmd_end_rendering(cmd)

	gpu.cmd_time(cmd, "Plane")
	gpu.cmd_begin_rendering(cmd, frame.size,
		{{texture = scene.picture.image, load_op = .Dont_Care}}, // terrain and sky cover every pixel
		gpu.Depth_Target{texture = scene.depth, load_op = .Load},
	)

	gpu.cmd_set_pipeline(cmd, scene.plane_pipeline)
	gpu.cmd_push_constants(cmd, &plane_constants)
	gpu.cmd_draw(cmd, plane.solid)

	gpu.cmd_time(cmd, "Models")
	models_draw(view.models, cmd, frame_address, camera, view.model_version)

	gpu.cmd_time(cmd, "Props")
	props_draw(&scene.props, cmd, frame.index)

	gpu.cmd_time(cmd, "Forests")
	forests_draw(&scene.forests, view.models, cmd, frame_address, frame.index)

	gpu.cmd_time(cmd, "Buildings")
	buildings_draw(&scene.buildings, ground, cmd, frame_address, camera, aspect_ratio(frame.size))
	windsocks_draw(&scene.windsocks, cmd, frame_address, camera, aspect_ratio(frame.size))

	gpu.cmd_time(cmd, "Terrain")
	ground_draw(ground, cmd, frame_address, camera, frame.size)

	gpu.cmd_time(cmd, "Runways")
	airports_draw(&ground.airports, cmd, frame_address, camera)

	// Skipped at high altitude, without near geometry.
	if view.graphics.show_corners && view.graphics.corners > 0 && earth.height(camera.position) < 15_000 {
		gpu.cmd_end_rendering(cmd)
		gpu.cmd_time(cmd, "SSAO")
		corners_draw(&scene.corners, frame, frame_address, scene.picture.image, scene.depth, view.graphics.corners, real_camera, camera.position, view.jumped)
		gpu.cmd_begin_rendering(cmd, frame.size, {{texture = scene.picture.image, load_op = .Load}}, gpu.Depth_Target{texture = scene.depth, load_op = .Load})
	} else {
		scene.corners.has_last = false
	}

	gpu.cmd_time(cmd, "Sky")
	sky_constants := Only_Frame{frame = frame_address}
	gpu.cmd_set_pipeline(cmd, scene.sky_pipeline)
	gpu.cmd_push_constants(cmd, &sky_constants)
	gpu.cmd_draw(cmd, 3)

	gpu.cmd_time(cmd, "Stars")
	if scene.star_count > 0 {
		stars_constants := Stars_Constants{
			frame = frame_address,
			stars = gpu.buffer_address(scene.device, scene.stars),
		}
		gpu.cmd_set_pipeline(cmd, scene.stars_pipeline)
		gpu.cmd_push_constants(cmd, &stars_constants)
		gpu.cmd_draw(cmd, scene.star_count * 6)
	}

	gpu.cmd_time(cmd, "Sea")
	if ground_sees_sea(ground, camera, aspect_ratio(frame.size), scene.sea.reach) { sea_draw(&scene.sea, cmd, frame_address) }

	gpu.cmd_time(cmd, "Lights")
	lights_draw(&scene.lights, ground, cmd, frame_address, camera, aspect_ratio(frame.size))
	airports_draw_lights(&ground.airports, cmd, frame_address, camera, aspect_ratio(frame.size))

	gpu.cmd_end_rendering(cmd)

	gpu.cmd_time(cmd, "Clouds")
	clouds_draw(&scene.clouds, frame, scene.picture.image, scene.depth, frame_address, real_camera)

	// Transparent passes last, as they blend with the background.
	gpu.cmd_time(cmd, "Models")
	gpu.cmd_begin_rendering(cmd, frame.size, {{texture = scene.picture.image, load_op = .Load}}, gpu.Depth_Target{texture = scene.depth, load_op = .Load})
	models_draw(view.models, cmd, frame_address, camera, view.model_version, glass = true)
	gpu.cmd_time(cmd, "Propeller")
	plane_constants.vertices += gpu.Address(plane.solid * size_of(Plane_Vertex))
	gpu.cmd_set_pipeline(cmd, scene.propeller_pipeline)
	gpu.cmd_push_constants(cmd, &plane_constants)
	gpu.cmd_draw(cmd, len(plane.vertices) - plane.solid)

	gpu.cmd_end_rendering(cmd)

	gpu.cmd_time(cmd, "TAA")
	image := scene.picture.image
	if view.graphics.antialias {
		plane_constants.vertices = 0
		image = antialias_draw(
			&scene.antialias, frame, frame_address, image, scene.depth, &scene.clouds, &scene.picture,
			real_camera, camera.position, plane_constants, shift, view.jumped,
		)
	} else {
		scene.antialias.has_last = false
	}
	picture_draw(&scene.picture, screen, image, frame.size, view.graphics, view.dt, view.jumped)
	when BENCH { bench_end(&scene.picture, screen, ground, image, frame.size, scene.screen_format, view.graphics) or_return }
	if scene.screen_depth != {} { picture_draw_depth(&scene.picture, screen, scene.depth, scene.screen_depth) }
	return nil
}

// Aerosol density relative to the clearest preset. `visibility` is the meteorological range in m.
haze :: proc(visibility: f64) -> f64 {
	CONTRAST :: 3.9 // -ln(0.02): Koschmieder relation with a contrast threshold of 2%
	return max((CONTRAST / visibility - RAYLEIGH.g) / (MIE * 1.1), 1)
}

// Lunar eclipse: position of the Moon relative to the shadow of the Earth, and its attenuation.
lunar_eclipse :: proc(c: ^Frame_Constants, table: ^Shadow_Table, now: astronomy.Time) {
	shadow, ok := astronomy.earth_shadow(now)
	if !ok { return }
	c.shadow_moon     = vec3_f32(shadow.moon)
	c.shadow_umbra    = f32(shadow.umbra)
	c.shadow_penumbra = f32(shadow.penumbra)
	average, brightest := moon_in_shadow(table, shadow)
	c.moon_light *= f32(average)

	// As in `frame_constants_make`, lunar radiance must be consistent with the exposure. As moonlight fades, adaptation increases up to its limit, and in
	// totality it follows the residual illumination of the Moon.
	night := night_adaptation(f64(linalg.dot(c.sun_direction, c.local_up)))
	stops := min(-math.log2(average), 5.5) + math.log2(brightest)
	c.moon_brightness *= f32(math.pow(2, -stops * night))
}

// From 0 by day to 1 at night, by the sine of the solar elevation.
@(private="file")
night_adaptation :: proc(sun_height: f64) -> f64 { return math.smoothstep(0.02, -0.22, sun_height) }

// All computations that require f64 are done here, so that shaders only receive values of small magnitude.
frame_constants_make :: proc(camera: Camera, now: astronomy.Time, screen: [2]int) -> (c: Frame_Constants) {
	aspect   := aspect_ratio(screen)
	axes     := camera_axes(camera)
	extent   := camera_extent(camera, aspect)
	here     := earth.axes(camera.position)
	location := earth.location(camera.position)

	c.view_middle, c.view_width = visible_directions(camera, here, aspect)

	c.camera        = camera_matrix(camera, aspect)
	c.right         = vec3_f32(axes.right * extent.x)
	c.up            = vec3_f32(axes.up    * extent.y)
	c.forward       = vec3_f32(axes.forward)
	c.near          = f32(camera.near)
	c.height        = f32(location.height)
	c.screen_size   = {f32(screen.x), f32(screen.y)}
	c.screen_height = f32(screen.y)

	// Space scaled along the polar axis, so that the ellipsoid becomes a sphere. See atmosphere.slang.
	stretched := camera.position * [3]f64{1, 1, earth.EQUATOR_RADIUS / earth.POLE_RADIUS}
	radius    := linalg.length(stretched)
	c.stretched_up     = vec3_f32(stretched / radius)
	c.stretched_radius = f32(radius)
	c.stretched_height = f32(radius - earth.EQUATOR_RADIUS)
	c.surface_term     = f32((radius - earth.EQUATOR_RADIUS) * (radius + earth.EQUATOR_RADIUS))

	sin_lat, cos_lat := math.sincos(location.latitude)
	normal_radius    := earth.normal_radius(location.latitude)
	c.east          = vec3_f32(here.east)
	c.local_up      = vec3_f32(here.up)
	c.north         = vec3_f32(here.north)
	c.from_axis     = {f32(math.cos(location.longitude)), f32(math.sin(location.longitude)), 0}
	c.axis_distance = f32(normal_radius * cos_lat)
	c.normal_radius = f32(normal_radius)
	c.sin_latitude  = f32(sin_lat)
	c.cos_latitude  = f32(cos_lat)
	degrees := [2]f64{location.longitude, location.latitude} * math.DEG_PER_RAD
	c.place         = {f32(degrees.x), f32(degrees.y)}

	sun  := astronomy.sun_position(now) - camera.position
	moon := astronomy.moon_position(now) - camera.position
	c.moon_place = vec3_f32(moon)
	c.sun_size   = f32(astronomy.SUN_RADIUS / linalg.length(sun))
	c.eclipse    = b32(astronomy.eclipse_somewhere(now))
	sun          = linalg.normalize(sun)
	moon_distance  := linalg.length(moon)
	moon           /= moon_distance
	c.sun_direction  = vec3_f32(sun)
	c.moon_direction = vec3_f32(moon)
	c.moon_size      = f32(min(astronomy.MOON_RADIUS / moon_distance, 1))
	c.moon_rotation  = quaternion_f32(conj(astronomy.moon_orientation(now)))
	// The luminance of the lunar surface is constant in reality. The eye adapts locally to the Moon and the landscape, but global exposure would
	// saturate the lunar disk at night.
	night := night_adaptation(linalg.dot(sun, here.up))
	c.moon_brightness = f32(1.2 * math.pow(2, -11 * night))
	// Phase function of the Moon. A half Moon has only about a tenth of the illuminance of a full Moon, due to shadowing by the surface relief.
	full        := (1 - linalg.dot(sun, moon)) / 2
	c.moon_light = f32(MOONLIGHT * full * full * full)

	c.season = f32(weather.snow_season(f64(now)))
	for i in 0..<3 {
		c.noise_offset[i] = f32(camera.position[i] - math.floor(camera.position[i] / NOISE_PERIOD) * NOISE_PERIOD)
	}

	c.stars_rotation = quaternion_f32(astronomy.stars_orientation(now))
	return
}

noise_create :: proc(device: ^gpu.Device) -> (gpu.Texture, gpu.Error) {
	state := rand.create(1) // fixed seed, for deterministic patches
	context.random_generator = rand.default_random_generator(&state)
	numbers := make([]u8, NOISE_SIZE * NOISE_SIZE * NOISE_SIZE, context.temp_allocator)
	_ = rand.read(numbers)
	return gpu.texture_create(device, {size = NOISE_SIZE, depth = NOISE_SIZE, format = .R8_Unorm, pixels = numbers})
}

// All stars visible to the naked eye. Generated by tools/stars.
stars_create :: proc(device: ^gpu.Device) -> (buffer: gpu.Buffer, count: int, err: gpu.Error) {
	bytes, ok := asset_read("sky/stars.bin", "stars disabled", context.temp_allocator)
	count = len(bytes) / size_of(Star)
	if !ok || count == 0 { return {}, 0, nil }
	buffer = gpu.buffer_create(device, count * size_of(Star)) or_return
	copy(gpu.buffer_bytes(device, buffer), bytes)
	return
}

// Generated by `truenorth terrain world`.
world_colors_create :: proc(device: ^gpu.Device) -> (gpu.Texture, gpu.Error) {
	compressed, ok := asset_read("earth/world_colors.bin", "using a uniform land albedo", context.temp_allocator)
	if ok {
		blocks, err := terrain.world_colors_decompress(compressed)
		defer delete(blocks)
		if err == nil { return gpu.texture_create(device, {size = terrain.WORLD_COLORS_SIZE, format = .BC1_Srgb, pixels = blocks, mipmaps = terrain.WORLD_COLORS_MIPS}) }
		log.errorf("data/earth/world_colors.bin is corrupt: %v", err)
	}
	green := [8]u8{0xA6, 0x4A, 0xA6, 0x4A, 0, 0, 0, 0} // one BC block
	return gpu.texture_create(device, {size = 4, format = .BC1_Srgb, pixels = green[:]})
}

// Generated by `truenorth terrain lights`.
world_lights_create :: proc(device: ^gpu.Device) -> (gpu.Texture, gpu.Error) {
	compressed, ok := asset_read("earth/world_lights.bin", "night sky glow disabled", context.temp_allocator)
	if ok {
		blocks, err := terrain.world_lights_decompress(compressed)
		defer delete(blocks)
		if err == nil { return gpu.texture_create(device, {size = terrain.WORLD_LIGHTS_SIZE, format = .BC1_Srgb, pixels = blocks, mipmaps = terrain.WORLD_LIGHTS_MIPS}) }
		log.errorf("data/earth/world_lights.bin is corrupt: %v", err)
	}
	black: [8]u8
	return gpu.texture_create(device, {size = 4, format = .BC1_Srgb, pixels = black[:]})
}

// Lunar albedo from Lunar Reconnaissance Orbiter imagery, by NASA's Scientific Visualization Studio.
moon_create :: proc(device: ^gpu.Device) -> (texture: gpu.Texture, err: gpu.Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	grey := [4]u8{140, 140, 140, 255}
	bytes, ok := asset_read("sky/moon.jpg", "using a uniform lunar albedo", context.temp_allocator)
	if !ok { return gpu.texture_create(device, {size = 1, format = .RGBA8_Srgb, pixels = grey[:]}) }
	image, image_err := jpeg.load_from_bytes(bytes, {.alpha_add_if_missing}, context.temp_allocator)
	if image_err != nil || image.channels != 4 || image.depth != 8 {
		log.errorf("data/sky/moon.jpg is corrupt: %v", image_err)
		return gpu.texture_create(device, {size = 1, format = .RGBA8_Srgb, pixels = grey[:]})
	}

	// Mipmaps by box filtering, as the Moon is heavily minified.
	pixels := make([dynamic][4]u8, context.temp_allocator)
	append(&pixels, ..slice.reinterpret([][4]u8, image.pixels[:]))
	size, start, mipmaps := [2]int{image.width, image.height}, 0, 1
	for size.x % 2 == 0 && size.y % 2 == 0 {
		half := size / 2
		for y in 0..<half.y {
			for x in 0..<half.x {
				sum: [4]int
				for i in 0..<4 {
					p := pixels[start + (y * 2 + i / 2) * size.x + x * 2 + i % 2]
					sum += {int(p.r), int(p.g), int(p.b), int(p.a)}
				}
				append(&pixels, [4]u8{u8(sum.r / 4), u8(sum.g / 4), u8(sum.b / 4), u8(sum.a / 4)})
			}
		}
		start   += size.x * size.y
		size     = half
		mipmaps += 1
	}
	return gpu.texture_create(device, {
		size    = {image.width, image.height},
		format  = .RGBA8_Srgb,
		pixels  = slice.to_bytes(pixels[:]),
		mipmaps = mipmaps,
	})
}

// Full-screen pass that discards the previous contents of these targets.
draw_full_screen :: proc(cmd: ^gpu.Command_Buffer, pipeline: gpu.Pipeline, constants: ^$T, size: [2]int, textures: ..gpu.Texture) {
	targets: [4]gpu.Color_Target
	for t, i in textures { targets[i] = {texture = t, load_op = .Dont_Care} }
	gpu.cmd_begin_rendering(cmd, size, targets[:len(textures)])
	gpu.cmd_set_pipeline(cmd, pipeline)
	gpu.cmd_push_constants(cmd, constants)
	gpu.cmd_draw(cmd, 3)
	gpu.cmd_end_rendering(cmd)
}

/*
Index buffer of a grid from `low` to `high`, with `stride` vertices per row. Emitted in narrow strips, for reuse in the post-transform vertex
cache.
*/
append_grid :: proc(indices: ^[dynamic]u32, stride: int, low, high: [2]int, step := 1) {
	STRIP :: 16
	right := u32(step)
	for left := low.x; left < high.x; left += STRIP * step {
		for y := low.y; y < high.y; y += step {
			for x := left; x < min(left + STRIP * step, high.x); x += step {
				a := u32(y * stride + x)
				b := a + u32(stride * step)
				append(indices, a, a + right, b, b, a + right, b + right)
			}
		}
	}
}

vec3_f32 :: proc(v: [3]f64) -> [3]f32 {
	return {f32(v.x), f32(v.y), f32(v.z)}
}

// x, y, z, w, as in the shaders.
quaternion_f32 :: proc(q: quaternion256) -> [4]f32 {
	return {f32(q.x), f32(q.y), f32(q.z), f32(q.w)}
}
