/*
A flight model that calculates how a plane flies from its shape, which is called "blade element theory".

A Design (design.odin) describes the shape. Its wings are cut into strips, and every strip gets its own force from the
air that it meets: when the plane rolls, the wing that goes down meets it from below, and one can stall before the
other. A force far from the center of mass also turns the plane. Nothing says how fast it rolls or how stable it is.

Units are SI, angles are radians. The plane's own ("body") axes are x = right, y = forward, z = up.
Aviation literature uses x = forward, y = right, z = down: convert when copying data from it.

This package knows nothing about windows, graphics, or which plane and planet it is simulating.
*/
package flight

import "core:math"
import "core:math/linalg"

// Changes during flight. Copying it is enough to save, restore or blend it.
State :: struct {
	position:         [3]f64, // m, world. Any axes will do, as long as they are the same everywhere.
	velocity:         [3]f64, // m/s, world. Relative to the ground, not to the air.
	orientation:      quaternion256, // takes body axes to world axes
	angular_velocity: [3]f64, // rad/s, around the body axes
	circulation:      [MAX_STRIPS]f64, // m²/s, of every strip. See vortices.odin.
	propeller_speed:  f64, // rad/s
	surfaces:         Controls, // where the control surfaces are, which follow the pilot with some delay
}

// What the pilot does. A keyboard, joystick, autopilot or network player: the plane can't tell.
Controls :: struct {
	pitch:    f64, // -1 to 1, positive is nose up (stick back)
	roll:     f64, // -1 to 1, positive is right
	yaw:      f64, // -1 to 1, positive is right
	throttle: f64, //  0 to 1
	trim:     f64, // -1 to 1, added to pitch: where the stick stays when nobody holds it
	brake:    f64, //  0 to 1
	flaps:    f64, //  0 to 1
}

// Numbers that are useful to the pilot, and to the simulation itself.
Readings :: struct {
	airspeed:        f64, // m/s, relative to the air
	angle_of_attack: f64, // between where the nose points and where the air comes from, seen from the side
	sideslip:        f64, // the same seen from above. Positive when the air comes from the right.
	velocity:        [3]f64, // relative to the air, in body axes
}

/*
Flying straight ahead. `orientation` takes the plane's axes to world axes, so (0, 1, 0) turned by it is where
the nose points to.
*/
state_make :: proc(position: [3]f64, orientation: quaternion256, airspeed: f64) -> State {
	return {
		position    = position,
		velocity    = linalg.quaternion256_mul_vector3(orientation, [3]f64{0, airspeed, 0}),
		orientation = orientation,
	}
}

readings :: proc(state: State, air: Air) -> (r: Readings) {
	// A plane only feels its movement through the air. In a 20 m/s tailwind it goes 20 m/s faster over
	// the ground, but flies exactly the same.
	r.velocity = linalg.quaternion256_mul_vector3(conj(state.orientation), state.velocity - air.velocity)
	r.airspeed = linalg.length(r.velocity)
	if r.airspeed > 0.001 {
		r.angle_of_attack = math.atan2(-r.velocity.z, r.velocity.y)
		r.sideslip        = math.asin(clamp(r.velocity.x / r.airspeed, -1, 1))
	}
	return
}

// Everything that pushes the plane.
Forces :: struct {
	lift, drag, thrust, weight: [3]f64, // N, in world axes. Lift and drag are those of all strips together.
	ground:                     [3]f64, // N, in world axes, of all wheels together
	torque:                     [3]f64, // Nm, in body axes, around the center of mass
	strips:                     [MAX_STRIPS]Strip_Force, // the same order as in the model. Empty for Method.Simple.
	stall:                      f64, // how much of the main wing is stalled, 0 to 1
	wheels:                     [MAX_WHEELS]Contact,
	propeller:                  Propeller_State, // only for Method.Propeller
}

// `controls` is where the surfaces are, so usually `state.surfaces`. `influence` is only for `step`.
forces :: proc(state: State, model: ^Model, controls: Controls, environment: Environment, influence: ^Influence = nil) -> (f: Forces) {
	f.wheels = wheel_contacts(state, model, controls, environment)
	ground: [3]f64
	for c in f.wheels[:model.wheel_count] {
		ground   += c.force
		f.torque += linalg.cross(c.point, c.force)
	}
	f.ground = linalg.quaternion256_mul_vector3(state.orientation, ground)
	if model.method == .Simple {
		simple_forces(&f, state, model, controls, environment)
		return
	}

	controls := controls
	controls.roll += model.roll_tab
	controls.yaw  += model.yaw_tab

	// The propeller comes first, as the rest of the plane flies in its air.
	pull: [3]f64
	velocity, air := velocity_through_air(state, model.engine.position, environment)
	if model.method >= .Propeller {
		f.propeller = propeller_make(model.engine.propeller, velocity, state.propeller_speed, air.density)
		pull        = f.propeller.force
		f.torque   += f.propeller.torque
		f.torque.y -= engine_torque(model.engine, controls.throttle, air.density)
		// What spins resists turning its axis, and answers at a right angle to it.
		f.torque   -= linalg.cross(state.angular_velocity, [3]f64{0, model.engine.propeller.inertia * state.propeller_speed, 0})
	} else {
		pull = {0, thrust(model.engine, controls.throttle, velocity.y, air.density), 0}
	}
	f.torque += linalg.cross(model.engine.position, pull)

	lift, drag: [3]f64
	downwash: [3]f64
	induced: [MAX_STRIPS][3]f64
	if model.method >= .Vortices { induced = induced_velocities(state, model, environment, influence) }
	for strip, i in model.strips[:model.strip_count] {
		velocity, air = velocity_through_air(state, strip.position, environment)
		velocity -= induced[i]
		kept := 1.0
		if model.method >= .Propeller {
			wash := slipstream(model.engine, &f.propeller, strip.position)
			if strip.position.y < model.body.position.y - 1 { wash *= behind_body(model) }
			kept = lift_in_stream(velocity, wash)
			velocity -= wash
		}
		if model.method >= .Tuned { velocity -= air_around_body(strip, velocity) }
		if model.method == .Blade_Elements && i == model.main_strips {
			// A wing makes lift by pushing air down, and the tail flies in that air. This is how much, far behind an
			// ideal wing. An estimate, which Method.Vortices doesn't need.
			speed := linalg.length(velocity)
			if speed > 1 { downwash = 4 * lift / (math.PI * air.density * speed * model.wing_span * model.wing_span) }
		}
		if strip.position.y < model.strips[0].position.y { velocity += downwash }
		s := strip_force(strip, velocity, surface_angle(strip.surface, strip.side, controls), air.density)
		s.lift        *= kept
		s.circulation *= kept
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
	if model.method >= .Vortices {
		// A long body wants to fly sideways. Air pushes on one side of its nose, and on the other side of its tail: together no
		// force, but a torque, proportional to how much air it moves out of the way. Found by Munk, for airships.
		LONG_BODY :: 0.85 // 1 if it's infinitely thin, and 0 for a ball
		across   := [3]f64{velocity.x, 0, velocity.z}
		f.torque += LONG_BODY * air.density * model.body_volume * velocity.y * linalg.cross([3]f64{0, 1, 0}, -across)
	}

	f.lift   = linalg.quaternion256_mul_vector3(state.orientation, lift)
	f.drag   = linalg.quaternion256_mul_vector3(state.orientation, drag)
	f.thrust = linalg.quaternion256_mul_vector3(state.orientation, pull)
	f.weight = environment.gravity * model.mass
	return
}

// How a part of the plane moves through the air around it, in body axes. Turning adds to it: wing tips move the most.
@(private)
velocity_through_air :: proc(state: State, part: [3]f64, environment: Environment) -> (velocity: [3]f64, air: Air) {
	air = air_at(environment, state.position + linalg.quaternion256_mul_vector3(state.orientation, part))
	velocity = linalg.quaternion256_mul_vector3(conj(state.orientation), state.velocity - air.velocity)
	velocity += linalg.cross(state.angular_velocity, part)
	return
}

// Positive if its back goes down. `side` is 1 for the right wing, and -1 for the left one.
surface_angle :: proc(surface: Control_Surface, side: f64, controls: Controls) -> f64 {
	amount: f64
	switch surface.control {
	case .None:     return 0
	case .Elevator: amount = -(controls.pitch + controls.trim)
	case .Aileron:  amount = -controls.roll * side
	case .Rudder:   amount = controls.yaw // "down" is right for a vertical wing
	case .Flaps:    amount = controls.flaps
	}
	amount = clamp(amount, -1, 1)
	return amount * (surface.down if amount > 0 else surface.up)
}

/*
A thumb can move a small stick all the way at once. A pilot moves a yoke, which takes a moment, and is connected to the
surfaces with cables. The faster it flies, the harder the air pushes them back, by the square of the speed. That is
good: it's what stops people from breaking their planes.
*/
@(private)
move_surfaces :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment, dt: f64) {
	ARM_TIME :: 0.3 // s, to move them from the middle all the way

	now := state.surfaces
	state.surfaces = controls // what isn't mentioned below, follows at once
	step := dt / max(model.flaps_time, dt)
	state.surfaces.flaps = now.flaps + clamp(controls.flaps - now.flaps, -step, step)
	if model.method < .Tuned { return }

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
Air from the side has to go around the body. If the wing is on top, it goes up on that side and down on the other, so
the plane rolls away from the wind, as if its wings pointed up more. With a low wing it's the opposite, which is why
those do point up more. This is the flow around a cylinder.
*/
@(private)
air_around_body :: proc(strip: Strip, velocity: [3]f64) -> [3]f64 {
	if strip.body_radius == 0 { return 0 }
	r        := strip.from_body
	square   := strip.body_radius * strip.body_radius
	distance := max(linalg.dot(r, r), square)
	wind     := [3]f64{-velocity.x, 0, 0} // only the part from the side: the wing goes through the body, and lifts there too
	return square * (wind / distance - 2 * linalg.dot(wind, r) * r / (distance * distance))
}

// Advances the simulation by `dt`. Always use the same small `dt`, or planes fly differently on every computer.
step :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment, dt: f64) {
	move_surfaces(state, model, controls, environment, dt)
	influence: Influence = ---
	f := forces(state^, model, state.surfaces, environment, &influence)
	if model.method >= .Vortices {
		WAKE_LENGTH :: 2 // chords to fly until most of the change is there
		chord    := model.wing_area / model.wing_span
		airspeed := linalg.length(state.velocity - environment.air.velocity)
		circulation_advance(state, model, &f, &influence, dt * max(airspeed, 5) / (WAKE_LENGTH * chord))
	}
	acceleration := (f.lift + f.drag + f.thrust + f.weight + f.ground) / model.mass + environment.coriolis

	if model.method >= .Propeller {
		engine := model.engine
		density := environment.air.density
		state.propeller_speed += (engine_torque(engine, controls.throttle, density) - f.propeller.load) / engine.propeller.inertia * dt
		state.propeller_speed  = max(state.propeller_speed, 0)
	} else {
		state.propeller_speed = math.lerp(0.26, 1.0, controls.throttle) * model.engine.max_speed // only to look at
	}

	// "Semi-implicit Euler": first the velocity, and then the position with the *new* velocity. The other
	// way around slowly adds energy out of nowhere, for the same amount of work.
	state.velocity += acceleration * dt
	state.position += state.velocity * dt

	/*
	The same for turning. The cross product is there because the body axes turn together with the plane: something
	that spins freely wobbles, as it keeps its angular momentum and not its rotation speed.
	*/
	spin := state.angular_velocity
	state.angular_velocity += model.inverse_inertia * (f.torque - linalg.cross(spin, model.inertia * spin)) * dt

	rotation := linalg.quaternion_angle_axis_f64(linalg.length(state.angular_velocity) * dt, linalg.normalize0(state.angular_velocity))
	state.orientation = linalg.normalize(state.orientation * rotation)
}

/*
A propeller turns power into thrust: power = force * speed, so the faster it goes, the less it pulls.
At low speed that would become infinite, so there it's limited by how much air the propeller can grab.
Engines need air too, so they weaken with height.
*/
thrust :: proc(engine: Engine, throttle, forward_speed, density: f64) -> f64 {
	from_power := engine.propeller_efficiency * engine.max_power / max(forward_speed, 1)
	return throttle * min(from_power, engine.max_static_thrust) * density / 1.225
}
