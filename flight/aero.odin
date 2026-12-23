package flight

/*
The forces of the air on the plane.

Wind tunnels show that the force on a wing is

	force = coefficient * dynamic_pressure * wing_area
	dynamic_pressure = 1/2 * density * airspeed²

so twice as fast is four times the force. All that is special about a wing's shape is in the coefficient,
a number without units. There is one for lift and one for drag, and they depend on the angle of attack.
*/

import "core:math"
import "core:math/linalg"

// How far beyond `stall_angle` the wing is fully stalled.
STALL_TRANSITION :: 5.0 * math.RAD_PER_DEG

/*
From 0, the air follows the wing, to 1, fully stalled: the angle is so steep that the air lets go of it.
The same limit applies upside down, with negative angles.
*/
stall_amount :: proc(params: Params, angle_of_attack: f64) -> f64 {
	return math.smoothstep(params.stall_angle, params.stall_angle + STALL_TRANSITION, abs(angle_of_attack))
}

/*
Lift coefficient, for any angle of attack from -pi to pi.

Normally lift grows in a straight line with the angle. A stalled wing acts like a flat plate instead,
which sin(2 * angle) approximates: much less lift, and none at all at 90 degrees.
*/
lift_coefficient :: proc(params: Params, angle_of_attack: f64) -> f64 {
	attached := (angle_of_attack - params.zero_lift_angle) * params.lift_slope
	stalled := math.sin(2 * angle_of_attack)
	return math.lerp(attached, stalled, stall_amount(params, angle_of_attack))
}

/*
Drag coefficient. `lift` is the lift coefficient at that angle.

The shape of the plane always costs `zero_lift_drag`. Making lift adds "induced drag", because air escapes
around the wing tips: long thin wings, like a glider's, lose less. A stalled wing is a plate standing in
the wind instead, approximated by 2 * sin²(angle).
*/
drag_coefficient :: proc(params: Params, angle_of_attack, lift: f64) -> f64 {
	induced := (lift * lift) / (math.PI * params.span_efficiency * params.aspect_ratio)
	stalled := 2 * math.sin(angle_of_attack) * math.sin(angle_of_attack)
	return math.lerp(induced, stalled, stall_amount(params, angle_of_attack)) + params.zero_lift_drag
}

/*
Lift and drag, in newtons and in body axes (x = right, y = forward, z = up).

Drag points against the movement through the air. Lift is at a right angle to both that movement and the
wing, which lies along x. So it does not point straight up from the plane: when gliding, it also pulls
forward, which is what keeps a plane without engine going.
*/
aerodynamic_force :: proc(params: Params, r: Readings, density: f64) -> (lift_force, drag_force: [3]f64) {
	lift := lift_coefficient(params, r.angle_of_attack)
	drag := drag_coefficient(params, r.angle_of_attack, lift)

	base := 0.5 * density * r.airspeed * r.airspeed * params.wing_area
	drag_dir := linalg.normalize(-r.velocity)
	lift_dir := linalg.normalize(linalg.cross([3]f64{1, 0, 0}, r.velocity))
	return lift_dir * lift * base, drag_dir * drag * base
}
