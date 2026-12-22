package fsim

import "core:math"
import "core:slice"
import "forge:gpu"

// An Earth radius away from the origin, where f32 positions would visibly shake.
SCENE_CENTER :: [3]f64{6_378_137, 0, 0}

Box :: struct {
	position: [3]f64, // center of the base, relative to SCENE_CENTER
	size:     [3]f32,
	color:    [3]f32,
}

BOXES := [?]Box{
	{{   0,   10, 0}, {  1,   1,    1}, {0.80, 0.15, 0.10}},
	{{   3,   14, 0}, {  2,   2,    2}, {0.90, 0.60, 0.10}},
	{{  -8,   30, 0}, {  4,   4,   10}, {0.15, 0.50, 0.80}},
	{{  60,  300, 0}, { 20,  20,   80}, {0.70, 0.70, 0.75}},
	{{-900, 5000, 0}, {200, 200, 1000}, {0.55, 0.55, 0.60}},
}

// Structs from here to the end must match those with the same names in shaders/.
Box_Vertex :: struct {
	position: [3]f32,
	normal:   [3]f32, // which way the surface faces, for lighting
}

Box_Constants :: struct {
	camera:   matrix[4, 4]f32,
	vertices: gpu.Address,
	position: [3]f32, // relative to the camera
	size:     [3]f32,
	color:    [3]f32,
}

Ground_Constants :: struct {
	right:       [3]f32, // to the right edge of the screen, at 1 meter from the camera
	up:          [3]f32, // to the top edge
	forward:     [3]f32,
	grid_offset: [2]f32, // camera position within the grid
	height:      f32,    // of the camera above the ground
	near:        f32,
}

// The ground's pattern repeats every this many meters.
GRID_PERIOD :: 1000

Scene :: struct {
	device:          ^gpu.Device,
	box_pipeline:    gpu.Pipeline,
	ground_pipeline: gpu.Pipeline,
	box_vertices:    gpu.Buffer,
	depth:           gpu.Texture,
	depth_size:      [2]int,
}

// Nothing to clean up on errors: destroying the device takes care of it.
scene_create :: proc(device: ^gpu.Device, color_format: gpu.Format) -> (scene: Scene, err: gpu.Error) {
	scene.device = device

	scene.box_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/box.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {color_format},
		depth_format   = .D32_Float,
		depth_compare  = .Greater, // reversed-Z: greater is nearer
		depth_write    = true,
	}) or_return

	scene.ground_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/ground.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {color_format},
		depth_format   = .D32_Float,
		depth_compare  = .Greater_Equal, // the sky has depth 0, which is also the clear value
		depth_write    = true,
	}) or_return

	vertices := box_vertices()
	scene.box_vertices = gpu.buffer_create(device, size_of(vertices)) or_return
	copy(gpu.buffer_bytes(device, scene.box_vertices), slice.to_bytes(vertices[:]))
	return
}

scene_draw :: proc(scene: ^Scene, frame: gpu.Frame, camera: Camera) -> gpu.Error {
	// The depth target must be as large as the window.
	if scene.depth_size != frame.size {
		if scene.depth != {} {
			gpu.device_wait_idle(scene.device) // the previous frame may still be using it
			gpu.texture_destroy(scene.device, scene.depth)
			scene.depth = {}
		}
		scene.depth      = gpu.texture_create(scene.device, {size = frame.size, format = .D32_Float}) or_return
		scene.depth_size = frame.size
	}

	aspect := f64(frame.size.x) / f64(frame.size.y)
	cmd := frame.cmd

	gpu.cmd_begin_rendering(cmd, frame.size,
		{{texture = frame.target, load_op = .Dont_Care}}, // the ground and sky cover everything
		gpu.Depth_Target{texture = scene.depth, load_op = .Clear, clear_depth = 0},
	)

	gpu.cmd_set_pipeline(cmd, scene.box_pipeline)
	box_constants := Box_Constants{
		camera   = camera_matrix(camera, aspect),
		vertices = gpu.buffer_address(scene.device, scene.box_vertices),
	}
	for box in BOXES {
		// The subtraction happens in f64. Only its result, which is small, becomes f32.
		relative := SCENE_CENTER + box.position - camera.position
		box_constants.position = vec3_f32(relative)
		box_constants.size     = box.size
		box_constants.color    = box.color
		gpu.cmd_push_constants(cmd, &box_constants)
		gpu.cmd_draw(cmd, BOX_VERTEX_COUNT)
	}

	// Drawn last, so the GPU can skip most pixels that are already covered.
	axes   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	ground_constants := Ground_Constants{
		right       = vec3_f32(axes.right * extent.x),
		up          = vec3_f32(axes.up    * extent.y),
		forward     = vec3_f32(axes.forward),
		// Same idea: the shader only needs to know where in the repeating pattern we are.
		grid_offset = {
			f32(math.mod(camera.position.x - SCENE_CENTER.x, GRID_PERIOD)),
			f32(math.mod(camera.position.y - SCENE_CENTER.y, GRID_PERIOD)),
		},
		height      = f32(camera.position.z - SCENE_CENTER.z),
		near        = f32(camera.near),
	}
	gpu.cmd_set_pipeline(cmd, scene.ground_pipeline)
	gpu.cmd_push_constants(cmd, &ground_constants)
	gpu.cmd_draw(cmd, 3)

	gpu.cmd_end_rendering(cmd)
	return nil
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
