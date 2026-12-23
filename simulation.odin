package fsim

import "astronomy"
import "core:math/linalg"
import "core:time"
import "earth"
import "flight"

/*
Runs the physics in steps of exactly STEP seconds, however fast we draw. Otherwise planes would fly
differently on every computer, as errors depend on the size of the steps.

When it's time to draw, we're usually somewhere between two steps. Drawing the last one would stutter, so
`simulation_blend` mixes the last two. What you see is therefore up to one step (8 ms) old.

World positions are Earth-fixed, as described in package earth.
*/
Simulation :: struct {
	design:            flight.Design,
	model:             flight.Model, // made from the design: call `simulation_redesign` after changing that
	method:            flight.Method,
	controls:          flight.Controls,
	previous, current: flight.State,
	unspent:           f64, // time that has passed but is too short for a step, in seconds
	time:              astronomy.Time, // decides where the Sun, Moon and stars are
	stopped:           bool, // the plane hangs still in the air, while time goes on
	start:             Place,
	starts:            int, // how many times we jumped to `start`, for those who need to notice
}

STEP :: 1.0 / 120 // s

START_AIRSPEED :: 60
MIN_START_HEIGHT :: 100 // m, above the ground
GROUND_CONTACT :: 1.3 // m, height of the plane's center when its wheels touch the ground

simulation_create :: proc(design: flight.Design, place: Place) -> (sim: Simulation) {
	sim.design = design
	sim.method = max(flight.Method) // the newest
	simulation_redesign(&sim)
	sim.time   = noon_today(place)
	simulation_teleport(&sim, place)
	return
}

// The plane keeps flying, with its new shape.
simulation_redesign :: proc(sim: ^Simulation) {
	sim.model = flight.model_make(sim.design, sim.method)
}

// Also trims the plane for its current speed, as every method needs another trim. Otherwise it would jump up or down.
simulation_set_method :: proc(sim: ^Simulation, method: flight.Method) {
	sim.method = method
	simulation_redesign(sim)
	environment := environment_at(sim.current, nil)
	airspeed    := flight.readings(sim.current, environment.air).airspeed
	level, ok   := flight.level_flight(&sim.model, airspeed, environment.air)
	if ok { sim.controls.trim = level.trim }
	flight.settle(&sim.current, &sim.model, sim.controls, environment)
}

// Starts flying at another place, straight and level if the plane can. Its design and the time stay the same.
simulation_teleport :: proc(sim: ^Simulation, place: Place) {
	sim.start    = place
	sim.starts  += 1
	sim.current  = flight.state_make(place_position(place), place_orientation(place), START_AIRSPEED)
	level, ok   := flight.level_flight(&sim.model, START_AIRSPEED, flight.standard_air(place.height))
	if !ok { level = {throttle = 0.75} }
	sim.current.orientation *= linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0})
	sim.controls = {throttle = min(level.throttle, 1), trim = level.trim}
	flight.settle(&sim.current, &sim.model, sim.controls, environment_at(sim.current, nil))
	sim.previous = sim.current
	sim.unspent  = 0
}

// Back to where we last started.
simulation_restart :: proc(sim: ^Simulation) {
	simulation_teleport(sim, sim.start)
}

simulation_advance :: proc(sim: ^Simulation, ground: ^Ground, dt: f64) {
	if sim.stopped {
		sim.time += astronomy.Time(dt)
		return
	}

	// After a long pause, slow down time rather than trying to catch up, which could take even longer.
	sim.unspent += min(dt, 0.25)
	for sim.unspent >= STEP {
		sim.unspent -= STEP
		sim.time    += STEP
		sim.previous = sim.current
		flight.step(&sim.current, &sim.model, sim.controls, environment_at(sim.current, ground), STEP)

		// No landing gear yet: touching the ground starts over.
		terrain_height := ground_height(ground, sim.current.position)
		if earth.height(sim.current.position) - terrain_height < GROUND_CONTACT {
			// The place we started from may itself be inside a mountain.
			start_ground := ground_height(ground, place_position(sim.start))
			sim.start.height = max(sim.start.height, start_ground + MIN_START_HEIGHT)
			simulation_restart(sim)
			return
		}
	}
}

// What the world does to a plane. The weather belongs here, once we have it.
// Without `ground`, it's as if there was none nearby.
environment_at :: proc(state: flight.State, ground: ^Ground) -> (environment: flight.Environment) {
	height := earth.height(state.position)
	environment.gravity  = earth.gravity(state.position)
	environment.coriolis = earth.coriolis(state.velocity)
	environment.air      = flight.standard_air(height)
	if ground != nil {
		environment.ground = {up = earth.axes(state.position).up, height = height - ground_height(ground, state.position)}
	}
	return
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
		circulation      = b.circulation, // changes too slowly to notice
	}
}

SECONDS_PER_DAY :: 86400

real_time :: proc() -> astronomy.Time {
	return astronomy.Time(f64(time.time_to_unix_nano(time.now())) / 1e9)
}

// When the Sun is highest at this place, more or less. Clocks differ from it, by an hour or two in Catalonia.
noon_today :: proc(place: Place) -> astronomy.Time {
	midnight := i64(real_time()) / SECONDS_PER_DAY * SECONDS_PER_DAY
	return astronomy.Time(midnight) + astronomy.Time((12 - place.longitude / 15) * 3600)
}
