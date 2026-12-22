package fsim

import "core:math"
import "core:math/linalg"
import "core:slice"
import "flight"
import "forge:gpu"

// An Earth radius away from the origin, where f32 positions would visibly shake.
SCENE_CENTER :: [3]f64{6_378_137, 0, 0}

Box :: struct {
	position: [3]f64, // center of the base, relative to what it's part of
	size:     [3]f32,
	color:    [3]f32,
}

// Relative to SCENE_CENTER.
BOXES := [?]Box{
	{{   0,   10, 0}, {  1,   1,    1}, {0.80, 0.15, 0.10}},
	{{   3,   14, 0}, {  2,   2,    2}, {0.90, 0.60, 0.10}},
	{{  -8,   30, 0}, {  4,   4,   10}, {0.15, 0.50, 0.80}},
	{{  60,  300, 0}, { 20,  20,   80}, {0.70, 0.70, 0.75}},
	{{-900, 5000, 0}, {200, 200, 1000}, {0.55, 0.55, 0.60}},
}

// Placeholder until we can load real models. In the plane's own axes: x = right, y = forward, z = up.
AIRCRAFT_PARTS := [?]Box{
	{{ 0.0,  0.6, -0.70}, { 1.1, 3.4, 1.40}, {0.90, 0.90, 0.92}}, // cabin
	{{ 0.0,  2.8, -0.60}, { 0.9, 1.2, 0.85}, {0.75, 0.10, 0.10}}, // engine
	{{ 0.0, -2.9, -0.25}, { 0.5, 3.8, 0.60}, {0.90, 0.90, 0.92}}, // tail boom
	{{ 0.0,  0.8,  0.70}, {11.0, 1.5, 0.16}, {0.90, 0.90, 0.92}}, // wing
	{{-5.2,  0.8,  0.69}, { 0.6, 1.5, 0.18}, {0.80, 0.10, 0.10}}, // left wing tip, red like its light
	{{ 5.2,  0.8,  0.69}, { 0.6, 1.5, 0.18}, {0.10, 0.60, 0.15}}, // right wing tip, green
	{{ 0.0, -4.4,  0.10}, { 3.4, 0.9, 0.10}, {0.90, 0.90, 0.92}}, // horizontal tail
	{{ 0.0, -4.4,  0.20}, { 0.1, 1.0, 1.40}, {0.75, 0.10, 0.10}}, // vertical tail
	{{ 0.0,  2.4, -1.30}, { 0.2, 0.4, 0.70}, {0.15, 0.15, 0.15}}, // nose wheel
	{{-1.2,  0.2, -1.30}, { 0.2, 0.4, 0.60}, {0.15, 0.15, 0.15}}, // left wheel
	{{ 1.2,  0.2, -1.30}, { 0.2, 0.4, 0.60}, {0.15, 0.15, 0.15}}, // right wheel
}

// Structs from here to the end must match those with the same names in shaders/.
Box_Vertex :: struct {
	position: [3]f32,
	normal:   [3]f32, // which way the surface faces, for lighting
}

Box_Constants :: struct {
	camera:   matrix[4, 4]f32,
	vertices: gpu.Address,
	rotation: [4]f32, // quaternion: x, y, z, w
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

scene_draw :: proc(scene: ^Scene, frame: gpu.Frame, camera: Camera, plane: flight.State) -> gpu.Error {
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
	draw_boxes(cmd, &box_constants, BOXES[:],          SCENE_CENTER   - camera.position, 1)
	draw_boxes(cmd, &box_constants, AIRCRAFT_PARTS[:], plane.position - camera.position, plane.orientation)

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
