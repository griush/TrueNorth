package flight

import "core:math"
import "core:math/linalg"

// How to fly straight and level at some speed.
Level_Flight :: struct {
	angle:    f64, // radians, how much the nose points up
	trim:     f64,
	throttle: f64, // more than 1 if the engine is too weak
}

/*
Lift must equal the weight, thrust must equal the drag, and nothing may turn the plane. We have three things to change,
and each affects all three. So we try a small change of each, and from what that does, calculate how much of each we need
as if everything was a straight line. It isn't, so repeat it a few times: this is "Newton's method".

`ok` is false if the plane can't, because it's too slow and stalls, or the elevator is too weak.
*/
level_flight :: proc(model: ^Model, airspeed: f64, air: Air) -> (level: Level_Flight, ok: bool) {
	// Forward force, upward force and torque, all about 1 if they are as large as the weight.
	try :: proc(model: ^Model, state: ^State, x: [3]f64, airspeed: f64, air: Air) -> [3]f64 {
		state.velocity    = air.velocity + {0, airspeed, 0}
		state.orientation = linalg.quaternion_angle_axis_f64(x[0], {1, 0, 0})
		environment := Environment{gravity = {0, 0, -GRAVITY}, air = air}
		controls    := Controls{trim = x[1], throttle = x[2]}
		settle(state, model, controls, environment)
		f := forces(state^, model, controls, environment)
		total := f.lift + f.drag + f.thrust + f.weight
		return {total.y, total.z, f.torque.x} / (model.mass * GRAVITY)
	}

	state: State // keeps the circulation, so that every try starts close to its answer
	x := [3]f64{2 * math.RAD_PER_DEG, 0, 0.5}
	for _ in 0..<20 {
		wrong := try(model, &state, x, airspeed, air)
		if linalg.length(wrong) < 1e-5 {
			ok = true
			break
		}
		slopes: matrix[3, 3]f64
		for i in 0..<3 {
			STEP :: 1e-3
			moved := x
			moved[i] += STEP if x[i] < 0.5 else -STEP // trim has no effect beyond its limit
			slopes[i] = (try(model, &state, moved, airspeed, air) - wrong) / (moved[i] - x[i])
		}
		if abs(linalg.determinant(slopes)) < 1e-12 { break }
		change := -(linalg.inverse(slopes) * wrong)
		// Not too far at once, or it ends up beyond the stall, where everything is the other way around.
		x += linalg.clamp(change, [3]f64{-0.05, -0.5, -5}, [3]f64{0.05, 0.5, 5})
		x[1] = clamp(x[1], -1, 1)
	}
	return {angle = x[0], trim = x[1], throttle = x[2]}, ok
}

GRAVITY :: 9.80665 // m/s², the standard one. For calculations about a plane, and not for flying it.
