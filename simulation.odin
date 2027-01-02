package truenorth

import "aircraft"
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
Fixed time step physics, decoupled from the frame rate. The integration error depends on the step size, so a variable step would make flight behavior
hardware-dependent.

Rendered states are interpolated between the last two steps by `simulation_blend`, to avoid stutter. This adds a latency of up to one step (8 ms).

World positions are Earth-fixed, see package earth.
*/
Simulation :: struct {
	has_aircraft:      bool, // without one there is no flight, and `previous` and `current` are the position and heading of the free camera
	design:            flight.Design,
	original:          flight.Design, // unmodified by the user
	model:             flight.Model, // derived from the design. Call `simulation_redesign` after changing that.
	made_from:         flight.Design, // the design that `model` was derived from
	controls:          flight.Controls,
	previous, current: flight.State,
	unspent:           f64,   // s, accumulator for the fixed time step
	time:              astronomy.Time, // determines the ephemerides
	time_speed:        f64,   // scale for the time of day. Flight dynamics and weather always run in real time.
	planet:            weather.Planet, // global weather. Declared before `weather`, as that name shadows the package afterwards.
	snow:              weather.Snow, // snow cover, from the weather of the previous days
	weather:           weather.Weather,
	weather_by_hand:   bool, // manual weather. Otherwise it is sampled from the global weather at the aircraft.
	snow_warmer:       f64,  // °C, difference between the manual temperature and the global one when it was set. Offsets the snow line year-round.
	valleys:           f64,  // m MSL, mean of the lower half of the surrounding terrain. Reference height for the cloud base.
	valleys_start:     int,  // value of `starts` at the last update
	valleys_time:      f64,  // s, elapsed since then
	air_map:           Air_Map,
	stopped:           bool,  // aircraft state is frozen, while time continues
	start:             Place,
	starts:            int,   // number of teleports to `start`, for change detection
	has_starter:       bool,  // of the aircraft. Otherwise its engine always runs.
	starts_running:    bool,  // on the ground, with the engine on. In the air, it always is.
	placing:           f64,   // s, remaining time during which the aircraft is snapped to the ground
}

STEP :: 1.0 / 120 // s

START_AIRSPEED   :: 60  // m/s
MIN_START_HEIGHT :: 100 // m AGL
PLACING_TIME     :: 1.0 // s after loading, as finer terrain levels can change the ground height

// Without an aircraft, see `simulation_set_aircraft`.
simulation_create :: proc(place: Place) -> (sim: Simulation) {
	sim.time       = noon_today(place)
	sim.time_speed = 1
	sim.weather    = weather.NORMAL
	simulation_teleport(&sim, place)
	return
}

// Replaces the aircraft, and restarts from the last start position. The names in `design` must remain valid until the next call.
simulation_set_aircraft :: proc(sim: ^Simulation, design: flight.Design, has_starter: bool) {
	sim.has_starter  = has_starter
	sim.has_aircraft = true
	sim.design       = design
	sim.original     = design
	sim.made_from    = {} // its names may be freed
	simulation_redesign(sim)
	simulation_restart(sim)
}

simulation_remove_aircraft :: proc(sim: ^Simulation) {
	sim.has_aircraft = false
	sim.design, sim.original, sim.made_from = {}, {}, {}
	sim.stopped = false
	simulation_restart(sim)
}

// Without an aircraft, weather and terrain are centered on the free camera. Call when it moves.
simulation_follow_camera :: proc(sim: ^Simulation, camera: Camera) {
	if sim.has_aircraft { return }
	level := earth.orientation(earth.axes(camera.position))
	sim.current  = flight.state_make(camera.position, level * linalg.quaternion_angle_axis_f64(-camera.heading, {0, 0, 1}), 0)
	sim.previous = sim.current
	air_map_move(&sim.air_map, camera.position)
}

// Applies design changes in flight, preserving the state.
simulation_redesign :: proc(sim: ^Simulation) {
	if sim.made_from == sim.design { return }
	sim.made_from = sim.design
	sim.model     = flight.model_make(sim.design)
}

// Resets the aircraft to a new position in level flight, trimmed if possible. Design and time are preserved. Without an aircraft, this moves the camera.
simulation_teleport :: proc(sim: ^Simulation, place: Place) {
	sim.start    = place
	sim.starts  += 1
	sim.unspent  = 0
	sim.air_map  = {position = place_position(place)}
	simulation_weather(sim)
	if !sim.has_aircraft {
		sim.current  = flight.state_make(place_position(place), place_orientation(place), 0)
		sim.previous = sim.current
		return
	}
	if place.on_ground {
		sim.current  = flight.state_make(place_position(place), place_orientation(place), 0)
		sim.controls = {parking_brake = true, engine_off = sim.has_starter && !sim.starts_running}
		sim.current.engine_stopped = sim.controls.engine_off
		sim.placing  = PLACING_TIME
		flight.settle(&sim.current, &sim.model, sim.controls, environment_at(sim, sim.current, nil))
		sim.previous = sim.current
		return
	}
	sim.placing  = 0
	sim.current  = flight.state_make(place_position(place), place_orientation(place), START_AIRSPEED)
	level, ok   := flight.level_flight(&sim.model, START_AIRSPEED, {density = environment_at(sim, sim.current, nil).air.density})
	if !ok { level = {throttle = 0.75} }
	sim.current.orientation *= linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0}) * linalg.quaternion_angle_axis_f64(level.bank, {0, 1, 0})
	sim.controls = {throttle = min(level.throttle, 1), trim = level.trim}
	environment := environment_at(sim, sim.current, nil)
	sim.current.velocity += environment.air.velocity // airspeed is relative to the moving air mass
	flight.settle(&sim.current, &sim.model, sim.controls, environment)
	sim.previous = sim.current
}

// Resets to the last start position.
simulation_restart :: proc(sim: ^Simulation) {
	simulation_teleport(sim, sim.start)
}

// Updates the weather for the current time and position. Once per frame is sufficient.
simulation_weather :: proc(sim: ^Simulation) {
	sim.planet = weather.planet_make(f64(sim.time))
	if sim.snow.turn != weather.snow_turn(f64(sim.time)) { weather.snow_make(&sim.snow, f64(sim.time)) }
	if sim.weather_by_hand { return }
	sim.snow_warmer = 0
	at := earth.location(sim.air_map.position)
	conditions := weather.conditions_at(&sim.planet, weather.direction(at.latitude, at.longitude))
	// Cloud base is specified above the surrounding lowlands, as low clouds form in valleys. The influence of terrain decreases with altitude, due
	// to advection.
	conditions.base += sim.valleys * (1 - 0.5 * math.smoothstep(500.0, 3000.0, conditions.base))
	weather.conditions_apply(&sim.weather, conditions, at.latitude < 0)
}

// Tracks the lowland height around the aircraft. Low-pass filtered, as it shifts all visible clouds.
@(private="file")
simulation_look_at_valleys :: proc(sim: ^Simulation, ground: ^Ground, dt: f64) {
	RINGS      :: 3
	DIRECTIONS :: 8
	DISTANCE   :: 8000.0 // m, ring spacing
	SLOWNESS   :: 60.0   // s, time constant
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
	// Faster in the first seconds after a teleport, while terrain is loading.
	sim.valleys_time += dt
	sim.valleys = math.lerp(valleys, sim.valleys, math.exp(-dt / clamp(sim.valleys_time / 4, 0.001, SLOWNESS)))
}

// Global weather temperature at the aircraft, in °C at sea level.
simulation_planet_temperature :: proc(sim: ^Simulation) -> f64 {
	at := earth.location(sim.air_map.position)
	return weather.conditions_at(&sim.planet, weather.direction(at.latitude, at.longitude)).temperature
}

simulation_advance :: proc(sim: ^Simulation, ground: ^Ground, dt: f64) {
	// Clamped after a long stall, to avoid a spiral of death.
	passed   := min(dt, 0.25)
	sim.time += astronomy.Time(passed * sim.time_speed)
	simulation_look_at_valleys(sim, ground, passed)
	simulation_weather(sim)
	if sim.stopped || !sim.has_aircraft {
		weather.advance(&sim.weather, sim.current.position.z < 0, passed)
		return
	}

	sim.unspent += passed
	for sim.unspent >= STEP {
		sim.unspent -= STEP
		sim.previous = sim.current
		weather.advance(&sim.weather, sim.current.position.z < 0, STEP)
		air_map_move(&sim.air_map, sim.current.position)
		if sim.placing > 0 {
			sim.placing -= STEP if ground.loading == 0 else STEP * 0.1 // slower while loading, but bounded
			simulation_put_on_ground(sim, ground)
			continue
		}
		environment := environment_at(sim, sim.current, ground)
		flight.step(&sim.current, &sim.model, sim.controls, environment, STEP)

		// Contact of any part other than the wheels is a crash, and resets the flight.
		crashed := flight.touches_ground(sim.current, &sim.model, environment.ground)
		// Reset on numerical divergence, including NaN, before it propagates.
		FASTEST :: 100_000 // m/s, far above escape velocity
		if !(linalg.length(sim.current.velocity) < FASTEST) || !(linalg.length(sim.current.angular_velocity) < FASTEST) {
			log.error("Numerical divergence in the flight model at", sim.start.name, "control inputs", sim.controls)
			crashed = true
		}
		if crashed {
			// The start position itself may be inside terrain.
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

// What the instruments of the aircraft show.
instruments_at :: proc(sim: ^Simulation, state: flight.State) -> (shown: [aircraft.Instrument]f64) {
	SEA_LEVEL_DENSITY :: 1.225 // kg/m³, for which airspeed indicators are made
	air     := environment_at(sim, state, nil).air
	forward := max(flight.readings(state, air).velocity.y, 0) // the pitot tube points ahead
	shown[.Airspeed] = forward * math.sqrt(air.density / SEA_LEVEL_DENSITY) * KNOTS
	return
}

// External conditions acting on the aircraft. Without `ground`, terrain is ignored.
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

// Interpolated state for rendering.
simulation_blend :: proc(sim: Simulation) -> flight.State {
	t := sim.unspent / STEP
	a, b := sim.previous, sim.current
	blended := flight.State{
		position         = linalg.lerp(a.position, b.position, t),
		velocity         = linalg.lerp(a.velocity, b.velocity, t),
		orientation      = linalg.quaternion_nlerp(a.orientation, b.orientation, t),
		angular_velocity = linalg.lerp(a.angular_velocity, b.angular_velocity, t),
		circulation      = b.circulation, // variation within a step is negligible
		propeller_speed  = b.propeller_speed,
		propeller_angle  = math.lerp(a.propeller_angle, b.propeller_angle, t),
		engine_stopped   = b.engine_stopped,
		wheels           = b.wheels,
		surfaces         = b.surfaces,
	}
	for &wheel, i in blended.wheels {
		wheel.turned = math.lerp(a.wheels[i].turned, wheel.turned, t)
		wheel.angle  = math.lerp(a.wheels[i].angle, wheel.angle, t)
	}
	return blended
}

SECONDS_PER_DAY :: 86400

real_time :: proc() -> astronomy.Time {
	return astronomy.Time(f64(time.time_to_unix_nano(time.now())) / 1e9)
}

// Approximate solar noon at this location. Civil time differs by one to two hours in Catalonia.
noon_today :: proc(place: Place) -> astronomy.Time {
	midnight := i64(real_time()) / SECONDS_PER_DAY * SECONDS_PER_DAY
	return astronomy.Time(midnight) + astronomy.Time((12 - place.longitude / 15) * 3600)
}
