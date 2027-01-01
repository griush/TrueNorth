package truenorth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"

/*
Shadows of the terrain and the aircraft, see shaders/common/shadow.slang and shaders/shadow.slang.

Terrain shadows are ray-marched on height maps: 4 nested squares around the camera (a clipmap), each 4 times larger at the same resolution. They are
rendered from the terrain mesh with an orthographic view from above, so they match the visible geometry.

Updates are amortized, as the light direction changes slowly: one level every two frames, in rotation. Heights are rendered in the first frame and
shadows computed in the second. Meanwhile the previous version of both remains in use.
*/
Shadow_Maps :: struct {
	device:           ^gpu.Device,
	heights_pipeline: gpu.Pipeline,
	shadow_pipeline:  gpu.Pipeline,
	plane_pipeline:   gpu.Pipeline,
	depth:            gpu.Texture, // depth buffer for `heights`
	levels:           [SHADOW_LEVELS]Shadow_Map,
	plane:            gpu.Texture,

	// Origin of the tangent plane of the maps. Relocated when the camera is too far from it.
	anchor:           [3]f64,
	axes:             earth.Axes,
	pixel:            f64, // m, texel size of the finest level
	next:             int,        // next level to update
	unfinished:       Shadow_Map, // the level being updated, heights only
	has_heights:      bool,       // `unfinished` is ready for the shadow pass
	buffers:          [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Shadow_Data
}

Shadow_Map :: struct {
	heights: gpu.Texture,
	shadow:  gpu.Texture,
	center:  [3]f64, // at the time of rendering
	size:    f64,    // m, side length
}

SHADOW_LEVELS :: 4
SHADOW_PIXELS :: 1024
PLANE_SHADOW_PIXELS :: 2048 // about 6 mm per texel
SHADOW_ANCHOR_DISTANCE :: 50_000 // m
@(private="file") LOWEST  :: -300_000.0 // m. The Earth curves away below the tangent plane.
@(private="file") HIGHEST :: 20_000.0
@(private="file") SUN_RADIUS :: 0.00465 // radians, angular radius

// From here on, must match shaders/common/frame.slang.
Shadow_Level :: struct {
	center:  [3]f32, // camera-relative
	size:    f32,
	heights: u32,
	shadow:  u32,
}

Shadows :: struct {
	east, north, up: [3]f32,
	sun_across:      [2]f32,
	sun_slopes:      [2]f32,
	levels:          [SHADOW_LEVELS]Shadow_Level,
	plane_center:    [3]f32,
	plane_right:     [3]f32,
	plane_up:        [3]f32,
	plane_radius:    f32,
	plane_map:       u32,
	show_terrain:    b32,
	show_plane:      b32,
}

Shadow_Constants :: struct {
	shadows: gpu.Address,
	level:   i32,
	_:       u32,
}

@(private="file")
Shadow_Data :: struct {
	shadows: Shadows,
	// Orthographic views from above and from the light, in the same format as regular cameras.
	views:   [SHADOW_LEVELS + 1]Frame_Constants,
}

shadows_create :: proc(s: ^Shadow_Maps, device: ^gpu.Device) -> gpu.Error {
	s.device = device
	s.heights_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/terrain.spv", []u32),
		vertex_entry   = "height_vertex",
		fragment_entry = "height_fragment",
		color_formats  = {.RG32_Float}, // height, and distance to the coastline
		depth_format   = .D32_Float,
		depth_compare  = .Greater,
		depth_write    = true,
	}) or_return
	s.shadow_pipeline = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/shadow.spv", []u32),
		color_formats = {.RG32_Float},
	}) or_return
	s.plane_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/plane.spv", []u32),
		vertex_entry   = "depth_vertex",
		fragment_entry = "depth_fragment",
		depth_format   = .D32_Float,
		depth_compare  = .Greater,
		depth_write    = true,
	}) or_return

	size := [2]int{SHADOW_PIXELS, SHADOW_PIXELS}
	s.depth = gpu.texture_create(device, {size = size, format = .D32_Float}) or_return
	s.plane = gpu.texture_create(device, {size = PLANE_SHADOW_PIXELS, format = .D32_Float}) or_return
	for &level in s.levels {
		level.heights = gpu.texture_create(device, {size = size, format = .RG32_Float}) or_return
		level.shadow  = gpu.texture_create(device, {size = size, format = .RG32_Float}) or_return
	}
	s.unfinished.heights = gpu.texture_create(device, {size = size, format = .RG32_Float}) or_return
	for &buffer in s.buffers { buffer = gpu.buffer_create(device, size_of(Shadow_Data)) or_return }
	return nil
}

// Call before any pass that samples the shadows. `plane` has a camera-relative position. Returns the GPU address of a `Shadows`.
shadows_draw :: proc(
	s: ^Shadow_Maps, ground: ^Ground, frame: gpu.Frame, camera: Camera,
	sun: [3]f64, plane: Plane_Constants, plane_mesh: Plane_Mesh, graphics: Graphics,
) -> gpu.Address {
	cmd     := frame.cmd
	buffer  := s.buffers[frame.index]
	address := gpu.buffer_address(s.device, buffer)
	data: Shadow_Data

	// The extent grows with height, at decreasing resolution.
	above := earth.height(camera.position) - ground_height(ground, camera.position)
	pixel := max(s.pixel, 8)
	for pixel < 32 && above > 300 * pixel       { pixel *= 2 }
	for pixel > 8  && above < 300 * pixel * 0.4 { pixel /= 2 }

	// Extent of a level, centered on the camera.
	place :: proc(s: ^Shadow_Maps, level: ^Shadow_Map, index: int, camera: [3]f64) {
		width := s.pixel * f64(int(1) << uint(2 * index))
		level.size = width * SHADOW_PIXELS
		// Snapped to texels, to prevent shimmering.
		from := camera - s.anchor
		east, north := math.round(linalg.dot(from, s.axes.east) / width) * width, math.round(linalg.dot(from, s.axes.north) / width) * width
		level.center = s.anchor + s.axes.east * east + s.axes.north * north
	}

	everything := pixel != s.pixel || linalg.distance(camera.position, s.anchor) > SHADOW_ANCHOR_DISTANCE + above
	if everything {
		s.pixel  = pixel
		s.anchor = camera.position - earth.axes(camera.position).up * earth.height(camera.position)
		s.axes   = earth.axes(s.anchor)
		s.next   = SHADOW_LEVELS - 1
		s.has_heights = false
		for &level, i in s.levels { place(s, &level, i, camera.position) }
	} else if s.has_heights {
		level := &s.levels[s.next]
		level.heights, s.unfinished.heights = s.unfinished.heights, level.heights
		level.center,  level.size           = s.unfinished.center,  s.unfinished.size
	} else {
		place(s, &s.unfinished, s.next, camera.position)
	}

	sh := &data.shadows
	sh.east, sh.north, sh.up = vec3_f32(s.axes.east), vec3_f32(s.axes.north), vec3_f32(s.axes.up)
	across := [2]f64{linalg.dot(sun, s.axes.east), linalg.dot(sun, s.axes.north)}
	height := math.asin(clamp(linalg.dot(sun, s.axes.up), -1, 1))
	sh.sun_across = {f32(across.x), f32(across.y)} / f32(max(linalg.length(across), 1e-6))
	// Slope of the light rays in m per m, for the upper and lower limb of the Sun.
	STEEPEST :: 1.5
	sh.sun_slopes = {f32(math.tan(clamp(height + SUN_RADIUS, -STEEPEST, STEEPEST))), f32(math.tan(clamp(height - SUN_RADIUS, -STEEPEST, STEEPEST)))}
	for level, i in s.levels {
		sh.levels[i] = {
			center  = vec3_f32(level.center - camera.position),
			size    = f32(level.size),
			heights = gpu.texture_index(s.device, level.heights),
			shadow  = gpu.texture_index(s.device, level.shadow),
		}
	}

	right   := linalg.normalize(linalg.cross(sun, [3]f64{0, 0, 1} if abs(sun.z) < 0.9 else {1, 0, 0}))
	upward  := linalg.cross(right, sun)
	radius: f32
	for v in plane_mesh.vertices { radius = max(radius, linalg.dot(v.position, v.position)) }
	radius = math.sqrt(radius) + 0.1
	sh.plane_center = plane.position
	sh.plane_right  = vec3_f32(right)
	sh.plane_up     = vec3_f32(upward)
	sh.plane_radius = radius
	sh.plane_map    = gpu.texture_index(s.device, s.plane)

	sh.show_terrain = b32(graphics.terrain_shadows)
	sh.show_plane   = b32(graphics.plane_shadows && len(plane_mesh.vertices) > 0)

	for level, i in s.levels {
		level := s.unfinished if i == s.next && !everything else level
		data.views[i] = view_from(s.axes.east, s.axes.north, s.axes.up, 0, level.size / 2, LOWEST, HIGHEST)
	}
	data.views[SHADOW_LEVELS] = view_from(right, upward, sun, plane.position, f64(radius), -f64(radius), f64(radius))
	copy(gpu.buffer_bytes(s.device, buffer), mem.ptr_to_bytes(&data))

	view :: proc(address: gpu.Address, i: int) -> gpu.Address {
		return address + gpu.Address(offset_of(Shadow_Data, views) + uintptr(i) * size_of(Frame_Constants))
	}

	draw_heights :: proc(s: ^Shadow_Maps, ground: ^Ground, cmd: ^gpu.Command_Buffer, level: Shadow_Map, view: gpu.Address) {
		gpu.cmd_begin_rendering(cmd, SHADOW_PIXELS,
			{{texture = level.heights, load_op = .Clear, clear_color = {-1e6, -1000, 0, 0}}},
			gpu.Depth_Target{texture = s.depth, load_op = .Clear},
		)
		gpu.cmd_set_pipeline(cmd, s.heights_pipeline)
		ground_draw_from_above(ground, cmd, view, level.center, s.axes, level.size / 2, level.size / SHADOW_PIXELS)
		gpu.cmd_end_rendering(cmd)
	}
	draw_shadow :: proc(s: ^Shadow_Maps, cmd: ^gpu.Command_Buffer, index: int, shadows: gpu.Address) {
		constants := Shadow_Constants{shadows = shadows, level = i32(index)}
		draw_full_screen(cmd, s.shadow_pipeline, &constants, SHADOW_PIXELS, s.levels[index].shadow)
	}

	if everything {
		#reverse for level, i in s.levels { // each level depends on the shadows of the next coarser one
			draw_heights(s, ground, cmd, level, view(address, i))
			draw_shadow(s, cmd, i, address)
		}
	} else if s.has_heights {
		draw_shadow(s, cmd, s.next, address)
		s.next        = (s.next + SHADOW_LEVELS - 1) % SHADOW_LEVELS
		s.has_heights = false
	} else {
		draw_heights(s, ground, cmd, s.unfinished, view(address, s.next))
		s.has_heights = true
	}

	constants := plane
	constants.frame = view(address, SHADOW_LEVELS)
	gpu.cmd_begin_rendering(cmd, PLANE_SHADOW_PIXELS, {}, gpu.Depth_Target{texture = s.plane, load_op = .Clear})
	gpu.cmd_set_pipeline(cmd, s.plane_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw(cmd, len(plane_mesh.vertices))
	gpu.cmd_end_rendering(cmd)
	return address
}

// Orthographic projection. The plane at `highest` in the direction `toward` has depth 1, the nearest.
@(private="file")
view_from :: proc(right, up, toward: [3]f64, center: [3]f32, half_size, lowest, highest: f64) -> (c: Frame_Constants) {
	r, u, t := right / half_size, up / half_size, toward / (highest - lowest)
	middle  := [3]f64{f64(center.x), f64(center.y), f64(center.z)}
	c.camera = (matrix[4, 4]f32)(matrix[4, 4]f64{
		r.x, r.y, r.z, -linalg.dot(r, middle),
		u.x, u.y, u.z, -linalg.dot(u, middle),
		t.x, t.y, t.z, -linalg.dot(t, middle) - lowest / (highest - lowest),
		0,   0,   0,   1,
	})
	c.local_up = vec3_f32(toward)
	return
}
