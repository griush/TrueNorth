package fsim

import "astronomy"
import "base:runtime"
import "core:image/jpeg"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "terrain"

Box :: struct {
	position: [3]f64, // center of the base, relative to what it's part of
	size:     [3]f32,
	color:    [3]f32,
}

// Something to see at places without detailed terrain: x = east, y = north, z = up.
BOXES := [?]Box{
	{{   0,   10, 0}, {  1,   1,    1}, {0.80, 0.15, 0.10}},
	{{   3,   14, 0}, {  2,   2,    2}, {0.90, 0.60, 0.10}},
	{{  -8,   30, 0}, {  4,   4,   10}, {0.15, 0.50, 0.80}},
	{{  60,  300, 0}, { 20,  20,   80}, {0.70, 0.70, 0.75}},
	{{-900, 5000, 0}, {200, 200, 1000}, {0.55, 0.55, 0.60}},
}

// Structs from here to `Scene` must match those with the same names in shaders/.
Box_Vertex :: struct {
	position: [3]f32,
	normal:   [3]f32, // which way the surface faces, for lighting
}

Box_Constants :: struct {
	frame:    gpu.Address,
	vertices: gpu.Address,
	rotation: [4]f32, // quaternion: x, y, z, w
	position: [3]f32, // relative to the camera
	size:     [3]f32,
	color:    [3]f32,
}

Plane_Constants :: struct {
	frame:    gpu.Address,
	vertices: gpu.Address,
	rotation: [4]f32, // quaternion: x, y, z, w
	position: [3]f32, // relative to the camera
}

Sky_Constants :: struct {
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

// Explained in shaders/common/frame.slang.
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
	map_fine:         [2]f32,
	map_coarse:       [2]f32,

	sun_direction:    [3]f32,
	moon_light:       f32,
	moon_direction:   [3]f32,
	moon_size:        f32,
	moon_rotation:    [4]f32,
	moon_map:         u32,
	moon_brightness:  f32,

	season:           f32,
	noise_offset:     [3]f32,

	place:            [2]f32,
	colors:           u32,

	sunlight:         gpu.Address,
	skylight:         gpu.Address,
	sea_grid:         b32,
	shadows:          gpu.Address,
	sea:              gpu.Address,
}

// Of a full Moon, compared to the Sun.
MOONLIGHT :: 1.0 / 400_000

Light_Tables :: struct {
	sun: Sunlight_Table,
	sky: Skylight_Table,
}

NOISE_PERIOD :: 65536.0 // m, see noise.slang

// Every star visible to the naked eye. Made by tools/stars.
STARS := #load("assets/stars.bin", []Star)

// The land from space, in a single image. Made by `build/terrain world`.
WORLD_COLORS := #load("assets/world_colors.bin")

// The colors of the Moon, from photos by the Lunar Reconnaissance Orbiter. By NASA's Scientific Visualization Studio.
MOON := #load("assets/moon.jpg")

Scene :: struct {
	device:         ^gpu.Device,
	box_pipeline:   gpu.Pipeline,
	plane_pipeline: gpu.Pipeline,
	propeller_pipeline: gpu.Pipeline, // the same, but transparent
	sky_pipeline: gpu.Pipeline,
	stars_pipeline: gpu.Pipeline,
	box_vertices:   gpu.Buffer,
	stars:          gpu.Buffer,
	sunlight:       gpu.Buffer, // Light_Tables
	colors:         gpu.Texture, // WORLD_COLORS
	moon:           gpu.Texture, // MOON
	// One for each frame that can be in flight, as the GPU may still be reading the previous one.
	frame_constants: [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	plane_vertices:  [gpu.FRAMES_IN_FLIGHT]gpu.Buffer,
	shadows:        Shadow_Maps,
	sea:            Sea_Renderer,
	picture:        Picture,
	depth:          gpu.Texture,
	depth_size:     [2]int,
}

// Nothing to clean up on errors: destroying the device takes care of it.
scene_create :: proc(device: ^gpu.Device, screen_format: gpu.Format) -> (scene: Scene, err: gpu.Error) {
	scene.device = device

	desc := gpu.Pipeline_Desc{
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {WORLD_FORMAT},
		depth_format   = .D32_Float,
		depth_write    = true,
	}

	desc.shader        = #load("build/shaders/box.spv", []u32)
	desc.depth_compare = .Greater // reversed-Z: greater is nearer
	scene.box_pipeline = gpu.pipeline_create(device, desc) or_return

	desc.shader          = #load("build/shaders/plane.spv", []u32)
	scene.plane_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.blend           = .Alpha
	desc.depth_write     = false
	scene.propeller_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.blend           = .None

	desc.shader          = #load("build/shaders/sky.spv", []u32)
	desc.depth_compare   = .Equal // it has depth 0, the clear value, so only pixels where nothing was drawn
	desc.depth_write     = false
	scene.sky_pipeline = gpu.pipeline_create(device, desc) or_return

	desc.shader          = #load("build/shaders/stars.spv", []u32)
	desc.blend           = .Add
	scene.stars_pipeline = gpu.pipeline_create(device, desc) or_return

	vertices := box_vertices()
	scene.box_vertices = gpu.buffer_create(device, size_of(vertices)) or_return
	copy(gpu.buffer_bytes(device, scene.box_vertices), slice.to_bytes(vertices[:]))

	scene.stars = gpu.buffer_create(device, slice.size(STARS)) or_return
	copy(gpu.buffer_bytes(device, scene.stars), slice.to_bytes(STARS))

	tables := new(Light_Tables, context.temp_allocator)
	sunlight_table(&tables.sun)
	skylight_table(&tables.sky, &tables.sun)
	scene.sunlight = gpu.buffer_create(device, size_of(tables^)) or_return
	copy(gpu.buffer_bytes(device, scene.sunlight), mem.ptr_to_bytes(tables))

	blocks, colors_err := terrain.world_colors_decompress(WORLD_COLORS)
	assert(colors_err == nil, "assets/world_colors.bin is broken")
	defer delete(blocks)
	scene.colors = gpu.texture_create(device, {
		size    = terrain.WORLD_COLORS_SIZE,
		format  = .BC1_Srgb,
		pixels  = blocks,
		mipmaps = terrain.WORLD_COLORS_MIPS,
	}) or_return

	scene.moon = moon_create(device) or_return

	shadows_create(&scene.shadows, device) or_return
	sea_create(&scene.sea, device) or_return
	picture_create(&scene.picture, device, screen_format) or_return
	for &buffer in scene.frame_constants {
		buffer = gpu.buffer_create(device, size_of(Frame_Constants)) or_return
	}
	for &buffer in scene.plane_vertices {
		buffer = gpu.buffer_create(device, size_of(Plane_Mesh{}.vertices)) or_return
	}
	return
}

scene_draw :: proc(scene: ^Scene, ground: ^Ground, frame: gpu.Frame, camera: Camera, plane: ^Plane_Mesh, plane_position: [3]f64, plane_orientation: quaternion256, now: astronomy.Time, graphics: Graphics, dt: f64, jumped: bool) -> gpu.Error {
	// These must be as large as the window.
	if scene.depth_size != frame.size {
		if scene.depth != {} {
			gpu.device_wait_idle(scene.device) // the previous frame may still be using it
			gpu.texture_destroy(scene.device, scene.depth)
			scene.depth = {}
		}
		picture_resize(&scene.picture, frame.size) or_return
		scene.depth      = gpu.texture_create(scene.device, {size = frame.size, format = .D32_Float}) or_return
		scene.depth_size = frame.size
	}

	constants := frame_constants_make(camera, now, frame.size)
	constants.sunlight = gpu.buffer_address(scene.device, scene.sunlight)
	constants.skylight = constants.sunlight + gpu.Address(offset_of(Light_Tables, sky))
	constants.sea_grid = b32(graphics.sea_grid)
	constants.moon_map = gpu.texture_index(scene.device, scene.moon)
	constants.colors   = gpu.texture_index(scene.device, scene.colors)
	buffer    := scene.frame_constants[frame.index]
	frame_address := gpu.buffer_address(scene.device, buffer)

	cmd := frame.cmd
	gpu.cmd_time(cmd, "Uploads")
	plane_buffer := scene.plane_vertices[frame.index]
	copy(gpu.buffer_bytes(scene.device, plane_buffer), slice.to_bytes(plane.vertices[:plane.count]))
	ground_upload(ground, frame)

	q := plane_orientation
	plane_constants := Plane_Constants{
		frame    = frame_address,
		vertices = gpu.buffer_address(scene.device, plane_buffer),
		rotation = {f32(q.x), f32(q.y), f32(q.z), f32(q.w)},
		position = vec3_f32(plane_position - camera.position),
	}

	gpu.cmd_time(cmd, "Shadows")
	sun := linalg.normalize(astronomy.sun_position(now) - camera.position)
	constants.shadows = shadows_draw(&scene.shadows, ground, frame, camera, sun, plane_constants, plane, graphics)

	gpu.cmd_time(cmd, "Waves")
	constants.sea = sea_update(&scene.sea, frame, constants, camera, now, graphics.sea, dt)
	copy(gpu.buffer_bytes(scene.device, buffer), mem.ptr_to_bytes(&constants))

	gpu.cmd_time(cmd, "Boxes")
	gpu.cmd_begin_rendering(cmd, frame.size,
		{{texture = scene.picture.image, load_op = .Dont_Care}}, // terrain and sky cover everything
		gpu.Depth_Target{texture = scene.depth, load_op = .Clear, clear_depth = 0},
	)

	gpu.cmd_set_pipeline(cmd, scene.box_pipeline)
	box_constants := Box_Constants{
		frame    = frame_address,
		vertices = gpu.buffer_address(scene.device, scene.box_vertices),
	}
	for place in PLACES {
		if !place.boxes { continue }
		base := earth.position(earth.location_degrees(place.latitude, place.longitude, 0))
		axes := earth.axes(base)
		base += axes.up * ground_height(ground, base)
		draw_boxes(cmd, &box_constants, BOXES[:], base - camera.position, earth.orientation(axes))
	}

	gpu.cmd_time(cmd, "Plane")
	gpu.cmd_set_pipeline(cmd, scene.plane_pipeline)
	gpu.cmd_push_constants(cmd, &plane_constants)
	gpu.cmd_draw(cmd, plane.solid)

	gpu.cmd_time(cmd, "Terrain")
	ground_draw(ground, cmd, frame_address, camera, f64(frame.size.x) / f64(frame.size.y))

	gpu.cmd_time(cmd, "Runways")
	airports_draw(&ground.airports, cmd, frame_address, camera)

	gpu.cmd_time(cmd, "Sky")
	sky_constants := Sky_Constants{frame = frame_address}
	gpu.cmd_set_pipeline(cmd, scene.sky_pipeline)
	gpu.cmd_push_constants(cmd, &sky_constants)
	gpu.cmd_draw(cmd, 3)

	gpu.cmd_time(cmd, "Stars")
	stars_constants := Stars_Constants{
		frame = frame_address,
		stars = gpu.buffer_address(scene.device, scene.stars),
	}
	gpu.cmd_set_pipeline(cmd, scene.stars_pipeline)
	gpu.cmd_push_constants(cmd, &stars_constants)
	gpu.cmd_draw(cmd, len(STARS) * 6)

	gpu.cmd_time(cmd, "Sea")
	sea_draw(&scene.sea, cmd, frame_address)

	// What is transparent comes last, as it mixes with what is behind it.
	gpu.cmd_time(cmd, "Propeller")
	plane_constants.vertices += gpu.Address(plane.solid * size_of(Plane_Vertex))
	gpu.cmd_set_pipeline(cmd, scene.propeller_pipeline)
	gpu.cmd_push_constants(cmd, &plane_constants)
	gpu.cmd_draw(cmd, plane.count - plane.solid)

	gpu.cmd_end_rendering(cmd)

	gpu.cmd_time(cmd, "Picture")
	picture_draw(&scene.picture, frame, graphics, dt, jumped)
	return nil
}

// Everything that needs the precision of f64 is calculated here, so that shaders only get small numbers.
frame_constants_make :: proc(camera: Camera, now: astronomy.Time, screen: [2]int) -> (c: Frame_Constants) {
	aspect   := f64(screen.x) / f64(screen.y)
	axes     := camera_axes(camera)
	extent   := camera_extent(camera, aspect)
	here     := earth.axes(camera.position)
	location := earth.location(camera.position)

	c.camera        = camera_matrix(camera, aspect)
	c.right         = vec3_f32(axes.right * extent.x)
	c.up            = vec3_f32(axes.up    * extent.y)
	c.forward       = vec3_f32(axes.forward)
	c.near          = f32(camera.near)
	c.height        = f32(location.height)
	c.screen_size   = {f32(screen.x), f32(screen.y)}
	c.screen_height = f32(screen.y)

	// Space stretched along the Earth's axis until the Earth is a sphere. See atmosphere.slang.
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
	c.map_fine      = {f32(math.mod(degrees.x, 0.01)), f32(math.mod(degrees.y, 0.01))}
	c.map_coarse    = {f32(math.mod(degrees.x, 10)),   f32(math.mod(degrees.y, 10))}

	sun  := linalg.normalize(astronomy.sun_position(now) - camera.position)
	moon := astronomy.moon_position(now) - camera.position
	moon_distance  := linalg.length(moon)
	moon           /= moon_distance
	c.sun_direction  = vec3_f32(sun)
	c.moon_direction = vec3_f32(moon)
	c.moon_size      = f32(min(astronomy.MOON_RADIUS / moon_distance, 1))
	to_moon := conj(astronomy.moon_orientation(now))
	c.moon_rotation = {f32(to_moon.x), f32(to_moon.y), f32(to_moon.z), f32(to_moon.w)}
	// Really it's always equally bright. But at night, eyes adapt to the Moon and to the landscape at the same time, each in its own
	// part of the image. Ours adapt to everything at once, so the Moon would become a white spot.
	night := math.smoothstep(0.02, -0.22, linalg.dot(sun, here.up))
	c.moon_brightness = f32(1.2 * math.pow(2, -11 * night))
	// The half that faces the Sun is lit, and we see more of it the further the two are apart in the sky. A half Moon only gives
	// about a tenth of the light of a full one, as the shadows of its mountains and rocks are longer.
	full        := (1 - linalg.dot(sun, moon)) / 2
	c.moon_light = f32(MOONLIGHT * full * full * full)

	c.season = f32(season(now))
	for i in 0..<3 {
		c.noise_offset[i] = f32(camera.position[i] - math.floor(camera.position[i] / NOISE_PERIOD) * NOISE_PERIOD)
	}

	stars := astronomy.stars_orientation(now)
	c.stars_rotation = {f32(stars.x), f32(stars.y), f32(stars.z), f32(stars.w)}
	return
}

moon_create :: proc(device: ^gpu.Device) -> (texture: gpu.Texture, err: gpu.Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	image, image_err := jpeg.load_from_bytes(MOON, {.alpha_add_if_missing}, context.temp_allocator)
	assert(image_err == nil && image.channels == 4, "assets/moon.jpg is broken")

	// The Moon is so small in the sky that it needs mipmaps: each pixel is the average of 4 in the one before.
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

// From 1, when there is most snow in the north, to -1, when there is most in the south. That is about 8 weeks
// after the shortest day, as snow piles up during the whole winter.
season :: proc(now: astronomy.Time) -> f64 {
	YEAR          :: 365.2425 * SECONDS_PER_DAY
	FEBRUARY_15TH :: 45 * SECONDS_PER_DAY // since January 1st, 1970
	return math.cos((f64(now) - FEBRUARY_15TH) / YEAR * math.TAU)
}

// `position` is where all boxes are relative to, itself relative to the camera. That subtraction happens
// in f64, and only its result, which is small, becomes f32.
draw_boxes :: proc(cmd: ^gpu.Command_Buffer, constants: ^Box_Constants, boxes: []Box, position: [3]f64, orientation: quaternion256) {
	constants.rotation = {f32(orientation.x), f32(orientation.y), f32(orientation.z), f32(orientation.w)}
	for box in boxes {
		constants.position = vec3_f32(position + linalg.quaternion256_mul_vector3(orientation, box.position))
		constants.size     = box.size
		constants.color    = box.color
		gpu.cmd_push_constants(cmd, constants)
		gpu.cmd_draw(cmd, BOX_VERTEX_COUNT)
	}
}

BOX_VERTEX_COUNT :: 6 * 6

// 1 meter in every direction, with the origin at the center of its base.
box_vertices :: proc() -> (vertices: [BOX_VERTEX_COUNT]Box_Vertex) {
	CORNERS :: [6][2]f32{{-1, -1}, {1, -1}, {1, 1}, {-1, -1}, {1, 1}, {-1, 1}}
	i := 0
	for axis in 0..<3 {
		for side in ([2]f32{-1, 1}) {
			for corner in CORNERS {
				position, normal: [3]f32
				normal[axis]           = side
				position[axis]         = side
				position[(axis+1) % 3] = corner.x
				position[(axis+2) % 3] = corner.y
				vertices[i] = {position * 0.5 + {0, 0, 0.5}, normal}
				i += 1
			}
		}
	}
	return
}

vec3_f32 :: proc(v: [3]f64) -> [3]f32 {
	return {f32(v.x), f32(v.y), f32(v.z)}
}