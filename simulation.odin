package fsim

import "core:math/linalg"
import "flight"

/*
Runs the physics in steps of exactly STEP seconds, however fast we draw. Otherwise planes would fly
differently on every computer, as errors depend on the size of the steps.

When it's time to draw, we're usually somewhere between two steps. Drawing the last one would stutter, so
`simulation_blend` mixes the last two. What you see is therefore up to one step (8 ms) old.
*/
Simulation :: struct {
	params:            flight.Params,
	controls:          flight.Controls,
	previous, current: flight.State,
	unspent:           f64, // time that has passed but is too short for a step, in seconds
}

STEP :: 1.0 / 120 // s

START_ALTITUDE :: 1000
START_AIRSPEED :: 60
START_THROTTLE :: 0.75
GROUND_CONTACT :: 1.3 // m, height of the plane's center when its wheels touch the ground

simulation_start :: proc(params: flight.Params) -> (sim: Simulation) {
	sim.params            = params
	sim.current           = flight.state_make(SCENE_CENTER + {0, -3000, START_ALTITUDE}, 0, START_AIRSPEED)
	sim.previous          = sim.current
	sim.controls.throttle = START_THROTTLE
	return
}

simulation_advance :: proc(sim: ^Simulation, dt: f64) {
	// After a long pause, slow down time rather than trying to catch up, which could take even longer.
	sim.unspent += min(dt, 0.25)
	for sim.unspent >= STEP {
		sim.unspent -= STEP
		sim.previous = sim.current
		flight.step(&sim.current, sim.params, sim.controls, flight.air_at(sim.current.position), STEP)

		// No landing gear yet: touching the ground starts over.
		if flight.altitude(sim.current.position) < GROUND_CONTACT {
			sim^ = simulation_start(sim.params)
			return
		}
	}
}

// The state to draw.
simulation_blend :: proc(sim: Simulation) -> flight.State {
	t := sim.unspent / STEP
	a, b := sim.previous, sim.current
	return {
		position         = linalg.lerp(a.position, b.position, t),
		velocity         = linalg.lerp(a.velocity, b.velocity, t),
		orientation      = linalg.quaternion_nlerp(a.orientation, b.orientation, t),
		angular_velocity = linalg.lerp(a.angular_velocity, b.angular_velocity, t),
	}
}
