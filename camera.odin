package fsim

import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:platform"

/*
World space is in meters and Earth-fixed, as described in package earth. So "up" is not simply z: it depends
on where you are, and the camera's heading and pitch are relative to it.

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

aspect_ratio :: proc(size: [2]int) -> f64 { return f64(size.x) / f64(size.y) }

// Directions the camera points to, all of length 1 and at right angles to each other.
Camera_Axes :: struct {
	right, up, forward: [3]f64,
}

camera_axes :: proc(camera: Camera) -> (axes: Camera_Axes) {
	sin_h, cos_h := math.sincos(camera.heading)
	sin_p, cos_p := math.sincos(camera.pitch)
	here := earth.axes(camera.position)
	ahead := here.north * cos_h + here.east * sin_h // level
	axes.right   = here.east * cos_h - here.north * sin_h
	axes.forward = ahead * cos_p + here.up * sin_p
	axes.up      = here.up * cos_p - ahead * sin_p
	return
}

// How much of the world is visible to the right and up, at 1 meter from the camera.
camera_extent :: proc(camera: Camera, aspect: f64) -> [2]f64 {
	y := math.tan(camera.fov_y / 2)
	return {y * aspect, y}
}

// Which directions are on the screen, as an angle from north to east and how far that goes to both sides.
visible_directions :: proc(camera: Camera, axes: earth.Axes, aspect: f64) -> (middle, width: f32) {
	look   := camera_axes(camera)
	extent := camera_extent(camera, aspect)
	// If we see the point above or below us, or nearly, it's all directions.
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
	return f32(camera.heading), f32(min(furthest + 0.05, math.PI)) // a bit more, as waves also move sideways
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
CAMERA_WALK_HEIGHT :: 20.0 // m, below this the speed is as above, and at twice the height it doubles
CAMERA_SENSITIVITY :: 0.0025 // radians per unit of mouse movement, with a field of view of 60 degrees

/*
Free camera for looking around the scene. Call once per frame; `dt` is the time since the last one.

Hold the right mouse button to turn. W A S D and Q E move along the camera's own axes, so W goes
where it looks, and Left Shift goes faster.

Only movement is multiplied by `dt`: speed is a rate, but `mouse_delta` is already the distance
moved during this frame.
*/
camera_fly :: proc(camera: ^Camera, window: ^platform.Window, above_ground, dt: f64) {
	rmb := platform.mouse_down(window, .Right)
	platform.mouse_set_captured(window, rmb)

	if rmb {
		// Slower when zoomed in, so that the image always moves equally far across the screen.
		turn := CAMERA_SENSITIVITY * math.tan(camera.fov_y / 2) / math.tan(f64(math.PI) / 6)
		camera.heading += window.mouse_delta.x * turn
		camera.pitch   -= window.mouse_delta.y * turn
		camera.pitch = math.clamp(camera.pitch, -math.PI / 2.0, math.PI / 2.0)
	}

	axes := camera_axes(camera^)
	move: [3]f64

	speed := CAMERA_SPEED
	if platform.key_down(window, .Left_Shift) {
		speed += CAMERA_SPRINT_BOOST
	}
	// Faster when higher, so that crossing what you see takes about as long at any height.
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

CHASE_DISTANCE :: 15.0 // m, behind the plane
CHASE_HEIGHT   :: 3.0  // m, above it
CHASE_LAG      :: 0.4  // s, roughly how far it stays behind when the plane turns

/*
Follows a plane from behind. `direction` is where the camera flies towards, and must be kept between frames.

It turns towards the nose with a delay, so that you see the plane rotate instead of the world. The horizon
always stays level. The plane's position is followed exactly: any delay there would look like shaking.

`look` turns the view around the plane, for looking to the sides or behind: radians, right and up. It's added to the direction of the
plane, so when the plane turns, you still see the same side of it.

This only moves the camera. After it, `camera_stay_above` may move it too, and then `camera_aim` turns it.
*/
camera_chase :: proc(camera: ^Camera, direction: ^[3]f64, plane: flight.State, look: [2]f64, dt: f64) {
	nose := flight.nose(plane)

	// Covers the same fraction of what is left in the same time, for any frame rate. A plain
	// `(nose - direction) * dt / CHASE_LAG` would not.
	direction^ += (nose - direction^) * (1 - math.exp(-dt / CHASE_LAG))
	direction^  = linalg.normalize(direction^)

	up := earth.axes(plane.position).up
	view_direction := look_around(direction^, up, look)
	camera.position = plane.position - view_direction * CHASE_DISTANCE + up * CHASE_HEIGHT
}

// Looks at a point a bit above the plane, which leaves it just below the center of the screen.
camera_aim :: proc(camera: ^Camera, plane: flight.State) {
	target := plane.position + earth.axes(plane.position).up * CHASE_HEIGHT / 2
	view   := linalg.normalize(target - camera.position)
	here   := earth.axes(camera.position)
	camera.heading = earth.heading(here, view)
	camera.pitch   = math.asin(clamp(linalg.dot(view, here.up), -1, 1))
}

/*
Turns the view around the plane for as long as a stick or key is held: `turn` is from -1 to 1, right and up. Letting go leaves it there,
because the stick is a speed and not an angle.
*/
camera_turn :: proc(look: ^[2]f64, turn: [2]f64, dt: f64) {
	SPEED  :: 2.0 // radians/s
	LOOK_Y :: 1.4 // radians: almost straight up or down
	look.x = math.remainder(look.x + turn.x * SPEED * dt, math.TAU) // round and round, without growing forever
	look.y = clamp(look.y + turn.y * SPEED * dt, -LOOK_Y, LOOK_Y)
}

// Only the elevation is limited, so that it never goes over the top.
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

// Moves the camera up if it's in the ground, or in a wave.
camera_stay_above :: proc(camera: ^Camera, ground: ^Ground, sea: Sea_State) {
	MARGIN :: 1.5 // m
	height := ground_height(ground, camera.position)
	if height == 0 { height = sea_wave_height(sea) * 0.7 }
	if below := height + MARGIN - earth.height(camera.position); below > 0 {
		camera.position += earth.axes(camera.position).up * below
	}
}
