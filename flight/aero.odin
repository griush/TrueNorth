package flight

/*
The forces of the air on a piece of wing.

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
stall_amount :: proc(section: Section, angle_of_attack: f64) -> f64 {
	return math.smoothstep(section.stall_angle, section.stall_angle + STALL_TRANSITION, abs(angle_of_attack))
}

/*
Lift coefficient, for any angle of attack from -pi to pi.

Normally lift grows in a straight line with the angle. A stalled wing acts like a flat plate instead,
which sin(2 * angle) approximates: much less lift, and none at all at 90 degrees.
*/
lift_coefficient :: proc(section: Section, angle_of_attack: f64) -> f64 {
	attached := (angle_of_attack - section.zero_lift_angle) * section.lift_slope
	stalled := math.sin(2 * angle_of_attack)
	return math.lerp(attached, stalled, stall_amount(section, angle_of_attack))
}

/*
Drag coefficient. `lift` is the lift coefficient at that angle.

The shape of the plane always costs `zero_lift_drag`. Making lift adds "induced drag", because air escapes
around the wing tips: long thin wings, like a glider's, lose less. A stalled wing is a plate standing in
the wind instead, approximated by 2 * sin²(angle).
*/
drag_coefficient :: proc(section: Section, angle_of_attack, lift: f64) -> f64 {
	induced := (lift * lift) / (math.PI * section.span_efficiency * section.aspect_ratio)
	stalled := 2 * math.sin(angle_of_attack) * math.sin(angle_of_attack)
	return math.lerp(induced + section.lift_drag * lift * lift, stalled, stall_amount(section, angle_of_attack)) + section.zero_lift_drag
}

/*
What the air sees of a strip: its profile, and what is left of it on a wing that ends somewhere.
*/
Section :: struct {
	lift_slope:      f64, // lift coefficient gained per radian of angle of attack
	zero_lift_angle: f64, // angle of attack without any lift
	stall_angle:     f64, // angle of attack where the air lets go of the wing
	zero_lift_drag:  f64, // drag coefficient without any lift
	lift_drag:       f64, // what lift adds to it in the profile itself, so without the induced drag
	pitching_moment: f64,
	aspect_ratio:    f64, // wingspan² / wing area: long thin wings have a high one
	span_efficiency: f64,
}

/*
Around the tips, air escapes from below the wing to above it, and pushes the air behind the wing down. So a wing always
flies in air that sinks a bit, and needs a higher angle for the same lift: the shorter, the worse. Here every strip
gets the same share of it. Method.Vortices calculates it instead, with an infinite `aspect_ratio` here.
*/
section_make :: proc(profile: Profile, aspect_ratio, span_efficiency: f64) -> (section: Section) {
	section.lift_slope      = profile.lift_slope / (1 + profile.lift_slope / (math.PI * span_efficiency * aspect_ratio))
	section.zero_lift_angle = profile.zero_lift_angle
	section.stall_angle     = profile.zero_lift_angle + profile.max_lift / section.lift_slope
	section.zero_lift_drag  = profile.drag
	section.pitching_moment = profile.pitching_moment
	section.aspect_ratio    = aspect_ratio
	section.span_efficiency = span_efficiency
	return
}

Strip_Force :: struct {
	lift, drag:      [3]f64, // N, in body axes
	torque:          [3]f64, // Nm, in body axes, around the strip's own position
	angle_of_attack: f64,
	stall:           f64,    // 0 to 1
	circulation:     f64,    // m²/s, how much air goes around it. See vortices.odin.
}

/*
The force on one strip. `velocity` is how it moves through the air around it, in body axes. `surface` is the angle
of its control surface, positive if the back goes down.

Only air that flows from front to back, or through the wing, makes lift. What flows along it does nothing.
*/
strip_force :: proc(strip: Strip, velocity: [3]f64, surface, density: f64) -> (f: Strip_Force) {
	forward := linalg.dot(velocity, strip.forward)
	normal  := linalg.dot(velocity, strip.normal)
	speed   := math.sqrt(forward * forward + normal * normal)
	if speed < 0.001 { return }

	angle   := math.atan2(-normal, forward)
	section := strip.section
	// Bending the back down is like turning the strip up. That also makes it stall a bit earlier.
	// The more it bends, the less the air follows: this flattens out towards FOLLOWS. A slot keeps the air from stalling.
	FOLLOWS :: 40.0 * math.RAD_PER_DEG
	bent   := math.copy_sign(FOLLOWS * (1 - math.exp(-abs(surface) / FOLLOWS)), surface)
	turned := bent * strip.surface_lift
	section.zero_lift_angle -= turned
	section.stall_angle     -= (0.0 if strip.surface.slotted else 0.4) * math.copy_sign(turned, turned * angle)
	section.zero_lift_drag  += strip.surface_drag * math.sin(surface) * math.sin(surface)

	lift := lift_coefficient(section, angle)
	drag := drag_coefficient(section, angle, lift)
	base := 0.5 * density * speed * speed * strip.area

	// Drag points against the movement, and lift is at a right angle to it.
	f.lift = (strip.normal * forward - strip.forward * normal) / speed * lift * base
	f.drag = -(strip.forward * forward + strip.normal * normal) / speed * drag * base
	f.circulation = 0.5 * speed * strip.chord * lift
	f.angle_of_attack = angle
	f.stall = stall_amount(section, angle)

	// The force of a stalled strip acts in its middle instead of at a quarter, which turns the front down.
	attached := section.pitching_moment + strip.surface_moment * bent
	stalled  := -0.25 * (lift * math.cos(angle) + drag * math.sin(angle))
	f.torque = linalg.cross(strip.forward, strip.normal) * math.lerp(attached, stalled, f.stall) * base * strip.chord
	return
}
