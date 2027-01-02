/*
Flight dynamics model based on blade element theory.

A Design (design.odin) defines the geometry. Its wings are divided into strips, and each strip generates forces from its local airflow. Roll damping,
asymmetric stall and stability therefore emerge from the geometry, without prescribed stability derivatives.

SI units and radians. Body axes are x = right, y = forward, z = up. Aviation literature uses x = forward, y = right, z = down, so data must be converted.

This package is independent of windowing, rendering, and any specific aircraft or planet.
*/
package flight

import "core:math"
import "core:math/linalg"

// Dynamic state. Plain data, so it can be copied to save, restore or interpolate.
State :: struct {
	position:         [3]f64, // m, world, in any inertial or rotating frame that is used consistently
	velocity:         [3]f64, // m/s, world, relative to the ground
	orientation:      quaternion256, // body to world rotation
	angular_velocity: [3]f64, // rad/s, in body axes
	circulation:      [MAX_STRIPS]f64, // m²/s, bound circulation per strip, see vortices.odin
	propeller_speed:  f64, // rad/s
	propeller_angle:  f64, // radians turned so far, clockwise as seen by the pilot
	wheels:           [MAX_WHEELS]Wheel_Motion, // in the wheel order of the model
	engine_stopped:   bool, // it has to be started
	cranked:          f64, // s, time that the starter or the wind have turned the stopped engine, with everything it needs to run
	surfaces:         Controls, // actual control surface positions, which lag behind the inputs
}

// Control inputs, independent of their source.
Controls :: struct {
	pitch:    f64, // -1 to 1, positive is nose up
	roll:     f64, // -1 to 1, positive is right wing down
	yaw:      f64, // -1 to 1, positive is nose right
	throttle: f64, //  0 to 1
	trim:     f64, // -1 to 1, added to pitch
	brake_left, brake_right: f64, // 0 to 1, each side
	parking_brake: bool, // brakes both sides fully
	flaps:    f64, //  0 to 1
	flaps_stopped: bool, // their motor has no power
	engine_off:    bool, // without fuel, or anything else that it needs to run
	starter:       bool,
}

// Derived quantities for instruments and for the simulation.
Readings :: struct {
	airspeed:        f64, // m/s, true airspeed
	angle_of_attack: f64, // between the longitudinal axis and the relative wind, in the plane of symmetry
	sideslip:        f64, // lateral angle of the relative wind, positive from the right
	velocity:        [3]f64, // relative to the air, in body axes
}

/*
Initial state in straight flight. `orientation` rotates body axes to world axes, so the image of (0, 1, 0) is the direction of the nose.
*/
state_make :: proc(position: [3]f64, orientation: quaternion256, airspeed: f64) -> State {
	return {
		position    = position,
		velocity    = linalg.quaternion256_mul_vector3(orientation, [3]f64{0, airspeed, 0}),
		orientation = orientation,
	}
}

// Rotates a vector from body to world axes.
to_world :: proc(state: State, v: [3]f64) -> [3]f64 { return linalg.quaternion256_mul_vector3(state.orientation, v) }

// Inverse of the above.
to_body :: proc(state: State, v: [3]f64) -> [3]f64 { return linalg.quaternion256_mul_vector3(conj(state.orientation), v) }

// Longitudinal axis in world coordinates.
nose :: proc(state: State) -> [3]f64 { return to_world(state, {0, 1, 0}) }

readings :: proc(state: State, air: Air) -> (r: Readings) {
	// Velocity relative to the air mass, which determines all aerodynamic forces.
	r.velocity = to_body(state, state.velocity - air.velocity)
	r.airspeed = linalg.length(r.velocity)
	if r.airspeed > 0.001 {
		r.angle_of_attack = math.atan2(-r.velocity.z, r.velocity.y)
		r.sideslip        = math.asin(clamp(r.velocity.x / r.airspeed, -1, 1))
	}
	return
}

// All forces acting on the aircraft.
Forces :: struct {
	lift, drag, thrust, weight: [3]f64, // N, in world axes. Lift and drag are totals of all strips.
	ground:                     [3]f64, // N, in world axes, total of all wheels
	torque:                     [3]f64, // Nm, in body axes, about the center of mass
	strips:                     [MAX_STRIPS]Strip_Force, // in the strip order of the model
	stall:                      f64, // stalled fraction of the main wing, 0 to 1
	wheels:                     [MAX_WHEELS]Contact,
	propeller:                  Propeller_State,
	engine:                     f64, // Nm, torque on the propeller
}

// `controls` are actual surface positions, normally `state.surfaces`. `influence` is only required by `step`.
forces :: proc(state: State, model: ^Model, controls: Controls, environment: Environment, influence: ^Influence = nil) -> (f: Forces) {
	f.wheels = wheel_contacts(state, model, controls, environment)
	ground: [3]f64
	for c in f.wheels[:model.wheel_count] {
		ground   += c.force
		f.torque += linalg.cross(c.point, c.force)
	}
	f.ground = to_world(state, ground)

	controls := controls
	controls.roll += model.roll_tab
	controls.yaw  += model.yaw_tab

	// The propeller is evaluated first, as its slipstream affects the other components.
	velocity, air := velocity_through_air(state, model.engine.position, environment)
	if model.engine.propeller.blades > 0 {
		f.propeller = propeller_make(model.engine.propeller, velocity, state.propeller_speed, air.density)
		f.torque   += f.propeller.torque
		f.engine    = engine_output(model.engine, state, controls, f.propeller.load, air.density)
		f.torque.y -= f.engine
		// Gyroscopic torque of the propeller.
		f.torque   -= linalg.cross(state.angular_velocity, [3]f64{0, model.engine.propeller.inertia * state.propeller_speed, 0})
		f.torque   += linalg.cross(model.engine.position, f.propeller.force)
	}

	lift, drag: [3]f64
	induced := induced_velocities(state, model, environment, influence)
	// With a tailwind on the ground, slipstream and relative wind at the tail can be opposed. Wakes follow the relative wind, so both are considered.
	plane_formed := vortex_formed(-wake_direction(state, environment).y)
	for strip, i in model.strips[:model.strip_count] {
		velocity, air = velocity_through_air(state, strip.position, environment)
		undisturbed := velocity
		velocity -= induced[i]
		wash := slipstream(model.engine, &f.propeller, strip.position)
		if strip.position.y < model.body.position.y - 1 { wash *= behind_body(model) }
		kept := lift_in_stream(velocity, wash)
		velocity -= wash
		velocity -= air_around_body(strip, velocity)
		s := strip_force(strip, velocity, surface_angle(strip.surface, strip.side, controls), air.density)
		s.lift        *= kept
		undisturbed -= wash
		formed := plane_formed * vortex_formed(linalg.dot(undisturbed, strip.forward) / max(linalg.length(undisturbed), 0.001))
		s.circulation *= kept * formed
		if influence != nil { for &v in influence[i][:model.strip_count] { v *= formed } }
		f.strips[i] = s
		lift += s.lift
		drag += s.drag
		f.torque += s.torque + linalg.cross(strip.position, s.lift + s.drag)
		if i < model.main_strips { f.stall += s.stall * strip.area / model.wing_area }
	}

	velocity, air = velocity_through_air(state, model.body.position, environment)
	blown := velocity - slipstream(model.engine, &f.propeller, model.body.position)
	body  := -0.5 * air.density * linalg.length(blown) * blown * model.body.drag_area
	drag     += body
	f.torque += linalg.cross(model.body.position, body)

	// Munk moment: a slender body in inviscid flow experiences no net force, but a destabilizing moment proportional to its volume.
	LONG_BODY :: 0.85 // apparent mass factor: 1 for infinite slenderness, 0 for a sphere
	across   := [3]f64{velocity.x, 0, velocity.z}
	f.torque += LONG_BODY * air.density * model.body_volume * velocity.y * linalg.cross([3]f64{0, 1, 0}, -across)

	f.lift   = to_world(state, lift)
	f.drag   = to_world(state, drag)
	f.thrust = to_world(state, f.propeller.force)
	f.weight = environment.gravity * model.mass
	return
}

// Velocity of a point on the aircraft relative to the local air, in body axes, including the rotational contribution.
@(private)
velocity_through_air :: proc(state: State, part: [3]f64, environment: Environment) -> (velocity: [3]f64, air: Air) {
	air = air_at(environment, to_world(state, part))
	velocity = to_body(state, state.velocity - air.velocity)
	velocity += linalg.cross(state.angular_velocity, part)
	return
}

// Deflection, positive for trailing edge down, or right for a vertical surface. `side` is 1 for the right wing and the center, and -1 for the left one.
surface_angle :: proc(surface: Control_Surface, side: f64, controls: Controls) -> f64 {
	inputs := surface.inputs
	// On the other side, roll and yaw need the opposite lift. This includes vertical surfaces, as their lift direction is mirrored.
	amount := inputs.flaps * controls.flaps - inputs.pitch * (controls.pitch + controls.trim) + (inputs.yaw * controls.yaw - inputs.roll * controls.roll) * side
	amount  = clamp(amount, -1, 1)
	return amount * (surface.down if amount > 0 else surface.up)
}

/*
Control system dynamics. Input rates are limited to those of a pilot with a yoke. Aerodynamic hinge moments increase with the square of the
airspeed, and limit the maximum deflection at high speed, which protects the structure.
*/
@(private)
move_surfaces :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment, dt: f64) {
	ARM_TIME :: 0.3 // s, from neutral to full deflection

	now := state.surfaces
	state.surfaces = controls // inputs not handled below are applied without lag
	step := dt / max(model.flaps_time, dt)
	state.surfaces.flaps = now.flaps + (clamp(controls.flaps - now.flaps, -step, step) if !controls.flaps_stopped else 0)

	reach := 1.0
	if speed := linalg.length(state.velocity - environment.air.velocity); model.full_control_speed > 0 && speed > model.full_control_speed {
		reach = model.full_control_speed * model.full_control_speed / (speed * speed)
	}
	step = dt / ARM_TIME
	state.surfaces.pitch = now.pitch + clamp(controls.pitch * reach - now.pitch, -step, step)
	state.surfaces.roll  = now.roll  + clamp(controls.roll  * reach - now.roll,  -step, step)
	state.surfaces.yaw   = now.yaw   + clamp(controls.yaw   * reach - now.yaw,   -step, step)
}

/*
Wing-fuselage interference in sideslip: crossflow around the fuselage induces upwash on one side and downwash on the other. For a high wing this
adds an effective dihedral, and for a low wing an effective anhedral. Modeled as potential flow around a cylinder.
*/
@(private)
air_around_body :: proc(strip: Strip, velocity: [3]f64) -> [3]f64 {
	if strip.body_radius == 0 { return 0 }
	r        := strip.from_body
	square   := strip.body_radius * strip.body_radius
	distance := max(linalg.dot(r, r), square)
	wind     := [3]f64{-velocity.x, 0, 0} // lateral component only. The wing carries lift through the fuselage.
	return square * (wind / distance - 2 * linalg.dot(wind, r) * r / (distance * distance))
}

// Advances the simulation by `dt`. Requires a small, constant `dt` for reproducible results.
step :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment, dt: f64) {
	move_surfaces(state, model, controls, environment, dt)
	influence: Influence = ---
	f := forces(state^, model, state.surfaces, environment, &influence)

	WAKE_LENGTH :: 2 // chords traveled until circulation has mostly adapted
	chord    := model.wing_area / model.wing_span
	airspeed := linalg.length(state.velocity - environment.air.velocity)
	circulation_advance(state, model, &f, &influence, dt * max(airspeed, 5) / (WAKE_LENGTH * chord))

	acceleration := (f.lift + f.drag + f.thrust + f.weight + f.ground) / model.mass + environment.coriolis

	if model.engine.propeller.blades > 0 {
		engine  := model.engine
		state.propeller_speed += (f.engine - f.propeller.load) / engine.propeller.inertia * dt
		state.propeller_speed  = max(state.propeller_speed, 0)
		state.propeller_angle += state.propeller_speed * dt
		engine_run(state, engine, controls, dt)
	}
	move_wheels(state, model, f.wheels, dt)

	// Semi-implicit Euler: the position is integrated with the updated velocity. Explicit Euler would add energy at the same cost.
	state.velocity += acceleration * dt
	state.position += state.velocity * dt

	/*
	Euler's rotation equations. The cross product accounts for the rotating body frame, in which angular momentum rather than angular velocity is
	conserved.
	*/
	spin := state.angular_velocity
	state.angular_velocity += model.inverse_inertia * (f.torque - linalg.cross(spin, model.inertia * spin)) * dt

	rotation := linalg.quaternion_angle_axis_f64(linalg.length(state.angular_velocity) * dt, linalg.normalize0(state.angular_velocity))
	state.orientation = linalg.normalize(state.orientation * rotation)
}
