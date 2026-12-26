package fsim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"

/*
Shadows of trees and buildings. This is a "shadow map": a picture of the world as the Sun sees it, that only has how far away everything is. If
a point is further from the Sun than what is in the picture, then something is in front of it, and it's in the shadow.

One picture can't be large and sharp at the same time. So there are three around the camera, each larger than the one before ("cascades").
*/
Near_Shadow_Maps :: struct {
	maps:       [NEAR_SHADOWS]gpu.Texture,
	places:     [NEAR_SHADOWS]Near_Shadow_Place, // when each was drawn
	redraw:     bit_set[0..<NEAR_SHADOWS],      // which of them, in this frame
	right, up, sun: [3]f64, // which way they face
	anchor:     [3]f64,
	frame:      int,
	constants:  Near_Shadows,
	buffers:    [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Near_Shadows
}

Near_Shadow_Place :: struct {
	center:    [3]f64,
	half_size: f64, // 0 if it wasn't drawn yet
}

NEAR_SHADOWS       :: 3
NEAR_SHADOW_PIXELS :: 2048                 // as in shadow.slang
NEAR_SHADOW_SIZES  :: [NEAR_SHADOWS]f64{150, 1400, 6000} // m, half of a side. The last one is only for buildings.
NEAR_SHADOW_DEPTH  :: 9000.0               // m, as in frame.slang

// These must match frame.slang.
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

// Decides where they are, and which ones to draw again in this frame.
near_shadows_place :: proc(s: ^Near_Shadow_Maps, device: ^gpu.Device, ground: ^Ground, camera: Camera, sun: [3]f64, show, jumped: bool) {
	MOST_ABOVE :: 6000 // m. From higher up, we wouldn't see them.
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

	// They are around the ground below the camera. Higher up we see further, and less detail.
	sizes := NEAR_SHADOW_SIZES
	for sizes[0] < 600 && above > sizes[0] * 1.5 { sizes[0] *= 2 }
	under := camera.position - axes.up * above
	for &place, i in s.places {
		// The large ones move so little on the screen that they don't need to be new in every frame. Never both at once.
		EVERY, TURN := [NEAR_SHADOWS]int{1, 8, 32}, [NEAR_SHADOWS]int{0, 0, 4}
		if jumped || place.half_size == 0 || s.frame % EVERY[i] == TURN[i] || linalg.distance(place.center, under) > sizes[i] / 7 {
			s.redraw += {i}
			// In whole pixels, or they would shimmer when we move.
			pixel := sizes[i] * 2 / NEAR_SHADOW_PIXELS
			from  := under - s.anchor
			place.half_size = sizes[i]
			place.center    = s.anchor + sun * linalg.dot(from, sun) +
				s.right * math.round(linalg.dot(from, s.right) / pixel) * pixel + s.up * math.round(linalg.dot(from, s.up) / pixel) * pixel
		}
		s.constants.maps[i] = {vec3_f32(place.center - camera.position), f32(place.half_size), gpu.texture_index(device, s.maps[i])}
	}
}

// Could something here throw a shadow in the map? `depth` is how far from its center we look, towards the Sun and away from it.
near_shadows_reach :: proc(s: ^Near_Shadow_Maps, index: int, around: Sphere, depth := NEAR_SHADOW_DEPTH) -> bool {
	from := around.center - s.places[index].center
	size := s.places[index].half_size + around.radius
	return abs(linalg.dot(from, s.right)) < size && abs(linalg.dot(from, s.up)) < size && abs(linalg.dot(from, s.sun)) < depth
}

// After `forests_update`. Returns where the shaders find a `Near_Shadows`.
near_shadows_draw :: proc(
	s: ^Near_Shadow_Maps, forests: ^Forest_Renderer, buildings: ^Building_Renderer, windsocks: ^Windsock_Renderer,
	ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address, camera: Camera,
) -> gpu.Address {
	cmd := frame.cmd
	if !forests.drawn && !buildings.near && len(windsocks.near) == 0 {
		s.constants.show = false // it would only take time
		s.places = {}            // they are old when we get to a forest
	} else {
		for i in s.redraw {
			gpu.cmd_begin_rendering(cmd, NEAR_SHADOW_PIXELS, {}, gpu.Depth_Target{texture = s.maps[i], load_op = .Clear})
			if i < TREE_SHADOWS { forests_draw_shadow(forests, cmd, frame.index, i) }
			buildings_draw_shadow(buildings, s, ground, cmd, frame_address, camera, i)
			if i == 0 { windsocks_draw_shadow(windsocks, s, cmd, frame_address, camera, i) } // the others have too large pixels
			gpu.cmd_end_rendering(cmd)
		}
	}
	copy(gpu.buffer_bytes(forests.device, s.buffers[frame.index]), mem.ptr_to_bytes(&s.constants))
	return gpu.buffer_address(forests.device, s.buffers[frame.index])
}
