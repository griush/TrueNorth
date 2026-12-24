package flight

import "core:math"
import "core:math/linalg"
import "core:testing"

// A simple wing, not that of any plane.
@(private="file") P :: Section{
	lift_slope = 5.0, zero_lift_angle = -0.06, stall_angle = 15 * math.RAD_PER_DEG,
	zero_lift_drag = 0.031, lift_drag = 0.0534,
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

// Without a propeller, which only turns one way and blows air over the wings, so it also needs no tabs against that.
@(private="file")
glider :: proc() -> Model {
	design := CESSNA_172
	design.engine.propeller = {}
	design.cruise_speed     = 0
	return model_make(design)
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
	model := glider()
	state := state_make(0, 1, 60)
	f := forces(state, &model, {trim = 0.1}, {air = standard_air(0)})
	near(t, f.torque.y, 0, 1e-6, "rolling torque")
	near(t, f.torque.z, 0, 1e-6, "yawing torque")
	near(t, f.lift.x,   0, 1e-6, "sideways lift")
}

// ---- All together: does it fly like a Cessna? Only the shape is given, so these say how good the model is.

@(private="file")
level_state :: proc(model: ^Model, l: Level_Flight, airspeed: f64) -> (state: State, controls: Controls) {
	state = state_make({0, 0, 1000}, 1, airspeed)
	state.orientation = linalg.quaternion_angle_axis_f64(l.angle, {1, 0, 0}) * linalg.quaternion_angle_axis_f64(l.bank, {0, 1, 0})
	controls = {throttle = l.throttle, trim = l.trim, roll = l.roll, yaw = l.yaw}
	settle(&state, model, controls, {gravity = {0, 0, -GRAVITY}, air = standard_air(1000)})
	return
}

@(private="file")
level :: proc(t: ^testing.T, model: ^Model, airspeed: f64, loc := #caller_location) -> (State, Controls) {
	l, ok := level_flight(model, airspeed, standard_air(1000))
	testing.expect(t, ok, "it should be able to fly level", loc = loc)
	return level_state(model, l, airspeed)
}

@(private="file")
pull :: proc(engine: Engine, airspeed, speed: f64) -> f64 {
	return propeller_make(engine.propeller, {0, airspeed, 0}, speed, 1.225).force.y
}

@(test)
performance_matches_the_handbook :: proc(t: ^testing.T) {
	model  := model_make(CESSNA_172)
	air    := standard_air(0)
	weight := model.mass * GRAVITY

	// The handbook's stall speed is without power. With power, the propeller blows over the wing, which helps.
	slowest, fastest: f64
	quiet := glider()
	for airspeed := 23.0; airspeed < 32; airspeed += 0.5 {
		if _, ok := level_flight(&quiet, airspeed, air); ok {
			slowest = airspeed
			break
		}
	}
	for airspeed := 58.0; airspeed < 75; airspeed += 1 {
		l, ok := level_flight(&model, airspeed, air)
		if !ok || l.throttle > 1 { break }
		fastest = airspeed
	}
	near(t, slowest, 26.7, 1.5, "stall speed")       // 53 kt at 1157 kg
	near(t, fastest, 64.8, 3,   "highest speed")     // 126 kt

	climb, _ := level_flight(&model, 38, air) // 74 kt
	near(t, (pull(model.engine, 38, propeller_speed_for(model.engine, {0, 38, 0}, 1, air.density)) - pull(model.engine, 38, climb.propeller_speed)) * 38 / weight, 3.9, 0.8, "climb rate") // 730 ft/min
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

@(test)
stays_level :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 60)
	testing.expectf(t, controls.throttle < 1, "it needs %.2f of its throttle at 60 m/s", controls.throttle)
	fly(&state, controls, 10)
	testing.expectf(t, abs(state.position.z - 1000) < 2, "it ended at %.1f m instead of 1000 m", state.position.z)
}

@(test)
gliders_need_a_tow :: proc(t: ^testing.T) {
	model := glider()
	l, ok := level_flight(&model, 40, standard_air(0))
	testing.expect(t, ok && l.throttle == 0 && l.propeller_speed == 0, "it should fly level behind another plane")
	near(t, l.tow, 0.1, 0.03, "tow, compared to its weight")
}

// ---- vortices.odin

// A rectangular wing without twist, for which the answers are known.
@(private="file")
plain_wing :: proc(span: f64, strips: int) -> Model {
	design := Design{wing_count = 1, mass_count = 1}
	design.masses[0] = {"Weight", 1000, 0, 1}
	design.wings[0]  = {mirrored = true, length = span / 2, root_chord = 1, tip_chord = 1, strips = strips, profile = {lift_slope = math.TAU, max_lift = 1.5}}
	return model_make(design)
}

// Coefficients of lift and drag at some angle. `height` is that above the ground.
@(private="file")
coefficients :: proc(model: ^Model, angle, height: f64) -> (lift, drag: f64) {
	state := State{velocity = {0, 50, 0}, orientation = linalg.quaternion_angle_axis_f64(angle, {1, 0, 0})}
	environment := Environment{air = {density = 1.225}, ground = {up = {0, 0, 1}, height = height}}
	settle(&state, model, {}, environment)
	f    := forces(state, model, {}, environment)
	base := 0.5 * 1.225 * 50 * 50 * model.wing_area
	return f.lift.z / base, -(f.lift.y + f.drag.y) / base
}

@(test)
wings_match_lifting_line_theory :: proc(t: ^testing.T) {
	// By Glauert, for a wing 6 times as long as wide: 4.53 of lift per radian, and 5% more drag than an ideal wing.
	model := plain_wing(6, 24)
	lift, drag := coefficients(&model, 4 * DEG, 1e9)
	near(t, lift / (4 * DEG), 4.53, 0.1, "lift slope")
	near(t, drag * math.PI * 6 / (lift * lift), 1.05, 0.04, "induced drag compared to an ideal wing")
}

@(test)
ground_makes_flying_easier :: proc(t: ^testing.T) {
	model := plain_wing(8, 16)
	lift, drag         := coefficients(&model, 4 * DEG, 1e9)
	low_lift, low_drag := coefficients(&model, 4 * DEG, 0.8)
	testing.expect(t, low_lift > lift, "there should be more lift near the ground")
	near(t, (low_drag / (low_lift * low_lift)) / (drag / (lift * lift)), 0.6, 0.12, "induced drag at a tenth of the span, for the same lift")
}

@(test)
tail_flies_in_the_downwash :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 40)
	environment := Environment{air = standard_air(1000)}
	settle(&state, &model, controls, environment)
	behind  := air_moved_by_plane(state, &model, environment, {0, -4.5, 0.2}).z
	outside := air_moved_by_plane(state, &model, environment, {7, -4.5, 0.8}).z
	testing.expectf(t, behind < -1 && behind > -5, "air behind the wing goes up by %.1f m/s, but should go down", behind)
	testing.expectf(t, outside > 0.3, "air outside of the tips goes up by %.1f m/s", outside)
}

@(test)
very_narrow_strips_are_stable :: proc(t: ^testing.T) {
	model := plain_wing(3, 48)
	state := state_make({0, 0, 1000}, linalg.quaternion_angle_axis_f64(5 * DEG, {1, 0, 0}), 40)
	environment := Environment{air = standard_air(1000)}
	for _ in 0..<240 {
		influence: Influence = ---
		f := forces(state, &model, {}, environment, &influence)
		circulation_advance(&state, &model, &f, &influence, 0.2)
	}
	for i in 1..<48 {
		if !testing.expectf(t, abs(state.circulation[i] - state.circulation[i - 1]) < 6, "strip %d jumps from %.1f to %.1f m²/s", i, state.circulation[i - 1], state.circulation[i]) { return }
	}
}

@(test)
wake_sinks_and_curls_up :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 40)
	environment := Environment{air = standard_air(1000)}
	settle(&state, &model, controls, environment)
	wake := new(Wake)
	defer free(wake)
	wake_update(wake, state, &model, environment, WAKE_INTERVAL)
	total: f64
	for p in wake.rows[0].points[:wake.rows[0].count] { total += p.circulation }
	near(t, total, 0, 1e-9, "all circulation together")

	before := wake.rows[0]
	wake.next = 1
	for _ in 0..<80 { wake_update(wake, state, &model, environment, 1.0 / 80) }
	after := wake.rows[0]
	testing.expectf(t, after.points[0].position.z < before.points[0].position.z - 0.5, "the middle should sink")
	// The right wing's tip is the last point of the first wing.
	tip := 12
	testing.expectf(t, after.points[tip].position.x < before.points[tip].position.x, "the tip should curl inwards")
}

@(test)
stall_spreads_from_the_root :: proc(t: ^testing.T) {
	// The tips are turned down, so they must stall last, without gaps in between. Whatever the number of strips.
	for strips in ([]int{6, 12, 24}) {
		design := CESSNA_172
		design.wings[0].strips = strips
		model := model_make(design)
		state := State{velocity = {0, 32, 0}, orientation = linalg.quaternion_angle_axis_f64(19 * DEG, {1, 0, 0})}
		environment := Environment{air = standard_air(1000)}
		settle(&state, &model, {}, environment)
		f := forces(state, &model, {}, environment)
		testing.expectf(t, f.strips[0].stall > 0.9 && f.strips[strips - 1].stall < 0.1, "root and tip are stalled by %.2f and %.2f", f.strips[0].stall, f.strips[strips - 1].stall)
		for i in 1..<strips {
			testing.expectf(t, f.strips[i].stall < f.strips[i - 1].stall + 0.05, "strip %d of %d is stalled more than the one before it", i, strips)
		}
	}
}

@(test)
rudder_in_a_stall_drops_a_wing :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 32)
	controls.pitch, controls.throttle = 1, 0
	fly(&state, controls, 1)
	controls.yaw = 1
	fly(&state, controls, 2)
	rate := state.angular_velocity.y / DEG
	testing.expectf(t, rate > 30, "it rolls right at only %.0f degrees per second", rate)
}

// ---- propeller.odin

RPM :: 60 / math.TAU

@(test)
propeller_turns_as_fast_as_it_should :: proc(t: ^testing.T) {
	engine := CESSNA_172.engine
	near(t, propeller_speed_for(engine, 0, 1, 1.225) * RPM, 2350, 80, "speed at full power, standing still") // 2300 to 2400
	near(t, propeller_speed_for(engine, 0, 0, 1.225) * RPM, 700, 100, "speed when idle")
	cruise := propeller_speed_for(engine, {0, 62, 0}, 1, 1.225)
	near(t, cruise * RPM, 2700, 100, "speed at full power in fast flight")
	efficiency := pull(engine, 62, cruise) * 62 / (propeller_make(engine.propeller, {0, 62, 0}, cruise, 1.225).load * cruise)
	testing.expectf(t, efficiency > 0.75 && efficiency < 0.9, "%.0f%% of the power pulls the plane", efficiency * 100)
}

@(test)
propeller_turns_the_plane_left :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	environment := Environment{air = standard_air(0)}
	state := State{velocity = {0, 30, 0}, orientation = linalg.quaternion_angle_axis_f64(10 * DEG, {1, 0, 0})}
	idle, full := state, state
	settle(&idle, &model, {}, environment)
	settle(&full, &model, {throttle = 1}, environment)
	change := forces(full, &model, {throttle = 1}, environment).torque - forces(idle, &model, {}, environment).torque
	testing.expectf(t, change.z > 100, "more power yaws it left with %.0f Nm", change.z)
	testing.expectf(t, change.y < -100, "more power rolls it right with %.0f Nm", change.y)
}

@(test)
propeller_blows_over_the_tail :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	environment := Environment{air = standard_air(0)}
	elevator :: proc(model: ^Model, throttle: f64, environment: Environment) -> f64 {
		state := State{velocity = {0, 5, 0}, orientation = 1}
		settle(&state, model, {throttle = throttle}, environment)
		return forces(state, model, {throttle = throttle, pitch = 1}, environment).torque.x - forces(state, model, {throttle = throttle}, environment).torque.x
	}
	testing.expect(t, elevator(&model, 1, environment) > 5 * elevator(&model, 0, environment), "the elevator should work a lot better at full power")
}

// ---- landing_gear.odin

@(private="file")
runway :: proc(state: State) -> Environment {
	return {gravity = {0, 0, -GRAVITY}, air = standard_air(0), ground = {up = {0, 0, 1}, height = state.position.z}}
}

@(private="file")
drive :: proc(state: ^State, model: ^Model, controls: Controls, seconds: f64) {
	for _ in 0..<int(seconds / DT) { step(state, model, controls, runway(state^), DT) }
}

@(private="file")
parked :: proc(model: ^Model) -> (state: State) {
	state = {position = {0, 0, standing_height(model)}, orientation = 1}
	settle(&state, model, {}, runway(state))
	drive(&state, model, {brake = 1}, 2)
	return
}

@(private="file")
heading :: proc(state: State) -> f64 {
	nose := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0})
	return math.atan2(nose.x, nose.y)
}

@(test)
stands_on_its_wheels :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := parked(&model)
	before := state.position
	drive(&state, &model, {brake = 1}, 10)
	testing.expectf(t, linalg.distance(state.position, before) < 0.15, "it moved %.2f m with its brakes on", linalg.distance(state.position, before))
	near(t, forces(state, &model, {brake = 1}, runway(state)).ground.z / (model.mass * GRAVITY), 1, 0.02, "weight on the wheels")
	testing.expect(t, !touches_ground(state, &model, runway(state).ground), "only the wheels should touch the ground")
}

@(test)
takes_off_from_a_runway :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := parked(&model)
	start := state.position.y
	for _ in 0..<int(60 / DT) {
		// The simplest pilot: keeps the nose straight ahead, and raises it a bit when it's fast enough.
		nose  := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0})
		right := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{1, 0, 0})
		controls := Controls{throttle = 1, yaw = clamp(-6 * heading(state), -1, 1), roll = clamp(3 * right.z, -1, 1)}
		if linalg.length(state.velocity) > 28 { controls.pitch = clamp(6 * (0.16 - nose.z), -0.5, 0.7) }
		step(&state, &model, controls, runway(state), DT)
		if state.position.z > standing_height(&model) + 1 { break }
	}
	testing.expectf(t, state.position.z > 2, "it should have taken off")
	// 293 m of rolling, by the handbook, with some flaps that we don't have yet. This also includes the first meter up.
	near(t, state.position.y - start, 380, 100, "distance until it flies")
	testing.expect(t, abs(state.position.x) < 30, "it should stay near the runway")
}

@(test)
nose_stays_down_until_it_rolls :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := parked(&model)
	for _ in 0..<int(20 / DT) {
		controls := Controls{throttle = 1, pitch = 1, yaw = clamp(-6 * heading(state), -1, 1)}
		step(&state, &model, controls, runway(state), DT)
		if forces(state, &model, controls, runway(state)).wheels[2].compression == 0 { break }
	}
	// Pulling all the way raises it long before it can fly, but the air of the propeller alone must not.
	near(t, linalg.length(state.velocity), 12, 4, "speed when the nose wheel leaves the ground")
}

@(test)
brakes_and_steers :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := parked(&model)
	state.velocity.y = 25
	start := state.position.y
	for _ in 0..<int(30 / DT) {
		if state.velocity.y < 0.5 { break }
		step(&state, &model, {brake = 1, yaw = clamp(-6 * heading(state), -1, 1)}, runway(state), DT)
	}
	near(t, state.position.y - start, 140, 40, "braking distance") // 175 m by the handbook, for the whole landing

	state = parked(&model)
	state.velocity.y = 4
	drive(&state, &model, {yaw = 1}, 3)
	testing.expectf(t, heading(state) > 20 * DEG, "it should have turned right, but turned by %.0f degrees", heading(state) / DEG)
}

@(test)
survives_a_hard_landing :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := parked(&model)
	state.position.z += 0.2
	state.velocity    = {0, 28, -2}
	hardest: f64
	for _ in 0..<int(4 / DT) {
		step(&state, &model, {}, runway(state), DT)
		hardest = max(hardest, forces(state, &model, {}, runway(state)).ground.z / (model.mass * GRAVITY))
		if !testing.expect(t, !touches_ground(state, &model, runway(state).ground), "only the wheels should touch the ground") { return }
	}
	testing.expectf(t, hardest > 1.5 && hardest < 4, "the ground pushed with %.1f times its weight", hardest)
}

// ---- flaps, and what the pilot can move

@(test)
flaps_help_to_fly_slowly :: proc(t: ^testing.T) {
	model := glider() // without power, as in the handbook
	slowest :: proc(model: ^Model, flaps: f64) -> f64 {
		// In small steps, as right at the stall there isn't always an answer.
		for airspeed := 24.0; airspeed < 32; airspeed += 0.05 {
			if _, ok := level_flight(model, airspeed, standard_air(0), flaps); ok { return airspeed }
		}
		return 0
	}
	clean, full := slowest(&model, 0), slowest(&model, 1)
	// 48 and 53 kt in the handbook. Ours don't help that much yet: about 1 m/s is missing.
	near(t, full / clean, 48.0 / 53.0, 0.055, "stall speed with flaps, compared to without")

	tuned := model_make(CESSNA_172)
	a, _ := level_flight(&tuned, 33, standard_air(0))
	b, _ := level_flight(&tuned, 33, standard_air(0), 1)
	testing.expect(t, b.angle < a.angle - 3 * DEG, "flaps should lower the nose")
	testing.expect(t, b.throttle > a.throttle + 0.05, "flaps should make drag")
}

@(test)
surfaces_take_time_to_move :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state, controls := level(t, &model, 60)
	controls.flaps, controls.roll = 1, 1
	fly(&state, controls, 0.1)
	testing.expect(t, state.surfaces.roll < 0.4, "nobody moves a yoke that quickly")
	fly(&state, controls, 1.9)
	near(t, state.surfaces.flaps, 2.0 / 7, 0.02, "flaps after 2 of their 7 seconds")
	testing.expectf(t, state.surfaces.roll < 0.9, "at 60 m/s the air should push back, but the ailerons are at %.2f", state.surfaces.roll)
}

@(test)
rolls_away_from_side_wind :: proc(t: ^testing.T) {
	roll :: proc(design: Design) -> f64 {
		model := model_make(design)
		environment := Environment{air = standard_air(0)}
		straight, sideways := State{velocity = {0, 55, 0}, orientation = 1}, State{velocity = {2, 55, 0}, orientation = 1}
		settle(&straight, &model, {}, environment)
		settle(&sideways, &model, {}, environment)
		return forces(sideways, &model, {}, environment).torque.y - forces(straight, &model, {}, environment).torque.y
	}
	high := CESSNA_172
	low  := high
	low.wings[0].position.z = -0.6
	testing.expect(t, roll(high) < 0, "moving to the right should roll it left")
	testing.expect(t, roll(low) > roll(high) + 200, "a high wing should do that more than a low one")
}

@(test)
lands_with_flaps :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	l, ok := level_flight(&model, 32, standard_air(0), 1)
	testing.expect(t, ok, "it should fly level with full flaps")
	state, controls := level_state(&model, l, 32)
	state.position.z = 60
	controls.flaps, controls.throttle = 1, 0.25
	settle(&state, &model, controls, runway(state))
	sink, stopped: f64
	touched, start: f64
	for i in 0..<int(120 / DT) {
		nose  := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0})
		right := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{1, 0, 0})
		above := state.position.z - standing_height(&model)
		// Follows a slope of 1 in 12 with the throttle and holds the nose, then closes the throttle and stops sinking.
		wanted := -32.0 / 12 if above > 6 else -0.3 - 0.35 * max(above, 0)
		pitch  := clamp((0.0 if above > 6 else 0.08) + 0.06 * (wanted - state.velocity.z), -0.08, 0.2)
		controls.pitch    = clamp(5 * (pitch - nose.z) - 1.5 * state.angular_velocity.x, -1, 1)
		controls.throttle = clamp(0.3 + 0.15 * (32 - state.velocity.y), 0, 1) if above > 4 && touched == 0 else 0
		controls.roll     = clamp(2 * right.z, -1, 1)
		controls.yaw      = clamp(-4 * heading(state), -1, 1)
		if touched > 0 { controls.pitch, controls.brake = 0.1, 1 }
		step(&state, &model, controls, runway(state), DT)
		if !testing.expect(t, !touches_ground(state, &model, runway(state).ground), "only the wheels should touch the ground") { return }
		if touched == 0 && forces(state, &model, controls, runway(state)).ground.z > 0 {
			touched, start, sink = f64(i) * DT, state.position.y, -state.velocity.z
		}
		if touched > 0 && state.velocity.y < 0.5 { stopped = state.position.y - start; break }
	}
	testing.expectf(t, touched > 0 && sink < 1.5, "it touched the ground at %.1f m/s", sink)
	near(t, stopped, 175, 60, "distance to stop") // 175 m by the handbook
}

@(test)
test_wind_and_airspeed :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	state := state_make({0, 0, 1000}, 1, 50) // 50 m/s over the ground, to the north
	for wind in ([]f64{-10, 0, 15}) {
		r := readings(state, {velocity = {0, wind, 0}, density = 1.1})
		near(t, r.airspeed, 50 - wind, 1e-9, "airspeed with this tailwind")
	}

	// More air goes up at the right wing than at the left one, so the plane rolls to the left.
	environment := Environment{gravity = {0, 0, -GRAVITY}, air = standard_air(1000)}
	settle(&state, &model, {}, environment)
	before := forces(state, &model, {}, environment).torque.y
	environment.air.change[2, 0] = 0.2
	settle(&state, &model, {}, environment)
	testing.expect(t, forces(state, &model, {}, environment).torque.y < before - 1000, "a gust on the right rolls to the left")
}

// The wind can come from anywhere, also from behind.
@(test)
test_parked_in_the_wind :: proc(t: ^testing.T) {
	model := model_make(CESSNA_172)
	for speed in ([]f64{1, 5, 10}) {
		for degrees := 0.0; degrees < 360; degrees += 15 {
			sin, cos := math.sincos(math.to_radians(degrees))
			wind  := [3]f64{sin, cos, 0} * speed
			state := State{position = {0, 0, standing_height(&model)}, orientation = 1}
			environment := runway(state)
			environment.air.velocity = wind
			settle(&state, &model, {brake = 1}, environment)
			fastest: f64
			for _ in 0..<int(2 / DT) {
				environment.ground.height = state.position.z
				step(&state, &model, {brake = 1}, environment, DT)
				fastest = max(fastest, linalg.length(state.velocity))
			}
			testing.expectf(t, linalg.length(state.velocity) < 0.1 && fastest < 0.5, "%v m/s to %v degrees moves it at %v m/s", speed, degrees, fastest)
		}
	}
}
