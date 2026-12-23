package flight

import "core:math"
import "core:math/linalg"
import "core:testing"

// A simple wing, not that of any plane.
@(private="file") P :: Section{
	lift_slope = 5.0, zero_lift_angle = -0.06, stall_angle = 15 * math.RAD_PER_DEG,
	zero_lift_drag = 0.031, aspect_ratio = 7.45, span_efficiency = 0.8,
}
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
	model := model_make(CESSNA_172)
	for _ in 0..<int(seconds / DT) {
		environment := Environment{gravity = {0, 0, -9.80665}, air = standard_air(state.position.z)}
		environment.air.velocity = wind
		step(state, &model, controls, environment, DT)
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

// ---- strip_force

@(private="file")
flat_strip :: proc() -> Strip {
	return {forward = {0, 1, 0}, along = {1, 0, 0}, normal = {0, 0, 1}, chord = 1.5, width = 10.8, area = 16.2, section = P, side = 1}
}

@(test)
force_in_level_flight :: proc(t: ^testing.T) {
	f := strip_force(flat_strip(), {0, 60, 0}, 0, 1.225)
	force := f.lift + f.drag
	near(t, force.x,     0, 0.001, "sideways force")
	near(t, force.y, -1276,    15, "forward force (drag)")
	near(t, force.z, 10716,    30, "upward force (lift)")
}

@(test)
lift_and_drag_have_the_right_directions :: proc(t: ^testing.T) {
	// Sinking while pointing level: the air comes from below, so lift also pulls forward.
	velocity := [3]f64{0, 60, -8}
	f := strip_force(flat_strip(), velocity, 0, 1.225)
	near(t, linalg.dot(f.lift, velocity), 0, 1e-6, "work done by lift")
	testing.expect(t, linalg.dot(f.drag, velocity) < 0, "drag should slow the plane down")
	testing.expect(t, (f.lift + f.drag).y > 0, "lift should pull forward here, more than drag pulls back")

	// Air along the wing changes nothing.
	sideways := strip_force(flat_strip(), velocity + {20, 0, 0}, 0, 1.225)
	near(t, sideways.lift.z, f.lift.z, 1e-6, "lift with wind along the wing")
}

@(test)
standing_still_is_fine :: proc(t: ^testing.T) {
	f := strip_force(flat_strip(), 0, 0.1, 1.225)
	testing.expectf(t, f == {}, "force without any movement is %v, but should be 0", f)
}

// ---- model_make

@(test)
weight_is_where_it_should_be :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	near(t, model.mass,        1111, 0.1,  "mass")
	near(t, model.wing_area,   16.2, 0.1,  "wing area")
	near(t, model.center.x,    0,    1e-9, "center of mass to the side")
	// Published for a plane of 1043 kg, by Roskam.
	near(t, model.inertia[0, 0], 1825, 450, "inertia of pitch")
	near(t, model.inertia[1, 1], 1285, 300, "inertia of roll")
	near(t, model.inertia[2, 2], 2667, 450, "inertia of yaw")
	identity := model.inertia * model.inverse_inertia
	near(t, identity[1, 1], 1, 1e-9, "inertia times its inverse")
	near(t, identity[1, 2], 0, 1e-9, "inertia times its inverse")
}

@(test)
both_sides_are_the_same :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := state_make(0, 1, 60)
	f := forces(state, &model, {throttle = 1, trim = 0.1}, {air = standard_air(0)})
	near(t, f.torque.y, 0, 1e-6, "rolling torque")
	near(t, f.torque.z, 0, 1e-6, "yawing torque")
	near(t, f.lift.x,   0, 1e-6, "sideways lift")
}

// ---- All together: does it fly like a Cessna? Only the shape is given, so these say how good the model is.

@(private="file")
level :: proc(t: ^testing.T, model: ^Model, airspeed: f64, loc := #caller_location) -> (State, Controls) {
	l, ok := level_flight(model, airspeed, standard_air(1000))
	testing.expect(t, ok, "it should be able to fly level", loc = loc)
	state := state_make({0, 0, 1000}, 1, airspeed)
	state.orientation = linalg.quaternion_angle_axis_f64(l.angle, {1, 0, 0})
	return state, {throttle = l.throttle, trim = l.trim}
}

@(test)
performance_matches_the_handbook :: proc(t: ^testing.T) {
	model  := model_make(CESSNA_172)
	air    := standard_air(0)
	weight := model.mass * GRAVITY

	slowest, fastest: f64 = 0, 0
	for airspeed := 20.0; airspeed < 90; airspeed += 0.25 {
		l, ok := level_flight(&model, airspeed, air)
		if !ok || l.throttle > 1 { continue }
		if slowest == 0 { slowest = airspeed }
		fastest = airspeed
	}
	near(t, slowest, 26.7, 1.5, "stall speed")       // 53 kt at 1157 kg
	near(t, fastest, 64.8, 3,   "highest speed")     // 126 kt

	climb, _ := level_flight(&model, 38, air) // 74 kt
	near(t, (1 - climb.throttle) * thrust(model.engine, 1, 38, air.density) * 38 / weight, 3.9, 0.8, "climb rate") // 730 ft/min
}

@(test)
holds_its_height_without_help :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 55)
	fly(&state, controls, 60)
	near(t, state.position.z, 1000, 20, "height after a minute")
	near(t, linalg.length(state.velocity), 55, 2, "speed after a minute")
}

@(test)
returns_to_its_angle_after_a_pull :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 55)
	before := readings(state, {}).angle_of_attack
	pull := controls
	pull.pitch = 0.3
	fly(&state, pull, 0.5)
	testing.expect(t, readings(state, {}).angle_of_attack > before + 1 * DEG, "pulling should raise the angle of attack")
	fly(&state, controls, 3)
	near(t, readings(state, {}).angle_of_attack / DEG, before / DEG, 1, "angle of attack after letting go")
}

@(test)
rolls_as_fast_as_a_small_plane :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 55)
	controls.roll = 1
	fly(&state, controls, 1)
	rate := state.angular_velocity.y / DEG
	testing.expectf(t, rate > 40 && rate < 100, "it rolls at %.0f degrees per second", rate)
}

@(test)
pulling_all_the_way_stalls_it :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 32)
	controls.pitch, controls.throttle = 1, 0
	most: f64
	for _ in 0..<50 {
		fly(&state, controls, 0.1)
		most = max(most, forces(state, &model, controls, {air = standard_air(1000)}).stall)
	}
	testing.expectf(t, most > 0.5, "only %.0f%% of the wing stalled", most * 100)
	for c in state.position { testing.expect(t, abs(c) < 1e5, "it should not explode") }
}

@(test)
banking_turns_the_plane :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 60)
	banked := controls
	banked.roll = 0.5
	fly(&state, banked, 0.7)
	fly(&state, controls, 5)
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

@(test)
survives_any_stick_movement :: proc(t: ^testing.T) {
	state := state_make({0, 0, 3000}, 1, 60)
	for i in 0..<240 {
		// Full deflections that change every quarter of a second, in all combinations.
		controls := Controls{pitch = f64(i % 3) - 1, roll = f64(i / 3 % 3) - 1, yaw = f64(i / 9 % 3) - 1, throttle = f64(i / 27 % 2)}
		fly(&state, controls, 0.25)
		speed, spin := linalg.length(state.velocity), linalg.length(state.angular_velocity)
		// Also false if they are not numbers.
		if !testing.expectf(t, speed < 150 && spin < 15, "after %d quarters of a second: %.0f m/s, turning at %.1f rad/s", i, speed, spin) { return }
	}
}

// ---- The simple model

@(test)
every_method_can_fly_level :: proc(t: ^testing.T) {
	for method in Method {
		model := model_make(CESSNA_172, method)
		air   := standard_air(1000)
		level, ok := level_flight(&model, 60, air)
		testing.expectf(t, ok && level.throttle < 1, "%v can't fly level at 60 m/s: %v", method, level)

		state := state_make({0, 0, 1000}, 1, 60)
		state.orientation = linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0})
		for _ in 0..<int(10 / DT) {
			step(&state, &model, {trim = level.trim, throttle = level.throttle}, {gravity = {0, 0, -GRAVITY}, air = air}, DT)
		}
		testing.expectf(t, abs(state.position.z - 1000) < 2, "%v ended at %.1f m instead of 1000 m", method, state.position.z)
	}
}
