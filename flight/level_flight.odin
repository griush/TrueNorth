package flight

import "core:math"
import "core:math/linalg"

// Trim solution for steady, level flight at a given speed.
Level_Flight :: struct {
	angle:           f64, // radians, pitch
	bank:            f64, // radians, bank angle, positive is right wing down
	trim:            f64,
	roll, yaw:       f64, // control inputs
	throttle:        f64, // exceeds 1 if power is insufficient
	tow:             f64, // without propeller only: required tow force relative to weight
	propeller_speed: f64, // rad/s
}

/*
Solves for zero net force and moment, 6 equations with 6 unknowns, by Newton's method with a numerical Jacobian.

`ok` is false if there is no solution, due to stall or insufficient elevator authority.
*/
level_flight :: proc(model: ^Model, airspeed: f64, air: Air, flaps := 0.0) -> (level: Level_Flight, ok: bool) {
	Vector :: [6]f64

	read :: proc(model: ^Model, x: Vector) -> (level: Level_Flight) {
		level = {angle = x[0], trim = x[1], roll = x[3], yaw = x[4], bank = x[5]}
		if model.engine.propeller.blades == 0 {
			level.tow = x[2]
		} else {
			// The throttle is derived from the propeller speed.
			level.propeller_speed = x[2] * model.engine.max_speed
		}
		return
	}

	// Forces and moments, normalized by the weight.
	try :: proc(model: ^Model, state: ^State, level: ^Level_Flight, airspeed: f64, air: Air, flaps: f64) -> Vector {
		state.velocity        = air.velocity + {0, airspeed, 0}
		state.orientation     = linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0}) * linalg.quaternion_angle_axis_f64(level.bank, {0, 1, 0})
		state.propeller_speed = level.propeller_speed
		environment := Environment{gravity = {0, 0, -GRAVITY}, air = air}
		if model.engine.propeller.blades > 0 {
			velocity, _ := velocity_through_air(state^, model.engine.position, environment)
			load := propeller_make(model.engine.propeller, velocity, level.propeller_speed, air.density).load
			level.throttle = throttle_for(model.engine, load, air.density)
		}
		controls := Controls{trim = level.trim, throttle = level.throttle, roll = level.roll, yaw = level.yaw, flaps = flaps}
		settle_circulation(state, model, controls, environment)
		f := forces(state^, model, controls, environment)
		tow   := [3]f64{0, level.tow, 0}
		total := (f.lift + f.drag + f.thrust + f.weight) / (model.mass * GRAVITY) + to_world(state^, tow)
		turn  := f.torque / (model.mass * GRAVITY) + linalg.cross(model.engine.position, tow)
		return {total.y, total.z, turn.x, turn.y, turn.z, total.x}
	}

	state: State // preserves the circulation between iterations, for faster convergence
	x := Vector{2 * math.RAD_PER_DEG, 0, 0.8, 0, 0, 0}
	for _ in 0..<20 {
		level = read(model, x)
		wrong := try(model, &state, &level, airspeed, air, flaps)
		largest: f64
		for w in wrong { largest = max(largest, abs(w)) }
		if largest < 1e-5 { return level, true }

		slopes: [6]Vector // Jacobian columns
		for &slope, i in slopes {
			STEP :: 1e-3
			moved := x
			moved[i] += STEP if x[i] < 0.5 else -STEP // step inwards, as controls saturate at their limits
			there := read(model, moved)
			slope = (try(model, &state, &there, airspeed, air, flaps) - wrong) / (moved[i] - x[i])
		}
		change := solve(slopes, -wrong) or_break
		// Limits the step size, to avoid divergence beyond the stall.
		LIMITS :: Vector{0.05, 0.5, 1, 0.5, 0.5, 0.05}
		x += linalg.clamp(change, -LIMITS, LIMITS)
		x  = linalg.clamp(x, Vector{-1, -1, 0.02, -1, -1, -1}, Vector{1, 1, 100, 1, 1, 1})
	}
	return
}

// Solves the linear system for `wanted`.
@(private="file")
solve :: proc(columns: [6][6]f64, wanted: [6]f64) -> (x: [6]f64, ok: bool) {
	c, w := columns, wanted
	for k in 0..<6 {
		// Partial pivoting.
		best := k
		for row in k + 1..<6 { if abs(c[k][row]) > abs(c[k][best]) { best = row } }
		if abs(c[k][best]) < 1e-9 { return x, false }
		for i in 0..<6 { c[i][k], c[i][best] = c[i][best], c[i][k] }
		w[k], w[best] = w[best], w[k]
		for row in k + 1..<6 {
			factor := c[k][row] / c[k][k]
			for i in k..<6 { c[i][row] -= factor * c[i][k] }
			w[row] -= factor * w[k]
		}
	}
	for k := 5; k >= 0; k -= 1 {
		x[k] = w[k]
		for i in k + 1..<6 { x[k] -= c[i][k] * x[i] }
		x[k] /= c[k][k]
	}
	return x, true
}

GRAVITY :: 9.80665 // m/s², standard gravity, for nominal calculations rather than for the simulation.
