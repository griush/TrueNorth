package fsim

import "core:math"
import "core:math/linalg"
import "flight"
import "forge:platform"

/*
World space: meters, x = east, y = north, z = up. Right-handed.

Positions are f64. An f32 has about 7 digits, so at Earth-radius distances it can only move in steps
of half a meter, and everything would shake. GPUs are slow with f64, but they never need it: we subtract
the camera's position on the CPU in f64, and what is left is small wherever precision is visible.
On the GPU, the camera is always at (0, 0, 0).
*/
Camera :: struct {
	position:     [3]f64,
	heading:      f64, // radians, like a compass: 0 = north, pi/2 = east
	pitch:        f64, // radians, positive looks up
	fov_y:        f64, // radians, vertical field of view
	near:         f64, // meters, anything closer is not drawn. There is no far limit.
}

// Directions the camera points to, all of length 1 and at right angles to each other.
Camera_Axes :: struct {
	right, up, forward: [3]f64,
}

camera_axes :: proc(camera: Camera) -> (axes: Camera_Axes) {
	sin_h, cos_h := math.sincos(camera.heading)
	sin_p, cos_p := math.sincos(camera.pitch)
	axes.right   = {cos_h, -sin_h, 0}
	axes.forward = {sin_h * cos_p, cos_h * cos_p, sin_p}
	axes.up      = {-sin_h * sin_p, -cos_h * sin_p, cos_p} // right x forward
	return
}

// How much of the world is visible to the right and up, at 1 meter from the camera.
camera_extent :: proc(camera: Camera, aspect: f64) -> [2]f64 {
	y := math.tan(camera.fov_y / 2)
	return {y * aspect, y}
}

/*
Takes a position relative to the camera to the screen. The GPU divides x, y and z by w, which we set to
the distance along `forward`: that is what makes far things small.

Depth becomes near / distance: 1 at the near plane, and 0 infinitely far away. This is "reversed-Z",
as it used to be the other way around. Dividing by distance crowds everything far away into a tiny range,
but floats happen to be most precise around 0, so the two cancel out. Cockpit and horizon fit in one buffer.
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
CAMERA_SENSITIVITY :: 0.0025 // radians per unit of mouse movement

/*
Free camera for looking around the scene. Call once per frame; `dt` is the time since the last one.

Hold the right mouse button to turn. W A S D and Q E move along the camera's own axes, so W goes
where it looks, and Left Shift goes faster.

Only movement is multiplied by `dt`: speed is a rate, but `mouse_delta` is already the distance
moved during this frame.
*/
camera_fly :: proc(camera: ^Camera, window: ^platform.Window, dt: f64) {
	rmb := platform.mouse_down(window, .Right)
	platform.mouse_set_captured(window, rmb)

	if rmb {
		camera.heading += window.mouse_delta.x * CAMERA_SENSITIVITY
		camera.pitch -= window.mouse_delta.y * CAMERA_SENSITIVITY
		camera.pitch = math.clamp(camera.pitch, -math.PI / 2.0, math.PI / 2.0)
	}

	axes := camera_axes(camera^)
	move: [3]f64

	speed := CAMERA_SPEED
	if platform.key_down(window, .Left_Shift) {
		speed += CAMERA_SPRINT_BOOST
	}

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

CHASE_DISTANCE :: 15.0 // m, behind the plane
CHASE_HEIGHT   :: 3.0  // m, above it
CHASE_LAG      :: 0.4  // s, roughly how far it stays behind when the plane turns

/*
Follows a plane from behind. `direction` is where the camera flies towards, and must be kept between frames.

It turns towards the nose with a delay, so that you see the plane rotate instead of the world. The horizon
always stays level. The plane's position is followed exactly: any delay there would look like shaking.
*/
camera_chase :: proc(camera: ^Camera, direction: ^[3]f64, plane: flight.State, dt: f64) {
	nose := linalg.quaternion256_mul_vector3(plane.orientation, [3]f64{0, 1, 0})

	// Covers the same fraction of what is left in the same time, for any frame rate. A plain
	// `(nose - direction) * dt / CHASE_LAG` would not.
	direction^ += (nose - direction^) * (1 - math.exp(-dt / CHASE_LAG))
	direction^  = linalg.normalize(direction^)

	camera.position = plane.position - direction^ * CHASE_DISTANCE + {0, 0, CHASE_HEIGHT}

	// Look at a point a bit above the plane, which leaves it just below the center of the screen.
	view := linalg.normalize(plane.position + {0, 0, CHASE_HEIGHT / 2} - camera.position)
	camera.heading = math.atan2(view.x, view.y)
	camera.pitch   = math.asin(clamp(view.z, -1, 1))
}
