package truenorth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"

/*
Cascaded shadow maps for trees and buildings: orthographic depth maps rendered from the light direction. A point is in shadow if its light-space
depth exceeds the stored one.

Three nested cascades around the camera trade range against resolution.
*/
Near_Shadow_Maps :: struct {
	maps:       [NEAR_SHADOWS]gpu.Texture,
	places:     [NEAR_SHADOWS]Near_Shadow_Place, // parameters of the last render of each cascade
	redraw:     bit_set[0..<NEAR_SHADOWS],      // cascades to render in this frame
	right, up, sun: [3]f64, // light-space basis
	anchor:     [3]f64,
	frame:      int,
	constants:  Near_Shadows,
	buffers:    [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Near_Shadows
}

Near_Shadow_Place :: struct {
	center:    [3]f64,
	half_size: f64, // 0 if not rendered yet
}

NEAR_SHADOWS       :: 3
NEAR_SHADOW_PIXELS :: 2048                 // must match shadow.slang
NEAR_SHADOW_SIZES  :: [NEAR_SHADOWS]f64{150, 1400, 6000} // m, half extents. The last cascade only contains buildings.
NEAR_SHADOW_DEPTH  :: 9000.0               // m, must match frame.slang

// Must match frame.slang.
Near_Shadow :: struct {
	center:    [3]f32,
	half_size: f32,
	shadow:    u32,
}

Near_Shadows :: struct {
	show:      b32,
	right, up: [3]f32,
	maps:      [NEAR_SHADOWS]Near_Shadow,
}

near_shadows_create :: proc(s: ^Near_Shadow_Maps, device: ^gpu.Device) -> gpu.Error {
	for &m      in s.maps    { m = gpu.texture_create(device, {size = NEAR_SHADOW_PIXELS, format = .D32_Float}) or_return }
	for &buffer in s.buffers { buffer = gpu.buffer_create(device, size_of(Near_Shadows)) or_return }
	return nil
}

// Updates the cascade placement, and schedules the cascades to render in this frame.
near_shadows_place :: proc(s: ^Near_Shadow_Maps, device: ^gpu.Device, ground: ^Ground, camera: Camera, sun: [3]f64, show, jumped: bool) {
	MOST_ABOVE :: 6000 // m. Not discernible from higher altitude.
	axes  := earth.axes(camera.position)
	above := max(earth.height(camera.position) - ground_height(ground, camera.position), 0)
	s.redraw    = {}
	s.constants = {}
	s.frame    += 1
	if !show || linalg.dot(sun, axes.up) < 0.01 || above > MOST_ABOVE {
		s.places = {}
		return
	}

	s.sun   = sun
	s.right = linalg.normalize(linalg.cross(sun, [3]f64{0, 0, 1} if abs(sun.z) < 0.9 else {1, 0, 0}))
	s.up    = linalg.cross(s.right, sun)
	s.constants.show = true
	s.constants.right, s.constants.up = vec3_f32(s.right), vec3_f32(s.up)
	if jumped || linalg.distance(s.anchor, camera.position) > 10_000 { s.anchor = camera.position }

	// Centered on the ground below the camera. The extents grow with height, at decreasing resolution.
	sizes := NEAR_SHADOW_SIZES
	for sizes[0] < 600 && above > sizes[0] * 1.5 { sizes[0] *= 2 }
	under := camera.position - axes.up * above
	for &place, i in s.places {
		// The outer cascades have little screen-space motion, so they are updated in alternate frames.
		EVERY, TURN := [NEAR_SHADOWS]int{1, 8, 32}, [NEAR_SHADOWS]int{0, 0, 4}
		if jumped || place.half_size == 0 || s.frame % EVERY[i] == TURN[i] || linalg.distance(place.center, under) > sizes[i] / 7 {
			s.redraw += {i}
			// Snapped to texels, to prevent shimmering.
			pixel := sizes[i] * 2 / NEAR_SHADOW_PIXELS
			from  := under - s.anchor
			place.half_size = sizes[i]
			place.center    = s.anchor + sun * linalg.dot(from, sun) +
				s.right * math.round(linalg.dot(from, s.right) / pixel) * pixel + s.up * math.round(linalg.dot(from, s.up) / pixel) * pixel
		}
		s.constants.maps[i] = {vec3_f32(place.center - camera.position), f32(place.half_size), gpu.texture_index(device, s.maps[i])}
	}
}

// Tests whether a caster can affect the cascade. `depth` is the range from its center along the light axis, in both directions.
near_shadows_reach :: proc(s: ^Near_Shadow_Maps, index: int, around: Sphere, depth := NEAR_SHADOW_DEPTH) -> bool {
	from := around.center - s.places[index].center
	size := s.places[index].half_size + around.radius
	return abs(linalg.dot(from, s.right)) < size && abs(linalg.dot(from, s.up)) < size && abs(linalg.dot(from, s.sun)) < depth
}

// Call after `forests_update` and `props_update`. Returns the GPU address of a `Near_Shadows`.
near_shadows_draw :: proc(
	s: ^Near_Shadow_Maps, forests: ^Forest_Renderer, buildings: ^Building_Renderer, props: ^Prop_Renderer, windsocks: ^Windsock_Renderer,
	ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address, camera: Camera,
) -> gpu.Address {
	cmd := frame.cmd
	if !forests.drawn && !buildings.near && !props.drawn && len(windsocks.near) == 0 {
		s.constants.show = false // avoids the sampling cost
		s.places = {}            // invalidated, as they are outdated when needed again
	} else {
		for i in s.redraw {
			gpu.cmd_begin_rendering(cmd, NEAR_SHADOW_PIXELS, {}, gpu.Depth_Target{texture = s.maps[i], load_op = .Clear})
			if i < TREE_SHADOWS { forests_draw_shadow(forests, cmd, frame.index, i) }
			buildings_draw_shadow(buildings, s, ground, cmd, frame_address, camera, i)
			if i < PROP_SHADOWS { props_draw_shadow(props, cmd, frame.index, i) }
			if i == 0 { windsocks_draw_shadow(windsocks, s, cmd, frame_address, camera, i) } // the other cascades lack the resolution
			gpu.cmd_end_rendering(cmd)
		}
	}
	copy(gpu.buffer_bytes(forests.device, s.buffers[frame.index]), mem.ptr_to_bytes(&s.constants))
	return gpu.buffer_address(forests.device, s.buffers[frame.index])
}
