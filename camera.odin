package truenorth

import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:platform"

/*
World space is Earth-fixed (ECEF), in meters, see package earth. The up vector therefore depends on the position, and camera heading and pitch
are relative to the local tangent frame.

Positions are f64: at one Earth radius, f32 has a resolution of 0.5 m. To avoid f64 on the GPU, rendering is camera-relative: the camera position is
subtracted on the CPU in f64, and the difference is converted to f32. In shaders the camera is always at the origin.
*/
Camera :: struct {
	position:     [3]f64,
	heading:      f64, // radians, clockwise from north
	pitch:        f64, // radians, positive is up
	roll:         f64, // radians, positive lowers the right side. Only in the cockpit.
	fov_y:        f64, // radians, vertical
	near:         f64, // m, near plane. The far plane is at infinity.
}

Camera_Mode :: enum {
	Chase,   // follows the aircraft
	Cockpit, // at the eyes of the pilot
	Free,
}

NEAR_PLANE :: 0.05 // m. The canopy is close to the head.

aspect_ratio :: proc(size: [2]int) -> f64 { return f64(size.x) / f64(size.y) }

// Orthonormal camera basis.
Camera_Axes :: struct {
	right, up, forward: [3]f64,
}

camera_axes :: proc(camera: Camera) -> (axes: Camera_Axes) {
	sin_h, cos_h := math.sincos(camera.heading)
	sin_p, cos_p := math.sincos(camera.pitch)
	here := earth.axes(camera.position)
	ahead := here.north * cos_h + here.east * sin_h // horizontal
	axes.right   = here.east * cos_h - here.north * sin_h
	axes.forward = ahead * cos_p + here.up * sin_p
	axes.up      = here.up * cos_p - ahead * sin_p
	if camera.roll != 0 {
		sin_r, cos_r := math.sincos(camera.roll)
		axes.right, axes.up = axes.right * cos_r - axes.up * sin_r, axes.up * cos_r + axes.right * sin_r
	}
	return
}

// Half extents of the view frustum at a distance of 1 m.
camera_extent :: proc(camera: Camera, aspect: f64) -> [2]f64 {
	y := math.tan(camera.fov_y / 2)
	return {y * aspect, y}
}

// Direction through a point of the image, from -1 to 1, right and up.
camera_ray :: proc(camera: Camera, aspect: f64, at: [2]f64) -> [3]f64 {
	axes  := camera_axes(camera)
	place := at * camera_extent(camera, aspect)
	return linalg.normalize(axes.forward + axes.right * place.x + axes.up * place.y)
}

// Azimuth range covered by the frustum, as a center heading and a half angle.
visible_directions :: proc(camera: Camera, axes: earth.Axes, aspect: f64) -> (middle, width: f32) {
	look   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	// If the zenith or nadir is in view, or close to it, the range is the full circle.
	MARGIN :: 0.1
	for pole in ([2][3]f64{axes.up, -axes.up}) {
		ahead := linalg.dot(pole, look.forward)
		if ahead > 0 && abs(linalg.dot(pole, look.right)) < ahead * extent.x + MARGIN && abs(linalg.dot(pole, look.up)) < ahead * extent.y + MARGIN {
			return f32(camera.heading), math.PI
		}
	}
	furthest := 0.0
	for x in ([2]f64{-1, 1}) {
		for y in ([2]f64{-1, 1}) {
			corner := look.forward + look.right * extent.x * x + look.up * extent.y * y
			angle  := earth.heading(axes, corner) - camera.heading
			furthest = max(furthest, abs(math.remainder(angle, math.TAU)))
		}
	}
	return f32(camera.heading), f32(min(furthest + 0.05, math.PI)) // with a margin for the horizontal displacement of waves
}

/*
View-projection matrix for camera-relative positions. w is the distance along `forward`.

Reversed-Z with an infinite far plane: depth is near / distance, 1 at the near plane and 0 at infinity. The hyperbolic distribution of depth and the
floating-point distribution around 0 compensate each other, so a single buffer covers both the cockpit and the horizon.
*/
camera_matrix :: proc(camera: Camera, aspect: f64) -> matrix[4, 4]f32 {
	axes   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	r := axes.right / extent.x
	u := axes.up    / extent.y
	f := axes.forward
	m := matrix[4, 4]f64{
		r.x, r.y, r.z, 0,
		u.x, u.y, u.z, 0,
		0,   0,   0,   camera.near,
		f.x, f.y, f.z, 0,
	}
	return (matrix[4, 4]f32)(m)
}

CAMERA_SPEED :: 5.0 // m/s
CAMERA_SPRINT_BOOST :: 15.0 // m/s
CAMERA_WALK_HEIGHT :: 20.0 // m AGL. Below this the speed is constant, and above it proportional to height.
CAMERA_SENSITIVITY :: 0.0025 // radians per unit of mouse movement, at a field of view of 60 degrees

// Radians, right and up. Scaled with the field of view, for a constant angular rate on the screen.
@(private="file")
mouse_turn :: proc(camera: Camera, window: ^platform.Window) -> [2]f64 {
	return window.mouse_delta * {1, -1} * CAMERA_SENSITIVITY * math.tan(camera.fov_y / 2) / math.tan(f64(math.PI) / 6)
}

/*
Free camera. Call once per frame, with `dt` as the frame time.

The right mouse button enables rotation. WASD and QE translate along the camera axes, and Left Shift increases the speed.

Only translation is scaled by `dt`, as `mouse_delta` is already a displacement.
*/
camera_fly :: proc(camera: ^Camera, window: ^platform.Window, above_ground, dt: f64) {
	rmb := platform.mouse_down(window, .Right)
	platform.mouse_set_captured(window, rmb)

	if rmb {
		turn := mouse_turn(camera^, window)
		camera.heading += turn.x
		camera.pitch    = math.clamp(camera.pitch + turn.y, -math.PI / 2.0, math.PI / 2.0)
	}

	axes := camera_axes(camera^)
	move: [3]f64

	speed := CAMERA_SPEED
	if platform.key_down(window, .Left_Shift) {
		speed += CAMERA_SPRINT_BOOST
	}
	// Scaled with height, for a constant apparent speed.
	speed *= max(above_ground / CAMERA_WALK_HEIGHT, 1)

	if platform.key_down(window, .W) {
		move += axes.forward
	}
	if platform.key_down(window, .S) {
		move -= axes.forward
	}
	if platform.key_down(window, .A) {
		move -= axes.right
	}
	if platform.key_down(window, .D) {
		move += axes.right
	}
	if platform.key_down(window, .Q) {
		move -= axes.up
	}
	if platform.key_down(window, .E) {
		move += axes.up
	}

	camera.position += linalg.normalize(move) * dt * speed
}

// Places the free camera at a start position, looking along its heading. With an aircraft there, it is behind and beside it.
camera_place :: proc(camera: ^Camera, ground: ^Ground, place: Place, has_aircraft: bool) {
	EYES   :: 3.0  // m AGL
	AWAY   :: 13.0 // m
	BESIDE :: 40.0 // degrees
	place := place
	if place.on_ground { place.height = ground_height(ground, place_position(place)) + EYES }
	camera.position = place_position(place)
	camera.heading  = math.to_radians(place.heading)
	camera.pitch    = 0
	if has_aircraft {
		camera.heading  += math.to_radians(f64(BESIDE))
		camera.position -= camera_axes(camera^).forward * AWAY
		camera.pitch     = -math.atan(EYES / 1.5 / AWAY)
	}
}

// How the pilot looks around.
Head :: struct {
	look:   [2]f64, // radians, right and up from straight ahead
	lean:   [3]f64, // m, right, forward and up from where the eyes usually are
	zoom:   f64,    // 1 is none
	zoomed: f64,    // where the zoom moves to, set by the wheel
}

HEAD_AHEAD :: Head{zoom = 1, zoomed = 1}

// Turns the head with the mouse while the right button is held, leans sideways and up with the middle one, and zooms with the wheel. Call before `camera_cockpit`.
head_move :: proc(head: ^Head, camera: Camera, window: ^platform.Window) {
	MOST_ZOOM :: 8
	LEAN      :: 0.0006                  // m per pixel
	LEAST     :: [3]f64{-0.1, 0, -0.35}  // m, so that the head stays inside of the cabin
	MOST      :: [3]f64{0.3, 0, 0.03}
	turning := platform.mouse_down(window, .Right)
	leaning := platform.mouse_down(window, .Middle) && !turning
	platform.mouse_set_captured(window, turning || leaning)
	if turning { head.look += mouse_turn(camera, window) / head.zoom }
	if leaning { head.lean = linalg.clamp(head.lean + {window.mouse_delta.x, 0, -window.mouse_delta.y} * LEAN / head.zoom, LEAST, MOST) }
	head.zoomed = clamp(head.zoomed * math.pow(1.15, window.scroll_delta.y), 1, MOST_ZOOM)
}

// Camera at the eyes of the pilot, which are relative to the pose of the aircraft. It turns around itself, so that looking up doesn't reach the roof. Changes the field of view if zoomed, smoothly. Call once per frame.
camera_cockpit :: proc(camera: ^Camera, aircraft: Pose, eyes: [3]f64, head: ^Head, dt: f64) {
	LOOK     :: [2]f64{2.8, 1.45} // radians, limits
	ZOOM_LAG :: 0.08 // s, time constant
	head.zoom *= math.pow(head.zoomed / head.zoom, 1 - math.exp(-dt / ZOOM_LAG)) // by factors, so that it looks equally fast at any zoom
	head.look  = linalg.clamp(head.look, -LOOK, LOOK)
	turned   := linalg.quaternion_angle_axis_f64(-head.look.x, {0, 0, 1}) * linalg.quaternion_angle_axis_f64(head.look.y, {1, 0, 0})
	camera.position = aircraft.position + linalg.mul(aircraft.rotation, eyes + head.lean)
	camera.fov_y    = 2 * math.atan(math.tan(camera.fov_y / 2) / head.zoom)

	rotation := aircraft.rotation * turned
	view     := linalg.mul(rotation, [3]f64{0, 1, 0})
	right    := linalg.mul(rotation, [3]f64{1, 0, 0})
	here     := earth.axes(camera.position)
	camera.heading = earth.heading(here, view)
	camera.pitch   = math.asin(clamp(linalg.dot(view, here.up), -1, 1))
	camera.roll    = 0
	level         := camera_axes(camera^)
	camera.roll    = math.atan2(-linalg.dot(right, level.up), linalg.dot(right, level.right))
}

CHASE_DISTANCE :: 15.0 // m, behind the plane
CHASE_HEIGHT   :: 3.0  // m, above it
CHASE_LAG      :: 0.4  // s, time constant of the heading lag

/*
Chase camera. `direction` is the filtered direction of flight, and must persist between frames.

The direction follows the nose through a first-order low-pass filter, so that aircraft rotation is visible. Roll is not followed. The position is not
filtered, as any lag would appear as jitter.

`look` is an angular offset around the aircraft in radians, right and up, relative to the aircraft heading.

This only sets the position. `camera_stay_above` may correct it, and `camera_aim` then sets the orientation.
*/
camera_chase :: proc(camera: ^Camera, direction: ^[3]f64, plane: flight.State, look: [2]f64, dt: f64) {
	nose := flight.nose(plane)

	// Exponential smoothing, independent of the frame rate. A plain `(nose - direction) * dt / CHASE_LAG` would not be.
	direction^ += (nose - direction^) * (1 - math.exp(-dt / CHASE_LAG))
	direction^  = linalg.normalize(direction^)

	up := earth.axes(plane.position).up
	view_direction := look_around(direction^, up, look)
	camera.position = plane.position - view_direction * CHASE_DISTANCE + up * CHASE_HEIGHT
}

// Aims at a point slightly above the aircraft, which places it below the center of the screen.
camera_aim :: proc(camera: ^Camera, plane: flight.State) {
	target := plane.position + earth.axes(plane.position).up * CHASE_HEIGHT / 2
	view   := linalg.normalize(target - camera.position)
	here   := earth.axes(camera.position)
	camera.heading = earth.heading(here, view)
	camera.pitch   = math.asin(clamp(linalg.dot(view, here.up), -1, 1))
}

/*
Integrates the look input: `turn` is a rate from -1 to 1, right and up. The angle persists after release.
*/
camera_turn :: proc(look: ^[2]f64, turn: [2]f64, dt: f64) {
	SPEED  :: 2.0 // radians/s
	LOOK_Y :: 1.4 // radians, elevation limit
	look.x = math.remainder(look.x + turn.x * SPEED * dt, math.TAU) // wrapped to avoid unbounded growth
	look.y = clamp(look.y + turn.y * SPEED * dt, -LOOK_Y, LOOK_Y)
}

// Elevation is clamped, to avoid passing over the pole.
@(private="file")
look_around :: proc(direction, up: [3]f64, look: [2]f64) -> [3]f64 {
	if look == 0 { return direction }
	sin_elevation := clamp(linalg.dot(direction, up), -1, 1)
	flat          := linalg.normalize0(direction - up * sin_elevation)
	right         := linalg.cross(flat, up)
	flat           = flat * math.cos(look.x) + right * math.sin(look.x)
	elevation     := clamp(math.asin(sin_elevation) + look.y, -1.5, 1.5)
	return flat * math.cos(elevation) + up * math.sin(elevation)
}

// Keeps the camera above the terrain and the sea surface, waves included.
camera_stay_above :: proc(camera: ^Camera, ground: ^Ground, sea: Sea_State) {
	MARGIN :: 1.5 // m
	height := ground_height(ground, camera.position)
	if height == 0 { height = sea_wave_height(sea) * 0.7 }
	if below := height + MARGIN - earth.height(camera.position); below > 0 {
		camera.position += earth.axes(camera.position).up * below
	}
}
