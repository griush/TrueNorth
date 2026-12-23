package flight

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file") P  :: CESSNA_172
@(private="file") DT :: 1.0 / 120
@(private="file") DEG :: math.RAD_PER_DEG

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s is %.4f, but should be %.4f (+- %.4f)", what, value, expected, tolerance, loc = loc)
}

@(private="file")
readings_for :: proc(velocity: [3]f64) -> Readings {
	return readings({velocity = velocity, orientation = 1}, {})
}

// In a flat world, where up is z.
@(private="file")
fly :: proc(state: ^State, controls: Controls, seconds: f64, wind: [3]f64 = 0) {
	for _ in 0..<int(seconds / DT) {
		environment := Environment{gravity = {0, 0, -9.80665}, air = standard_air(state.position.z)}
		environment.air.velocity = wind
		step(state, P, controls, environment, DT)
	}
}

// ---- The simulation around aero.odin

@(test)
atmosphere_matches_standard_tables :: proc(t: ^testing.T) {
	near(t, standard_air(0).density,      1.225,  0.001, "density at sea level")
	near(t, standard_air(5000).density,   0.736,  0.001, "density at 5 km")
	near(t, standard_air(15_000).density, 0.1937, 0.002, "density at 15 km")
}

@(test)
angles_have_the_right_sign :: proc(t: ^testing.T) {
	near(t, readings_for({0, 50, -50}).angle_of_attack, 45 * DEG, 1e-9, "angle of attack when sinking")
	near(t, readings_for({50, 0, 0}).sideslip,          90 * DEG, 1e-9, "sideslip when moving right")
	// Facing east, body forward is world east.
	east := state_make(0, linalg.quaternion_angle_axis_f64(-90 * DEG, {0, 0, 1}), 50)
	near(t, east.velocity.x, 50, 1e-9, "eastward speed")
	near(t, readings(east, {}).velocity.y, 50, 1e-9, "forward speed")
}

@(test)
controls_turn_the_right_way :: proc(t: ^testing.T) {
	turned :: proc(controls: Controls, axis: [3]f64) -> [3]f64 {
		state := state_make({0, 0, 1000}, 1, 60)
		fly(&state, controls, 0.3)
		return linalg.quaternion256_mul_vector3(state.orientation, axis)
	}
	testing.expect(t, turned({pitch = 1}, {0, 1, 0}).z > 0, "pulling should raise the nose")
	testing.expect(t, turned({roll = 1},  {1, 0, 0}).z < 0, "rolling right should lower the right wing")
	testing.expect(t, turned({yaw = 1},   {0, 1, 0}).x > 0, "right rudder should move the nose right")
}

// ---- lift_coefficient

@(test)
lift_is_a_straight_line_before_the_stall :: proc(t: ^testing.T) {
	near(t, lift_coefficient(P, P.zero_lift_angle), 0,    0.001, "lift coefficient at zero_lift_angle")
	near(t, lift_coefficient(P, 0),                 0.30, 0.001, "lift coefficient at 0 degrees")
	near(t, lift_coefficient(P, 10 * DEG),          1.17, 0.01,  "lift coefficient at 10 degrees")
}

@(test)
lift_collapses_in_a_stall :: proc(t: ^testing.T) {
	best := lift_coefficient(P, P.stall_angle)
	testing.expectf(t, lift_coefficient(P, P.stall_angle + 6*DEG) < 0.75 * best, "6 degrees after the stall there should be much less lift")
	testing.expectf(t, lift_coefficient(P, -P.stall_angle - 6*DEG) > -0.9 * best && lift_coefficient(P, -P.stall_angle) < 0, "it should also stall upside down")
	near(t, lift_coefficient(P, 90 * DEG), 0, 0.01, "lift coefficient at 90 degrees")
}

@(test)
lift_has_no_jumps :: proc(t: ^testing.T) {
	previous := lift_coefficient(P, -math.PI)
	for i in 1..=3600 {
		angle := -math.PI + f64(i) * 0.1 * DEG
		current := lift_coefficient(P, angle)
		if !testing.expectf(t, abs(current - previous) < 0.1, "lift jumps from %.3f to %.3f at %.1f degrees", previous, current, angle / DEG) { return }
		previous = current
	}
}

// ---- drag_coefficient

@(test)
lift_costs_drag :: proc(t: ^testing.T) {
	near(t, drag_coefficient(P, P.zero_lift_angle, 0), 0.031,  0.0005, "drag coefficient without lift")
	near(t, drag_coefficient(P, 8.02 * DEG, 1.0),      0.0844, 0.0005, "drag coefficient with a lift coefficient of 1")
}

@(test)
stalling_costs_a_lot_of_drag :: proc(t: ^testing.T) {
	testing.expect(t, drag_coefficient(P, 45 * DEG, lift_coefficient(P, 45 * DEG)) > 0.8, "a stalled wing should have a lot of drag")
	testing.expect(t, drag_coefficient(P, 90 * DEG, lift_coefficient(P, 90 * DEG)) > 1.5, "a plate in the wind should have even more")
}

// ---- aerodynamic_force

@(test)
force_in_level_flight :: proc(t: ^testing.T) {
	lift_force, drag_force := aerodynamic_force(P, readings_for({0, 60, 0}), 1.225)
	force := lift_force + drag_force
	near(t, force.x,     0, 0.001, "sideways force")
	near(t, force.y, -1276,    15, "forward force (drag)")
	near(t, force.z, 10716,    30, "upward force (lift)")
}

@(test)
lift_and_drag_have_the_right_directions :: proc(t: ^testing.T) {
	// Sinking while pointing level: the air comes from below, so lift also pulls forward.
	r := readings_for({0, 60, -8})
	lift_force, drag_force := aerodynamic_force(P, r, 1.225)
	force := lift_force + drag_force
	lift := lift_coefficient(P, r.angle_of_attack)
	pressure := 0.5 * 1.225 * r.airspeed * r.airspeed * P.wing_area
	against := -linalg.dot(force, r.velocity) / r.airspeed
	near(t, against, drag_coefficient(P, r.angle_of_attack, lift) * pressure, 1, "force against the velocity")
	testing.expect(t, against > 0, "drag should slow the plane down")
	testing.expect(t, force.y > 0, "lift should pull forward here, more than drag pulls back")
}

@(test)
standing_still_is_fine :: proc(t: ^testing.T) {
	lift_force, drag_force := aerodynamic_force(P, readings_for(0), 1.225)
	force := lift_force + drag_force
	testing.expectf(t, force == 0, "force without any movement is %v, but should be 0", force)
}

// ---- All together: does it fly like a Cessna?

@(test)
glides_as_far_as_a_real_one :: proc(t: ^testing.T) {
	// The handbook says 9 m forward for every 1 m down, with the engine off.
	state := state_make({0, 0, 2000}, 1, 60)
	fly(&state, {}, 60)
	start := state.position
	fly(&state, {}, 60)
	near(t, (state.position.y - start.y) / (start.z - state.position.z), 9, 1.5, "glide ratio")
}

@(test)
cruises_without_help :: proc(t: ^testing.T) {
	state := state_make({0, 0, 1000}, 1, 60)
	fly(&state, {throttle = 0.75}, 120)
	near(t, linalg.length(state.velocity), 62, 6, "speed after 2 minutes")
	testing.expectf(t, abs(state.velocity.z) < 4, "it should fly roughly level, but goes %.1f m/s vertically", state.velocity.z)
}

@(test)
banking_turns_the_plane :: proc(t: ^testing.T) {
	state := state_make({0, 0, 1000}, 1, 60)
	fly(&state, {roll = 1, throttle = 0.75}, 0.6)
	fly(&state, {throttle = 0.75}, 5)
	testing.expectf(t, state.velocity.x > 10, "after banking right it should fly to the right, but goes %.1f m/s that way", state.velocity.x)
}

@(test)
wind_carries_the_plane_along :: proc(t: ^testing.T) {
	WIND :: [3]f64{15, 0, 0}
	still := state_make({0, 0, 1000}, 1, 60)
	windy := still
	windy.velocity += WIND
	fly(&still, {throttle = 0.75}, 20)
	fly(&windy, {throttle = 0.75}, 20, WIND)
	near(t, windy.position.x - still.position.x, 15 * 20, 0.2, "drift")
	near(t, windy.position.z - still.position.z, 0,       0.2, "height difference")
	testing.expect(t, windy.position.y > 500, "it should have flown somewhere")
}
