package fsim

import "flight"
import "forge:platform"

/*
Keyboard to flight controls. Keys follow the stick: W pushes it forward, which lowers the nose.

A key is either up or down, so instead of jumping, the stick moves towards where the keys want it.
*/
controls_from_keyboard :: proc(controls: ^flight.Controls, window: ^platform.Window, dt: f64) {
	STICK_SPEED    :: 3.0 // per second: a third of a second from the center to the end
	THROTTLE_SPEED :: 0.4 // per second

	controls.pitch = approach(controls.pitch, key_axis(window, .W, .S), STICK_SPEED * dt)
	controls.roll  = approach(controls.roll,  key_axis(window, .A, .D), STICK_SPEED * dt)
	controls.yaw   = approach(controls.yaw,   key_axis(window, .Q, .E), STICK_SPEED * dt)

	throttle := key_axis(window, .Left_Control, .Left_Shift)
	controls.throttle = clamp(controls.throttle + throttle * THROTTLE_SPEED * dt, 0, 1)
}

// Lets go of the stick, but leaves the throttle where it is.
controls_release :: proc(controls: ^flight.Controls) {
	controls.pitch, controls.roll, controls.yaw = 0, 0, 0
}

@(private="file")
key_axis :: proc(window: ^platform.Window, negative, positive: platform.Key) -> (value: f64) {
	if platform.key_down(window, negative) { value -= 1 }
	if platform.key_down(window, positive) { value += 1 }
	return
}

@(private="file")
approach :: proc(value, target, step: f64) -> f64 {
	return value + clamp(target - value, -step, step)
}
