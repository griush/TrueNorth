/*
A simple flight model, for any conventional airplane.

Motion is real physics: lift, drag, thrust and weight push the plane around. Rotation is simplified:
the stick sets how fast the plane turns around its axes, and the nose is pulled towards the oncoming air
like a weathervane, instead of calculating the torque of every surface.

Units are SI, angles are radians. The plane's own ("body") axes are x = right, y = forward, z = up.
Aviation literature uses x = forward, y = right, z = down: convert when copying data from it.

This package knows nothing about windows, graphics, or which plane and planet it is simulating.
*/
package flight

import "core:math"
import "core:math/linalg"

// Everything that makes one type of plane different from another. Never changes during flight.
Params :: struct {
	name:                 string,
	mass:                 f64, // kg

	// Wing. See aero.odin for what these mean.
	wing_area:            f64, // m²
	aspect_ratio:         f64, // wingspan² / wing area: long thin wings have a high one
	span_efficiency:      f64, // 0 to 1, 1 is the ideal wing (also "Oswald efficiency")
	lift_slope:           f64, // lift coefficient gained per radian of angle of attack
	zero_lift_angle:      f64, // angle of attack without any lift, slightly negative for most wings
	stall_angle:          f64, // angle of attack where the air lets go of the wing
	zero_lift_drag:       f64, // drag coefficient without any lift: the shape of the plane, friction

	// Propeller and engine.
	max_power:            f64, // W, at sea level
	max_static_thrust:    f64, // N, standing still
	propeller_efficiency: f64, // 0 to 1, how much of the power ends up pushing the plane

	// Rotation. All rates are at `reference_airspeed`, and proportional to airspeed:
	// control surfaces do nothing without air flowing over them.
	reference_airspeed:   f64,    // m/s
	max_pitch_rate:       f64,    // rad/s, with the stick fully back
	max_roll_rate:        f64,    // rad/s
	max_yaw_rate:         f64,    // rad/s
	pitch_stability:      f64,    // rad/s per radian away from `trim_angle`: the weathervane effect
	yaw_stability:        f64,    // rad/s per radian of sideslip
	trim_angle:           f64,    // angle of attack the plane settles at with the stick centered
	rotation_response:    f64,    // s, how long it takes to reach a new rotation speed
}

// Changes during flight. Copying it is enough to save, restore or blend it.
State :: struct {
	position:         [3]f64, // m, world. Any axes will do, as long as they are the same everywhere.
	velocity:         [3]f64, // m/s, world. Relative to the ground, not to the air.
	orientation:      quaternion256, // takes body axes to world axes
	angular_velocity: [3]f64, // rad/s, around the body axes
}

// What the pilot does. A keyboard, joystick, autopilot or network player: the plane can't tell.
Controls :: struct {
	pitch:    f64, // -1 to 1, positive is nose up (stick back)
	roll:     f64, // -1 to 1, positive is right
	yaw:      f64, // -1 to 1, positive is right
	throttle: f64, //  0 to 1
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

// Everything that pushes the plane, in newtons and world axes.
Forces :: struct {
	lift, drag, thrust, weight: [3]f64,
}

forces :: proc(state: State, params: Params, controls: Controls, environment: Environment) -> (f: Forces) {
	r := readings(state, environment.air)
	lift, drag := aerodynamic_force(params, r, environment.air.density)
	pull := [3]f64{0, thrust(params, controls.throttle, r.velocity.y, environment.air.density), 0}

	f.lift   = linalg.quaternion256_mul_vector3(state.orientation, lift)
	f.drag   = linalg.quaternion256_mul_vector3(state.orientation, drag)
	f.thrust = linalg.quaternion256_mul_vector3(state.orientation, pull)
	f.weight = environment.gravity * params.mass
	return
}

// Advances the simulation by `dt`. Always use the same small `dt`, or planes fly differently on every computer.
step :: proc(state: ^State, params: Params, controls: Controls, environment: Environment, dt: f64) {
	r := readings(state^, environment.air)
	f := forces(state^, params, controls, environment)
	acceleration := (f.lift + f.drag + f.thrust + f.weight) / params.mass + environment.coriolis

	// "Semi-implicit Euler": first the velocity, and then the position with the *new* velocity. The other
	// way around slowly adds energy out of nowhere, for the same amount of work.
	state.velocity += acceleration * dt
	state.position += state.velocity * dt

	// Approach the desired rotation speed smoothly, as a plane has inertia.
	desired := desired_rotation(params, controls, r)
	state.angular_velocity += (desired - state.angular_velocity) * (1 - math.exp(-dt / params.rotation_response))

	rotation := linalg.quaternion_angle_axis_f64(linalg.length(state.angular_velocity) * dt, state.angular_velocity)
	state.orientation = linalg.normalize(state.orientation * rotation)
}

/*
A propeller turns power into thrust: power = force * speed, so the faster it goes, the less it pulls.
At low speed that would become infinite, so there it's limited by how much air the propeller can grab.
Engines need air too, so they weaken with height.
*/
thrust :: proc(params: Params, throttle, forward_speed, density: f64) -> f64 {
	from_power := params.propeller_efficiency * params.max_power / max(forward_speed, 1)
	return throttle * min(from_power, params.max_static_thrust) * density / 1.225
}

/*
Rotation speed around the body axes that the plane wants to have.

The stick and the weathervane effect balance each other out. So holding the stick back doesn't keep
turning the plane, but makes it settle at a higher angle of attack, as with a real elevator.
*/
@(private)
desired_rotation :: proc(params: Params, controls: Controls, r: Readings) -> [3]f64 {
	pitch := controls.pitch * params.max_pitch_rate - (r.angle_of_attack - params.trim_angle) * params.pitch_stability
	roll  := controls.roll  * params.max_roll_rate
	yaw   := controls.yaw   * params.max_yaw_rate + r.sideslip * params.yaw_stability

	authority := min(r.airspeed / params.reference_airspeed, 1.5)
	return [3]f64{pitch, roll, -yaw} * authority // turning right is negative around the up axis
}
