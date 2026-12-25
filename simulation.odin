package fsim

import "astronomy"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:time"
import "earth"
import "flight"
import "weather"

/*
Runs the physics in steps of exactly STEP seconds, however fast we draw. Otherwise planes would fly
differently on every computer, as errors depend on the size of the steps.

When it's time to draw, we're usually somewhere between two steps. Drawing the last one would stutter, so
`simulation_blend` mixes the last two. What you see is therefore up to one step (8 ms) old.

World positions are Earth-fixed, as described in package earth.
*/
Simulation :: struct {
	design:            flight.Design,
	original:          flight.Design, // before the player changed it
	model:             flight.Model, // made from the design: call `simulation_redesign` after changing that
	made_from:         flight.Design, // what `model` was made from
	controls:          flight.Controls,
	previous, current: flight.State,
	unspent:           f64,   // time that has passed but is too short for a step, in seconds
	time:              astronomy.Time, // decides where the Sun, Moon and stars are
	time_speed:        f64,   // how many seconds of that pass in a real one. Everything that flies or blows stays at normal speed.
	planet:            weather.Planet, // before `weather`, as after that this name is the field
	snow:              weather.Snow, // on the ground, from the weather of the last days
	weather:           weather.Weather,
	weather_by_hand:   bool, // the player chose it. Otherwise it's that of the planet, where the plane is.
	snow_warmer:       f64,  // °C, how much warmer than the planet it was when they chose a temperature. Moves the snow, all year.
	valleys:           f64,  // m above the sea, of the lower half of the land around the plane. Clouds start above that.
	valleys_start:     int,  // `starts` when we last looked
	valleys_time:      f64,  // s, how long we have been looking since then
	air_map:           Air_Map,
	stopped:           bool,  // the plane hangs still in the air, while time goes on
	start:             Place,
	starts:            int,   // how many times we jumped to `start`, for those who need to notice
	parked:            bool,  // with the brakes on, until there is some power
	placing:           f64,   // s, how long the plane still sticks to the ground after starting there
}

STEP :: 1.0 / 120 // s

START_AIRSPEED   :: 60  // m/s
MIN_START_HEIGHT :: 100 // m, above the ground
PARKED_THROTTLE  :: 0.1
PLACING_TIME     :: 1.0 // s after loading, for the detailed terrain to load, which may be higher or lower than what was there before

simulation_create :: proc(design: flight.Design, place: Place) -> (sim: Simulation) {
	sim.design     = design
	sim.original   = design
	sim.time       = noon_today(place)
	sim.time_speed = 1
	sim.weather    = weather.NORMAL
	simulation_redesign(&sim)
	simulation_teleport(&sim, place)
	return
}

// The plane keeps flying, with its new shape.
simulation_redesign :: proc(sim: ^Simulation) {
	if sim.made_from == sim.design { return }
	sim.made_from = sim.design
	sim.model     = flight.model_make(sim.design)
}

// Starts flying at another place, straight and level if the plane can. Its design and the time stay the same.
simulation_teleport :: proc(sim: ^Simulation, place: Place) {
	sim.start    = place
	sim.starts  += 1
	sim.unspent  = 0
	sim.air_map  = {position = place_position(place)}
	simulation_weather(sim)
	if place.on_ground {
		sim.current  = flight.state_make(place_position(place), place_orientation(place), 0)
		sim.controls = {}
		sim.placing  = PLACING_TIME
		sim.parked   = true
		flight.settle(&sim.current, &sim.model, sim.controls, environment_at(sim, sim.current, nil))
		sim.previous = sim.current
		return
	}
	sim.placing  = 0
	sim.parked   = false
	sim.current  = flight.state_make(place_position(place), place_orientation(place), START_AIRSPEED)
	level, ok   := flight.level_flight(&sim.model, START_AIRSPEED, {density = environment_at(sim, sim.current, nil).air.density})
	if !ok { level = {throttle = 0.75} }
	sim.current.orientation *= linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0}) * linalg.quaternion_angle_axis_f64(level.bank, {0, 1, 0})
	sim.controls = {throttle = min(level.throttle, 1), trim = level.trim}
	environment := environment_at(sim, sim.current, nil)
	sim.current.velocity += environment.air.velocity // it flies in air that moves
	flight.settle(&sim.current, &sim.model, sim.controls, environment)
	sim.previous = sim.current
}

// Back to where we last started.
simulation_restart :: proc(sim: ^Simulation) {
	simulation_teleport(sim, sim.start)
}

// Brings the weather up to date with the time and the place. It changes slowly, so once per frame is more than enough.
simulation_weather :: proc(sim: ^Simulation) {
	sim.planet = weather.planet_make(f64(sim.time))
	if sim.snow.turn != weather.snow_turn(f64(sim.time)) { weather.snow_make(&sim.snow, f64(sim.time)) }
	if sim.weather_by_hand { return }
	sim.snow_warmer = 0
	at := earth.location(sim.air_map.position)
	conditions := weather.conditions_at(&sim.planet, weather.direction(at.latitude, at.longitude))
	// The weather only knows how high they are above low, flat land. Low clouds fill the valleys, wherever those are. The higher they are,
	// the less it matters, as that air comes from further away.
	conditions.base += sim.valleys * (1 - 0.5 * math.smoothstep(500.0, 3000.0, conditions.base))
	weather.conditions_apply(&sim.weather, conditions, at.latitude < 0)
}

// Follows how high the valleys around the plane are. Slowly, as all clouds in sight move with it.
@(private="file")
simulation_look_at_valleys :: proc(sim: ^Simulation, ground: ^Ground, dt: f64) {
	RINGS      :: 3
	DIRECTIONS :: 8
	DISTANCE   :: 8000.0 // m, between rings
	SLOWNESS   :: 60.0   // s
	position := sim.air_map.position
	axes     := earth.axes(position)
	heights: [RINGS * DIRECTIONS]f64
	for &height, i in heights {
		sin, cos := math.sincos(f64(i % DIRECTIONS) * math.TAU / DIRECTIONS)
		height    = max(terrain_height(ground, position + (axes.east * sin + axes.north * cos) * DISTANCE * f64(1 + i / DIRECTIONS)), 0)
	}
	slice.sort(heights[:])
	LOWEST  :: RINGS * DIRECTIONS / 2
	valleys := math.sum(heights[:LOWEST]) / LOWEST
	if sim.valleys_start != sim.starts { sim.valleys_start, sim.valleys_time = sim.starts, 0 }
	// Fast in the first seconds at a new place, as its terrain is still loading.
	sim.valleys_time += dt
	sim.valleys = math.lerp(valleys, sim.valleys, math.exp(-dt / clamp(sim.valleys_time / 4, 0.001, SLOWNESS)))
}

// How warm the planet's own weather is at the plane now, in °C at sea level.
simulation_planet_temperature :: proc(sim: ^Simulation) -> f64 {
	at := earth.location(sim.air_map.position)
	return weather.conditions_at(&sim.planet, weather.direction(at.latitude, at.longitude)).temperature
}

simulation_advance :: proc(sim: ^Simulation, ground: ^Ground, dt: f64) {
	// After a long pause, slow down time rather than trying to catch up, which could take even longer.
	passed   := min(dt, 0.25)
	sim.time += astronomy.Time(passed * sim.time_speed)
	simulation_look_at_valleys(sim, ground, passed)
	simulation_weather(sim)
	if sim.stopped {
		weather.advance(&sim.weather, sim.current.position.z < 0, passed)
		return
	}

	if sim.controls.throttle > PARKED_THROTTLE { sim.parked = false }
	if sim.parked { sim.controls.brake = 1 }

	sim.unspent += passed
	for sim.unspent >= STEP {
		sim.unspent -= STEP
		sim.previous = sim.current
		weather.advance(&sim.weather, sim.current.position.z < 0, STEP)
		air_map_move(&sim.air_map, sim.current.position)
		if sim.placing > 0 {
			sim.placing -= STEP if ground.loading == 0 else STEP * 0.1 // or wait longer, but not forever
			simulation_put_on_ground(sim, ground)
			continue
		}
		environment := environment_at(sim, sim.current, ground)
		flight.step(&sim.current, &sim.model, sim.controls, environment, STEP)

		// Anything but the wheels: that's a crash, which starts over.
		crashed := flight.touches_ground(sim.current, &sim.model, environment.ground)
		// Physics should never explode. But if it does, start over before it reaches everything else. Also true for NaN.
		FASTEST :: 100_000 // m/s, far more than to leave the Earth
		if !(linalg.length(sim.current.velocity) < FASTEST) || !(linalg.length(sim.current.angular_velocity) < FASTEST) {
			log.error("The physics exploded at", sim.start.name, "with the controls", sim.controls)
			crashed = true
		}
		if crashed {
			// The place we started from may itself be inside a mountain.
			start_ground := ground_height(ground, place_position(sim.start))
			if !sim.start.on_ground { sim.start.height = max(sim.start.height, start_ground + MIN_START_HEIGHT) }
			simulation_restart(sim)
			return
		}
	}
}

@(private="file")
simulation_put_on_ground :: proc(sim: ^Simulation, ground: ^Ground) {
	position := place_position(sim.start)
	up       := earth.axes(position).up
	position += up * (ground_height(ground, position) - earth.height(position))
	slope    := ground_normal(ground, position)
	level    := place_orientation(sim.start)
	sim.current.orientation = linalg.normalize(linalg.quaternion_between_two_vector3_f64(up, slope) * level)
	sim.current.position    = position + slope * flight.standing_height(&sim.model)
	sim.current.velocity    = 0
	sim.previous = sim.current
}

// What the world does to a plane.
// Without `ground`, it's as if there was none nearby.
environment_at :: proc(sim: ^Simulation, state: flight.State, ground: ^Ground) -> (environment: flight.Environment) {
	height := earth.height(state.position)
	environment.gravity  = earth.gravity(state.position)
	environment.coriolis = earth.coriolis(state.velocity)
	environment.air      = air_to_world(weather.air_at(sim.weather, surroundings_at(sim, ground, state.position)), earth.axes(state.position))
	if ground != nil {
		above := height - ground_height(ground, state.position)
		up    := earth.axes(state.position).up
		slope := ground_normal(ground, state.position) if above < 50 else up
		environment.ground = {up = slope, height = above * linalg.dot(up, slope)}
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
		propeller_speed  = b.propeller_speed,
		surfaces         = b.surfaces,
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
