package flight

/*
Aerodynamic forces on a blade element.

The force on an airfoil is

	force = coefficient * dynamic_pressure * wing_area
	dynamic_pressure = 1/2 * density * airspeed²

The dimensionless lift and drag coefficients describe the airfoil, and are functions of the angle of attack.
*/

import "core:math"
import "core:math/linalg"

// Range beyond `stall_angle` over which separation progresses to a full stall.
STALL_TRANSITION :: 5.0 * math.RAD_PER_DEG

/*
Degree of flow separation, from 0 (attached) to 1 (fully stalled). Symmetric for negative angles.
*/
stall_amount :: proc(section: Section, angle_of_attack: f64) -> f64 {
	return math.smoothstep(section.stall_angle, section.stall_angle + STALL_TRANSITION, abs(angle_of_attack))
}

/*
Lift coefficient, for angles of attack from -pi to pi.

Linear while the flow is attached. In post-stall it approaches the flat plate approximation sin(2 * angle).
*/
lift_coefficient :: proc(section: Section, angle_of_attack: f64) -> f64 {
	attached := (angle_of_attack - section.zero_lift_angle) * section.lift_slope
	stalled := math.sin(2 * angle_of_attack)
	return math.lerp(attached, stalled, stall_amount(section, angle_of_attack))
}

/*
Drag coefficient. `lift` is the lift coefficient at the same angle.

Attached flow has profile drag: `zero_lift_drag` plus a term quadratic in lift. In post-stall it approaches the flat plate approximation 2 * sin²(angle).

Induced drag is not included, as it results from the downwash, see vortices.odin.
*/
drag_coefficient :: proc(section: Section, angle_of_attack, lift: f64) -> f64 {
	stalled := 2 * math.sin(angle_of_attack) * math.sin(angle_of_attack)
	return math.lerp(section.lift_drag * lift * lift, stalled, stall_amount(section, angle_of_attack)) + section.zero_lift_drag
}

// Airfoil parameters of a strip.
Section :: struct {
	lift_slope:      f64, // 1/rad
	zero_lift_angle: f64, // angle of attack at zero lift
	stall_angle:     f64, // critical angle of attack
	zero_lift_drag:  f64, // CD0
	lift_drag:       f64, // coefficient of CL² in the profile drag
	pitching_moment: f64,
}

section_make :: proc(profile: Profile) -> Section {
	return {
		lift_slope      = profile.lift_slope,
		zero_lift_angle = profile.zero_lift_angle,
		stall_angle     = profile.zero_lift_angle + profile.max_lift / profile.lift_slope,
		zero_lift_drag  = profile.drag,
		lift_drag       = profile.lift_drag,
		pitching_moment = profile.pitching_moment,
	}
}

Strip_Force :: struct {
	lift, drag:      [3]f64, // N, in body axes
	torque:          [3]f64, // Nm, in body axes, about the aerodynamic center of the strip
	angle_of_attack: f64,
	stall:           f64,    // 0 to 1
	circulation:     f64,    // m²/s, bound circulation, see vortices.odin
}

/*
Force on one strip. `velocity` is its velocity relative to the local air, in body axes. `surface` is the control surface deflection, positive for
trailing edge down.

Only the velocity components in the plane of the airfoil contribute. Spanwise flow is ignored.
*/
strip_force :: proc(strip: Strip, velocity: [3]f64, surface, density: f64) -> (f: Strip_Force) {
	forward := linalg.dot(velocity, strip.forward)
	normal  := linalg.dot(velocity, strip.normal)
	speed   := math.sqrt(forward * forward + normal * normal)
	if speed < 0.001 { return }

	angle   := math.atan2(-normal, forward)
	section := strip.section
	// Deflection is equivalent to a change of the angle of attack, with a slight reduction of the stall angle. Effectiveness decreases with
	// deflection due to separation, and saturates at FOLLOWS. Slotted surfaces delay separation.
	FOLLOWS :: 40.0 * math.RAD_PER_DEG
	bent   := math.copy_sign(FOLLOWS * (1 - math.exp(-abs(surface) / FOLLOWS)), surface)
	turned := bent * strip.surface_lift
	section.zero_lift_angle -= turned
	section.stall_angle     -= (0.0 if strip.surface.slotted else 0.4) * math.copy_sign(turned, turned * angle)
	section.zero_lift_drag  += strip.surface_drag * math.sin(surface) * math.sin(surface)

	lift := lift_coefficient(section, angle)
	drag := drag_coefficient(section, angle, lift)
	base := 0.5 * density * speed * speed * strip.area

	// Drag is opposite to the velocity, and lift is perpendicular to it.
	f.lift = (strip.normal * forward - strip.forward * normal) / speed * lift * base
	f.drag = -(strip.forward * forward + strip.normal * normal) / speed * drag * base
	f.circulation = 0.5 * speed * strip.chord * lift
	f.angle_of_attack = angle
	f.stall = stall_amount(section, angle)

	// In post-stall the center of pressure moves from quarter chord to mid-chord, which causes a nose-down moment.
	attached := section.pitching_moment + strip.surface_moment * bent
	stalled  := -0.25 * (lift * math.cos(angle) + drag * math.sin(angle))
	f.torque = linalg.cross(strip.forward, strip.normal) * math.lerp(attached, stalled, f.stall) * base * strip.chord
	return
}
