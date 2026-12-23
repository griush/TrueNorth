package flight

import "core:math/linalg"

/*
The flight model from before blade elements, to compare them with.

The whole plane is one wing with a table of numbers, and it turns as fast as the table says: the stick sets the
rotation speed, and the nose is pulled towards the oncoming air like a weathervane. Only the masses and the engine
come from the design.
*/
Simple :: struct {
	wing_area:         f64, // m²
	section:           Section, // of the whole plane, so its drag includes the body

	// Rotation. All rates are at `reference_airspeed`, and proportional to airspeed:
	// control surfaces do nothing without air flowing over them.
	reference_airspeed: f64, // m/s
	max_pitch_rate:     f64, // rad/s, with the stick fully back
	max_roll_rate:      f64, // rad/s
	max_yaw_rate:       f64, // rad/s
	pitch_stability:    f64, // rad/s per radian of angle of attack: the weathervane effect
	yaw_stability:      f64, // rad/s per radian of sideslip
	rotation_response:  f64, // s, how long it takes to reach a new rotation speed
}

@(private)
simple_forces :: proc(state: State, model: ^Model, controls: Controls, environment: Environment) -> (f: Forces) {
	s := model.simple
	r := readings(state, environment.air)
	f.weight = environment.gravity * model.mass
	pull := [3]f64{0, thrust(model.engine, controls.throttle, r.velocity.y, environment.air.density), 0}
	f.thrust = linalg.quaternion256_mul_vector3(state.orientation, pull)

	lift := lift_coefficient(s.section, r.angle_of_attack)
	drag := drag_coefficient(s.section, r.angle_of_attack, lift)
	base := 0.5 * environment.air.density * r.airspeed * r.airspeed * s.wing_area
	// Lift is at a right angle to both the movement and the wing, which lies along x.
	lift_direction := linalg.normalize0(linalg.cross([3]f64{1, 0, 0}, r.velocity))
	f.lift  = linalg.quaternion256_mul_vector3(state.orientation, lift_direction * lift * base)
	f.drag  = linalg.quaternion256_mul_vector3(state.orientation, -linalg.normalize0(r.velocity) * drag * base)
	f.stall = stall_amount(s.section, r.angle_of_attack)

	// The rotation speed it wants to have. The stick and the weathervane effect balance each other out, so holding the
	// stick back makes it settle at a higher angle of attack.
	pitch := clamp(controls.pitch + controls.trim, -1, 1) * s.max_pitch_rate - r.angle_of_attack * s.pitch_stability
	roll  := controls.roll * s.max_roll_rate
	yaw   := controls.yaw * s.max_yaw_rate + r.sideslip * s.yaw_stability
	authority := min(r.airspeed / s.reference_airspeed, 1.5)
	desired   := [3]f64{pitch, roll, -yaw} * authority // turning right is negative around the up axis

	// The torque that brings it there, so that `step` doesn't need to know about any of this.
	spin := state.angular_velocity
	f.torque = model.inertia * ((desired - spin) / s.rotation_response) + linalg.cross(spin, model.inertia * spin)
	return
}
