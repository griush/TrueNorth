package flight

import "core:math"
import "core:math/linalg"
import "core:testing"

/*
A made-up light aircraft with a high wing, a fixed-pitch propeller and a nose wheel. Expected values are those plausible for its size, as it doesn't
correspond to any real aircraft.
*/
@(private="file", rodata)
TRAINER := Design{
	name = "Trainer",

	wing_count = 3,
	wings = {
		0 = {
			name       = "Wing",
			position   = {0, 0.08, 0.8},
			mirrored   = true,
			length     = 5.5,
			root_chord = 1.6,
			tip_chord  = 1.4,
			dihedral   = 2 * DEG,
			root_angle = 1.5 * DEG,
			tip_angle  = -1.5 * DEG, // washout, so that the ailerons remain effective in a stall
			profile    = {lift_slope = 6, zero_lift_angle = -2 * DEG, max_lift = 1.6, drag = 0.0085, lift_drag = 0.006, pitching_moment = -0.05},
			surfaces   = {
				0 = {name = "aileron", inputs = {roll = 1}, from = 0.55, to = 1,    chord = 0.2, up = 20 * DEG, down = 15 * DEG},
				1 = {name = "flaps", inputs = {flaps = 1},   from = 0.1,  to = 0.55, chord = 0.3, down = 30 * DEG, slotted = true},
			},
			strips     = 12,
		},
		1 = {
			name       = "Horizontal tail",
			position   = {0, -4.6, 0.1},
			mirrored   = true,
			length     = 1.7,
			root_chord = 1.1,
			tip_chord  = 0.8,
			root_angle = -2 * DEG,
			tip_angle  = -2 * DEG,
			profile    = SYMMETRIC,
			surfaces   = {0 = {name = "elevator", inputs = {pitch = 1}, from = 0, to = 1, chord = 0.4, up = 28 * DEG, down = 23 * DEG}},
			strips     = 4,
		},
		2 = {
			name       = "Vertical tail",
			position   = {0, -4.5, 0.2},
			length     = 1.5,
			root_chord = 1.4,
			tip_chord  = 0.8,
			dihedral   = 90 * DEG,
			sweep      = 30 * DEG,
			profile    = SYMMETRIC,
			surfaces   = {0 = {name = "rudder", inputs = {yaw = 1}, from = 0, to = 1, chord = 0.4, up = 16 * DEG, down = 16 * DEG}},
			strips     = 5,
		},
	},

	body = {position = {0, 0, -0.2}, drag_area = {2.5, 0.4, 4}, section_count = 5, sections = {
		//    y     bottom top  width roundness
		0 = { 2.3, -0.4,  0.1, 0.7, 2.5},
		1 = { 0.5, -0.75, 0.8, 1.1, 4},
		2 = {-1,   -0.75, 0.8, 1.1, 4},
		3 = {-2,   -0.5,  0.4, 0.75, 3},
		4 = {-5.2, -0.05, 0.2, 0.1, 2},
	}},
	engine = {
		position  = {0, 2.4, -0.1},
		max_power = 130_000,
		max_speed = 2700 * math.TAU / 60,
		propeller = {blades = 2, radius = 0.95, pitch = 1.5, blade_chord = 0.15, inertia = 1.5},
	},

	wheel_count = 2,
	wheels = {
		0 = {name = "Main wheels", position = {1.25, -0.5, -1.2}, mirrored = true, radius = 0.2, travel = 0.3, brake = true},
		1 = {name = "Nose wheel",  position = {0,     1.2, -1.2},                  radius = 0.2, travel = 0.25, steering = 10 * DEG},
	},
	cruise_speed       = 60,
	full_control_speed = 50,
	flaps_time         = 7,

	mass_count = 5,
	masses = {
		0 = {"Engine",        180, {0,  1.7, -0.1}, {0.8, 0.9, 0.7}},
		1 = {"Wings, fuel",   250, {0, -0.35, 0.8}, {7,   1.2, 0.1}},
		2 = {"Cabin, people", 520, {0,  0.1, -0.3}, {1,   2.2, 1.1}},
		3 = {"Tail",           70, {0, -3.6,  0.1}, {1.5, 2.8, 0.7}},
		4 = {"Wheels",         80, {0,  0,   -1},   {2.2, 1.5, 0.4}},
	},
}

@(private="file")
SYMMETRIC :: Profile{lift_slope = 6, max_lift = 1.4, drag = 0.0085, lift_drag = 0.006}

// A generic wing section.
@(private="file") P :: Section{
	lift_slope = 5.0, zero_lift_angle = -0.06, stall_angle = 15 * math.RAD_PER_DEG,
	zero_lift_drag = 0.031, lift_drag = 0.0534,
}
@(private="file") DT :: 1.0 / 120
@(private="file") DEG :: math.RAD_PER_DEG

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s: got %.4f, expected %.4f (+- %.4f)", what, value, expected, tolerance, loc = loc)
}

@(private="file")
readings_for :: proc(velocity: [3]f64) -> Readings {
	return readings({velocity = velocity, orientation = 1}, {})
}

// Flat world, z is up.
@(private="file")
fly :: proc(state: ^State, controls: Controls, seconds: f64, wind: [3]f64 = 0) {
	model := model_make(TRAINER)
	for _ in 0..<int(seconds / DT) {
		environment := Environment{gravity = {0, 0, -9.80665}, air = standard_air(state.position.z)}
		environment.air.velocity = wind
		step(state, &model, controls, environment, DT)
	}
}

// Without propeller, and therefore without its torque and slipstream, or trim to compensate them.
@(private="file")
glider :: proc() -> Model {
	design := TRAINER
	design.engine.propeller = {}
	design.cruise_speed     = 0
	return model_make(design)
}

// ---- Dynamics

@(test)
atmosphere_matches_standard_tables :: proc(t: ^testing.T) {
	near(t, standard_air(0).density,      1.225,  0.001, "density at sea level")
	near(t, standard_air(5000).density,   0.736,  0.001, "density at 5 km")
	near(t, standard_air(15_000).density, 0.1937, 0.002, "density at 15 km")
}

@(test)
angles_have_the_right_sign :: proc(t: ^testing.T) {
	near(t, readings_for({0, 50, -50}).angle_of_attack, 45 * DEG, 1e-9, "angle of attack in descent")
	near(t, readings_for({50, 0, 0}).sideslip,          90 * DEG, 1e-9, "sideslip with lateral velocity")
	// With an eastward heading, body forward is world east.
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
	testing.expect(t, turned({pitch = 1}, {0, 1, 0}).z > 0, "pitch input raises the nose")
	testing.expect(t, turned({roll = 1},  {1, 0, 0}).z < 0, "right roll input lowers the right wing")
	testing.expect(t, turned({yaw = 1},   {0, 1, 0}).x > 0, "right rudder yaws right")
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
	testing.expectf(t, lift_coefficient(P, P.stall_angle + 6*DEG) < 0.75 * best, "loss of lift 6 degrees beyond the stall")
	testing.expectf(t, lift_coefficient(P, -P.stall_angle - 6*DEG) > -0.9 * best && lift_coefficient(P, -P.stall_angle) < 0, "stall at negative angles")
	near(t, lift_coefficient(P, 90 * DEG), 0, 0.01, "lift coefficient at 90 degrees")
}

@(test)
lift_has_no_jumps :: proc(t: ^testing.T) {
	previous := lift_coefficient(P, -math.PI)
	for i in 1..=3600 {
		angle := -math.PI + f64(i) * 0.1 * DEG
		current := lift_coefficient(P, angle)
		if !testing.expectf(t, abs(current - previous) < 0.1, "discontinuity in lift: %.3f to %.3f at %.1f degrees", previous, current, angle / DEG) { return }
		previous = current
	}
}

// ---- drag_coefficient

@(test)
lift_costs_drag :: proc(t: ^testing.T) {
	near(t, drag_coefficient(P, P.zero_lift_angle, 0), 0.031,  0.0005, "drag coefficient at zero lift")
	near(t, drag_coefficient(P, 8.02 * DEG, 1.0),      0.0844, 0.0005, "drag coefficient at a lift coefficient of 1")
}

@(test)
stalling_costs_a_lot_of_drag :: proc(t: ^testing.T) {
	testing.expect(t, drag_coefficient(P, 45 * DEG, lift_coefficient(P, 45 * DEG)) > 0.8, "high drag in post-stall")
	testing.expect(t, drag_coefficient(P, 90 * DEG, lift_coefficient(P, 90 * DEG)) > 1.5, "higher drag at 90 degrees")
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
	near(t, force.x,     0, 0.001, "lateral force")
	near(t, force.y, -1276,    15, "longitudinal force (drag)")
	near(t, force.z, 10716,    30, "vertical force (lift)")
}

@(test)
lift_and_drag_have_the_right_directions :: proc(t: ^testing.T) {
	// In a descent with level attitude, the lift vector is tilted forward.
	velocity := [3]f64{0, 60, -8}
	f := strip_force(flat_strip(), velocity, 0, 1.225)
	near(t, linalg.dot(f.lift, velocity), 0, 1e-6, "work done by lift")
	testing.expect(t, linalg.dot(f.drag, velocity) < 0, "drag opposes the velocity")
	testing.expect(t, (f.lift + f.drag).y > 0, "the forward component of lift exceeds drag")

	// Independence of spanwise flow.
	sideways := strip_force(flat_strip(), velocity + {20, 0, 0}, 0, 1.225)
	near(t, sideways.lift.z, f.lift.z, 1e-6, "lift with spanwise flow")
}

@(test)
standing_still_is_fine :: proc(t: ^testing.T) {
	f := strip_force(flat_strip(), 0, 0.1, 1.225)
	testing.expectf(t, f == {}, "force at zero velocity: got %v, expected 0", f)
}

// ---- model_make

@(test)
weight_is_where_it_should_be :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	near(t, model.mass,      1100, 1e-9, "mass")
	near(t, model.wing_area, 16.5, 1e-9, "wing area")
	near(t, model.wing_span, 11,   1e-9, "wing span")
	near(t, model.center.x,  0,    1e-9, "lateral center of mass")
	identity := model.inertia * model.inverse_inertia
	near(t, identity[1, 1], 1, 1e-9, "inertia times its inverse")
	near(t, identity[1, 2], 0, 1e-9, "inertia times its inverse")
}

@(test)
inertia_of_two_boxes :: proc(t: ^testing.T) {
	// Two boxes of 12 kg, 2 m in front of and behind the center of mass.
	design := Design{mass_count = 2}
	design.masses[0] = {"Front", 12, {0,  3, 0}, {1, 2, 3}}
	design.masses[1] = {"Back",  12, {0, -1, 0}, {1, 2, 3}}
	model := model_make(design)
	near(t, model.center.y, 1, 1e-9, "longitudinal center of mass")
	near(t, model.inertia[0, 0], 2 * (4 + 9 + 12 * 4), 1e-9, "pitch inertia")
	near(t, model.inertia[1, 1], 2 * (1 + 9),          1e-9, "roll inertia")
	near(t, model.inertia[2, 2], 2 * (1 + 4 + 12 * 4), 1e-9, "yaw inertia")
}

@(test)
both_sides_are_the_same :: proc(t: ^testing.T) {
	model := glider()
	state := state_make(0, 1, 60)
	f := forces(state, &model, {trim = 0.1}, {air = standard_air(0)})
	near(t, f.torque.y, 0, 1e-6, "rolling torque")
	near(t, f.torque.z, 0, 1e-6, "yawing torque")
	near(t, f.lift.x,   0, 1e-6, "lateral lift")
}

// ---- Flight of the whole aircraft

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
	testing.expect(t, ok, "level flight has a solution", loc = loc)
	return level_state(model, l, airspeed)
}

@(private="file")
pull :: proc(engine: Engine, airspeed, speed: f64) -> f64 {
	return propeller_make(engine.propeller, {0, airspeed, 0}, speed, 1.225).force.y
}

@(test)
holds_its_height_without_help :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 55)
	fly(&state, controls, 60)
	near(t, state.position.z, 1000, 20, "altitude after one minute")
	near(t, linalg.length(state.velocity), 55, 2, "airspeed after one minute")
}

@(test)
returns_to_its_angle_after_a_pull :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 55)
	before := readings(state, {}).angle_of_attack
	pull := controls
	pull.pitch = 0.3
	fly(&state, pull, 0.5)
	testing.expect(t, readings(state, {}).angle_of_attack > before + 1 * DEG, "pitch input increases the angle of attack")
	fly(&state, controls, 3)
	near(t, readings(state, {}).angle_of_attack / DEG, before / DEG, 1, "angle of attack after release")
}

@(test)
rolls_as_fast_as_a_small_plane :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 55)
	controls.roll = 1
	fly(&state, controls, 1)
	rate := state.angular_velocity.y / DEG
	testing.expectf(t, rate > 40 && rate < 100, "roll rate: %.0f degrees per second", rate)
}

@(test)
pulling_all_the_way_stalls_it :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 32)
	controls.pitch, controls.throttle = 1, 0
	most: f64
	for _ in 0..<50 {
		fly(&state, controls, 0.1)
		most = max(most, forces(state, &model, controls, {air = standard_air(1000)}).stall)
	}
	testing.expectf(t, most > 0.5, "stalled fraction of the wing: only %.0f%%", most * 100)
	for c in state.position { testing.expect(t, abs(c) < 1e5, "numerical stability") }
}

@(test)
banking_turns_the_plane :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 60)
	banked := controls
	banked.roll = 0.5
	fly(&state, banked, 0.7)
	fly(&state, controls, 5)
	testing.expectf(t, state.velocity.x > 10, "lateral velocity after a right bank: %.1f m/s, expected to the right", state.velocity.x)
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
	near(t, windy.position.z - still.position.z, 0,       0.2, "altitude difference")
	testing.expect(t, windy.position.y > 500, "no displacement")
}

@(test)
survives_any_stick_movement :: proc(t: ^testing.T) {
	state := state_make({0, 0, 3000}, 1, 60)
	for i in 0..<240 {
		// All combinations of full deflections, changing every quarter of a second.
		controls := Controls{pitch = f64(i % 3) - 1, roll = f64(i / 3 % 3) - 1, yaw = f64(i / 9 % 3) - 1, throttle = f64(i / 27 % 2)}
		fly(&state, controls, 0.25)
		speed, spin := linalg.length(state.velocity), linalg.length(state.angular_velocity)
		// False for NaN.
		if !testing.expectf(t, speed < 150 && spin < 15, "step %d of 0.25 s: %.0f m/s, angular velocity %.1f rad/s", i, speed, spin) { return }
	}
}

@(test)
stays_level :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 60)
	testing.expectf(t, controls.throttle < 1, "throttle at 60 m/s: %.2f", controls.throttle)
	fly(&state, controls, 10)
	testing.expectf(t, abs(state.position.z - 1000) < 2, "final altitude: got %.1f m, expected 1000 m", state.position.z)
}

@(test)
gliders_need_a_tow :: proc(t: ^testing.T) {
	model := glider()
	l, ok := level_flight(&model, 40, standard_air(0))
	testing.expect(t, ok && l.throttle == 0 && l.propeller_speed == 0, "level flight under tow has a solution")
	near(t, l.tow, 0.1, 0.03, "tow force relative to weight")
}

// ---- vortices.odin

// Untwisted rectangular wing, with known analytical results.
@(private="file")
plain_wing :: proc(span: f64, strips: int) -> Model {
	design := Design{wing_count = 1, mass_count = 1}
	design.masses[0] = {"Weight", 1000, 0, 1}
	design.wings[0]  = {mirrored = true, length = span / 2, root_chord = 1, tip_chord = 1, strips = strips, profile = {lift_slope = math.TAU, max_lift = 1.5}}
	return model_make(design)
}

// Lift and drag coefficients at an angle of attack. `height` is AGL.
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
	// Glauert, for an aspect ratio of 6: lift slope 4.53 per radian, and 5% more induced drag than an elliptical wing.
	model := plain_wing(6, 24)
	lift, drag := coefficients(&model, 4 * DEG, 1e9)
	near(t, lift / (4 * DEG), 4.53, 0.1, "lift slope")
	near(t, drag * math.PI * 6 / (lift * lift), 1.05, 0.04, "induced drag relative to an elliptical wing")
}

@(test)
ground_makes_flying_easier :: proc(t: ^testing.T) {
	model := plain_wing(8, 16)
	lift, drag         := coefficients(&model, 4 * DEG, 1e9)
	low_lift, low_drag := coefficients(&model, 4 * DEG, 0.8)
	testing.expect(t, low_lift > lift, "lift increase in ground effect")
	near(t, (low_drag / (low_lift * low_lift)) / (drag / (lift * lift)), 0.6, 0.12, "induced drag at a height of 0.1 span, at equal lift")
}

@(test)
tail_flies_in_the_downwash :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 40)
	environment := Environment{air = standard_air(1000)}
	settle(&state, &model, controls, environment)
	behind  := air_moved_by_plane(state, &model, environment, {0, -4.5, 0.2}).z
	outside := air_moved_by_plane(state, &model, environment, {7, -4.5, 0.8}).z
	testing.expectf(t, behind < -1 && behind > -5, "vertical velocity behind the wing: %.1f m/s, expected downwash", behind)
	testing.expectf(t, outside > 0.3, "vertical velocity outside of the tips: %.1f m/s", outside)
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
		if !testing.expectf(t, abs(state.circulation[i] - state.circulation[i - 1]) < 6, "discontinuity at strip %d: %.1f to %.1f m²/s", i, state.circulation[i - 1], state.circulation[i]) { return }
	}
}

@(test)
wake_sinks_and_curls_up :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 40)
	environment := Environment{air = standard_air(1000)}
	settle(&state, &model, controls, environment)
	wake := new(Wake)
	defer free(wake)
	wake_update(wake, state, &model, environment, WAKE_INTERVAL)
	total: f64
	for p in wake.rows[0].points[:wake.rows[0].count] { total += p.circulation }
	near(t, total, 0, 1e-9, "total circulation")

	before := wake.rows[0]
	wake.next = 1
	for _ in 0..<80 { wake_update(wake, state, &model, environment, 1.0 / 80) }
	after := wake.rows[0]
	testing.expectf(t, after.points[0].position.z < before.points[0].position.z - 0.5, "the center of the wake descends")
	// The tip of the right wing is the last point of the first wing.
	tip := 12
	testing.expectf(t, after.points[tip].position.x < before.points[tip].position.x, "tip vortex roll-up")
}

@(test)
stall_spreads_from_the_root :: proc(t: ^testing.T) {
	// Due to washout, the stall must progress continuously from root to tip, independently of the strip count.
	for strips in ([]int{6, 12, 24}) {
		design := TRAINER
		design.wings[0].strips = strips
		model := model_make(design)
		state := State{velocity = {0, 32, 0}, orientation = linalg.quaternion_angle_axis_f64(19 * DEG, {1, 0, 0})}
		environment := Environment{air = standard_air(1000)}
		settle(&state, &model, {}, environment)
		f := forces(state, &model, {}, environment)
		testing.expectf(t, f.strips[0].stall > 0.9 && f.strips[strips - 1].stall < 0.1, "stall at root and tip: %.2f and %.2f", f.strips[0].stall, f.strips[strips - 1].stall)
		for i in 1..<strips {
			testing.expectf(t, f.strips[i].stall < f.strips[i - 1].stall + 0.05, "strip %d of %d is stalled more than the previous one", i, strips)
		}
	}
}

@(test)
rudder_in_a_stall_drops_a_wing :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 32)
	controls.pitch, controls.throttle = 1, 0
	fly(&state, controls, 1)
	controls.yaw = 1
	fly(&state, controls, 2)
	rate := state.angular_velocity.y / DEG
	testing.expectf(t, rate > 30, "right roll rate: only %.0f degrees per second", rate)
}

// ---- propeller.odin

RPM :: 60 / math.TAU

@(test)
propeller_turns_as_fast_as_it_should :: proc(t: ^testing.T) {
	engine := TRAINER.engine
	near(t, propeller_speed_for(engine, 0, 1, 1.225) * RPM, 2350, 150, "static speed at full power")
	near(t, propeller_speed_for(engine, 0, 0, 1.225) * RPM, 700, 100, "idle speed")
	cruise := propeller_speed_for(engine, {0, 62, 0}, 1, 1.225)
	near(t, cruise * RPM, 2700, 100, "speed at full power in cruise")
	efficiency := pull(engine, 62, cruise) * 62 / (propeller_make(engine.propeller, {0, 62, 0}, cruise, 1.225).load * cruise)
	testing.expectf(t, efficiency > 0.75 && efficiency < 0.9, "propeller efficiency: %.0f%%", efficiency * 100)
}

@(test)
propeller_turns_the_plane_left :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	environment := Environment{air = standard_air(0)}
	state := State{velocity = {0, 30, 0}, orientation = linalg.quaternion_angle_axis_f64(10 * DEG, {1, 0, 0})}
	idle, full := state, state
	settle(&idle, &model, {}, environment)
	settle(&full, &model, {throttle = 1}, environment)
	change := forces(full, &model, {throttle = 1}, environment).torque - forces(idle, &model, {}, environment).torque
	testing.expectf(t, change.z > 100, "left yawing moment with power: %.0f Nm", change.z)
	testing.expectf(t, change.y < -100, "right rolling moment with power: %.0f Nm", change.y)
}

@(test)
propeller_blows_over_the_tail :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	environment := Environment{air = standard_air(0)}
	elevator :: proc(model: ^Model, throttle: f64, environment: Environment) -> f64 {
		state := State{velocity = {0, 5, 0}, orientation = 1}
		settle(&state, model, {throttle = throttle}, environment)
		return forces(state, model, {throttle = throttle, pitch = 1}, environment).torque.x - forces(state, model, {throttle = throttle}, environment).torque.x
	}
	testing.expect(t, elevator(&model, 1, environment) > 5 * elevator(&model, 0, environment), "slipstream increases elevator effectiveness")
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
	drive(&state, model, {parking_brake = true}, 2)
	return
}

@(private="file")
heading :: proc(state: State) -> f64 {
	nose := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0})
	return math.atan2(nose.x, nose.y)
}

@(test)
stands_on_its_wheels :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	before := state.position
	drive(&state, &model, {parking_brake = true}, 10)
	testing.expectf(t, linalg.distance(state.position, before) < 0.15, "displacement with brakes applied: %.2f m", linalg.distance(state.position, before))
	near(t, forces(state, &model, {parking_brake = true}, runway(state)).ground.z / (model.mass * GRAVITY), 1, 0.02, "load on the wheels")
	testing.expect(t, !touches_ground(state, &model, runway(state).ground), "ground contact other than the wheels")
}

@(test)
takes_off_from_a_runway :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	start := state.position.y
	for _ in 0..<int(60 / DT) {
		// A minimal autopilot: holds the heading, and rotates at takeoff speed.
		nose  := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0})
		right := linalg.quaternion256_mul_vector3(state.orientation, [3]f64{1, 0, 0})
		controls := Controls{throttle = 1, yaw = clamp(-6 * heading(state), -1, 1), roll = clamp(3 * right.z, -1, 1)}
		if linalg.length(state.velocity) > 28 { controls.pitch = clamp(6 * (0.16 - nose.z), -0.5, 0.7) }
		step(&state, &model, controls, runway(state), DT)
		if state.position.z > standing_height(&model) + 1 { break }
	}
	testing.expectf(t, state.position.z > 2, "no takeoff")
	// Including the climb to 1 m.
	near(t, state.position.y - start, 380, 100, "takeoff distance")
	testing.expect(t, abs(state.position.x) < 30, "lateral deviation from the runway")
}

@(test)
nose_stays_down_until_it_rolls :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	for _ in 0..<int(20 / DT) {
		controls := Controls{throttle = 1, pitch = 1, yaw = clamp(-6 * heading(state), -1, 1)}
		step(&state, &model, controls, runway(state), DT)
		if forces(state, &model, controls, runway(state)).wheels[2].compression == 0 { break }
	}
	// With full aft elevator the nose wheel lifts well below takeoff speed, but not from the slipstream alone.
	near(t, linalg.length(state.velocity), 12, 4, "nose wheel liftoff speed")
}

@(test)
brakes_and_steers :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	state.velocity.y = 25
	start := state.position.y
	for _ in 0..<int(30 / DT) {
		if state.velocity.y < 0.5 { break }
		step(&state, &model, {parking_brake = true, yaw = clamp(-6 * heading(state), -1, 1)}, runway(state), DT)
	}
	near(t, state.position.y - start, 140, 40, "braking distance")

	state = parked(&model)
	state.velocity.y = 4
	drive(&state, &model, {yaw = 1}, 3)
	testing.expectf(t, heading(state) > 20 * DEG, "heading change: %.0f degrees, expected a right turn", heading(state) / DEG)
}

@(test)
steers_with_the_brakes :: proc(t: ^testing.T) {
	design := TRAINER
	design.wheels[1].steering, design.wheels[1].caster = 0, 30 * DEG
	model := model_make(design)
	nose  := wheel_index(&design, "Nose wheel", 0)
	turn :: proc(model: ^Model, controls: Controls) -> State {
		state := parked(model)
		state.velocity.y = 4
		drive(&state, model, controls, 2)
		return state
	}
	straight, left, right := turn(&model, {}), turn(&model, {brake_left = 1}), turn(&model, {brake_right = 1})
	near(t, heading(straight) / DEG, 0, 3, "heading change without brakes")
	testing.expectf(t, heading(right) > 20 * DEG, "heading change: %.0f degrees, expected a right turn", heading(right) / DEG)
	near(t, heading(left) - heading(straight), heading(straight) - heading(right), 1 * DEG, "the other side")

	// The wheel follows the turn by itself, up to its stop.
	state := parked(&model)
	state.velocity.y = 4
	drive(&state, &model, {brake_right = 1}, 1)
	testing.expectf(t, state.wheels[nose].angle > 5 * DEG && state.wheels[nose].angle <= 30 * DEG + 1e-9, "angle of the nose wheel: %.0f degrees", state.wheels[nose].angle / DEG)

	// It doesn't wobble when fast, and straightens after a landing at an angle.
	state = parked(&model)
	state.velocity.y = 25
	state.wheels[nose].angle = 20 * DEG
	drive(&state, &model, {parking_brake = true}, 2)
	near(t, state.wheels[nose].angle / DEG, 0, 1, "angle of the nose wheel")
	near(t, heading(state) / DEG, 0, 3, "heading")
}

@(test)
wheels_roll_without_slipping :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	state.velocity.y = 10
	start, turned := state.position.y, state.wheels[0].turned
	drive(&state, &model, {}, 2)
	near(t, (state.wheels[0].turned - turned) * model.wheels[0].radius, state.position.y - start, 0.1, "distance that the wheel rolled")
	// In the air they stop, at once with the brakes.
	state.position.z += 50
	step(&state, &model, {parking_brake = true}, {gravity = {0, 0, -GRAVITY}, air = standard_air(0)}, DT)
	for _ in 0..<int(1 / DT) { step(&state, &model, {parking_brake = true}, {gravity = {0, 0, -GRAVITY}, air = standard_air(0)}, DT) }
	near(t, state.wheels[0].speed, 0, 1, "speed of the wheel")
}

@(test)
nose_dives_little_when_braking :: proc(t: ^testing.T) {
	pitch :: proc(state: State) -> f64 { return math.asin(linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 1, 0}).z) / DEG }
	model := model_make(TRAINER)
	state := parked(&model)
	level := pitch(state)
	state.velocity.y = 20
	lowest, last: f64
	for _ in 0..<int(12 / DT) {
		step(&state, &model, {parking_brake = true}, runway(state), DT)
		last   = pitch(state) - level
		lowest = min(lowest, last)
	}
	testing.expectf(t, lowest < -0.3 && lowest > -2.5, "the nose dives by %.1f degrees", -lowest)
	near(t, last, 0, 0.2, "pitch after stopping")
}

@(test)
survives_a_hard_landing :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := parked(&model)
	state.position.z += 0.2
	state.velocity    = {0, 28, -2}
	hardest: f64
	for _ in 0..<int(4 / DT) {
		step(&state, &model, {}, runway(state), DT)
		hardest = max(hardest, forces(state, &model, {}, runway(state)).ground.z / (model.mass * GRAVITY))
		if !testing.expect(t, !touches_ground(state, &model, runway(state).ground), "ground contact other than the wheels") { return }
	}
	testing.expectf(t, hardest > 1.5 && hardest < 4, "ground reaction: %.1f times the weight", hardest)
}

// ---- Flaps and control forces

@(test)
flaps_help_to_fly_slowly :: proc(t: ^testing.T) {
	model := glider()
	slowest :: proc(model: ^Model, flaps: f64) -> f64 {
		// In small steps, as the solver may not converge close to the stall.
		for airspeed := 24.0; airspeed < 32; airspeed += 0.05 {
			if _, ok := level_flight(model, airspeed, standard_air(0), flaps); ok { return airspeed }
		}
		return 0
	}
	clean, full := slowest(&model, 0), slowest(&model, 1)
	near(t, full / clean, 0.93, 0.04, "ratio of the stall speeds with and without flaps")

	tuned := model_make(TRAINER)
	a, _ := level_flight(&tuned, 33, standard_air(0))
	b, _ := level_flight(&tuned, 33, standard_air(0), 1)
	testing.expect(t, b.angle < a.angle - 3 * DEG, "flaps cause a nose-down moment")
	testing.expect(t, b.throttle > a.throttle + 0.05, "flaps increase drag")
}

@(test)
surfaces_take_time_to_move :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state, controls := level(t, &model, 60)
	controls.flaps, controls.roll = 1, 1
	fly(&state, controls, 0.1)
	testing.expect(t, state.surfaces.roll < 0.4, "control input rate is limited")
	fly(&state, controls, 1.9)
	near(t, state.surfaces.flaps, 2.0 / 7, 0.02, "flap position after 2 of 7 seconds")
	testing.expectf(t, state.surfaces.roll < 0.9, "deflection limit at 60 m/s: ailerons at %.2f", state.surfaces.roll)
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
	high := TRAINER
	low  := high
	low.wings[0].position.z = -0.6
	testing.expect(t, roll(high) < 0, "dihedral effect: rolls away from the sideslip")
	testing.expect(t, roll(low) > roll(high) + 200, "stronger dihedral effect for a high wing")
}

@(test)
lands_with_flaps :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	l, ok := level_flight(&model, 32, standard_air(0), 1)
	testing.expect(t, ok, "level flight with full flaps has a solution")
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
		// Approach on a slope of 1 in 12 with constant attitude and throttle control, then idle power and flare.
		wanted := -32.0 / 12 if above > 6 else -0.3 - 0.35 * max(above, 0)
		pitch  := clamp((0.0 if above > 6 else 0.08) + 0.06 * (wanted - state.velocity.z), -0.08, 0.2)
		controls.pitch    = clamp(5 * (pitch - nose.z) - 1.5 * state.angular_velocity.x, -1, 1)
		controls.throttle = clamp(0.3 + 0.15 * (32 - state.velocity.y), 0, 1) if above > 4 && touched == 0 else 0
		controls.roll     = clamp(2 * right.z, -1, 1)
		controls.yaw      = clamp(-4 * heading(state), -1, 1)
		if touched > 0 { controls.pitch, controls.parking_brake = 0.1, true }
		step(&state, &model, controls, runway(state), DT)
		if !testing.expect(t, !touches_ground(state, &model, runway(state).ground), "ground contact other than the wheels") { return }
		if touched == 0 && forces(state, &model, controls, runway(state)).ground.z > 0 {
			touched, start, sink = f64(i) * DT, state.position.y, -state.velocity.z
		}
		if touched > 0 && state.velocity.y < 0.5 { stopped = state.position.y - start; break }
	}
	testing.expectf(t, touched > 0 && sink < 1.5, "touchdown sink rate: %.1f m/s", sink)
	near(t, stopped, 175, 60, "landing ground roll")
}

@(test)
test_wind_and_airspeed :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := state_make({0, 0, 1000}, 1, 50) // ground speed of 50 m/s, northbound
	for wind in ([]f64{-10, 0, 15}) {
		r := readings(state, {velocity = {0, wind, 0}, density = 1.1})
		near(t, r.airspeed, 50 - wind, 1e-9, "airspeed with a tailwind")
	}

	// Stronger updraft at the right wing causes a left roll.
	environment := Environment{gravity = {0, 0, -GRAVITY}, air = standard_air(1000)}
	settle(&state, &model, {}, environment)
	before := forces(state, &model, {}, environment).torque.y
	environment.air.change[2, 0] = 0.2
	settle(&state, &model, {}, environment)
	testing.expect(t, forces(state, &model, {}, environment).torque.y < before - 1000, "asymmetric updraft causes a left roll")
}

// Parked in wind from any direction, including tailwind.
@(test)
test_parked_in_the_wind :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	for speed in ([]f64{1, 5, 10}) {
		for degrees := 0.0; degrees < 360; degrees += 15 {
			sin, cos := math.sincos(math.to_radians(degrees))
			wind  := [3]f64{sin, cos, 0} * speed
			state := State{position = {0, 0, standing_height(&model)}, orientation = 1}
			environment := runway(state)
			environment.air.velocity = wind
			settle(&state, &model, {parking_brake = true}, environment)
			fastest: f64
			for _ in 0..<int(2 / DT) {
				environment.ground.height = state.position.z
				step(&state, &model, {parking_brake = true}, environment, DT)
				fastest = max(fastest, linalg.length(state.velocity))
			}
			testing.expectf(t, linalg.length(state.velocity) < 0.1 && fastest < 0.5, "wind of %v m/s at %v degrees: displacement of %v m/s", speed, degrees, fastest)
		}
	}
}

// A V-tail replaces elevator and rudder, and twin fins both turn to the same side.
@(test)
surfaces_follow_several_inputs :: proc(t: ^testing.T) {
	torque :: proc(model: ^Model, controls: Controls) -> [3]f64 {
		environment := Environment{gravity = {0, 0, -GRAVITY}, air = standard_air(0)}
		state := state_make(0, 1, 50)
		settle(&state, model, controls, environment)
		return forces(state, model, controls, environment).torque
	}
	design := TRAINER
	design.engine = {} // has asymmetric effects
	design.cruise_speed = 0
	design.wing_count = 2
	tail := &design.wings[1]
	tail.dihedral = 40 * DEG
	tail.surfaces = {0 = {name = "ruddervator", inputs = {pitch = 1, yaw = 1}, from = 0, to = 1, chord = 0.4, up = 20 * DEG, down = 20 * DEG}}
	model := new(Model, context.temp_allocator)
	model^ = model_make(design)
	none, up, right := torque(model, {}), torque(model, {pitch = 0.5}), torque(model, {yaw = 0.5})
	testing.expect(t, up.x - none.x > 500, "nose up")
	near(t, up.z, none.z, 1, "no yaw from pitch")
	testing.expect(t, right.z - none.z < -500, "nose right")
	near(t, right.x, none.x, 0.2 * (up.x - none.x), "little pitch from yaw")

	rudder := Control_Surface{name = "rudder", inputs = {yaw = 1}, up = 1, down = 1}
	testing.expect_value(t, surface_angle(rudder, 1, {yaw = 0.5}), 0.5)
	testing.expect_value(t, surface_angle(rudder, -1, {yaw = 0.5}), -0.5) // its lift direction is mirrored
}

@(test)
the_engine_starts_and_stops :: proc(t: ^testing.T) {
	design := TRAINER
	design.engine.idle_speed = 700 / RPM
	model := model_make(design)
	state := state_make({0, 0, standing_height(&model)}, 1, 0)
	state.engine_stopped = true
	off := Controls{parking_brake = true, engine_off = true}
	settle(&state, &model, off, runway(state))
	run :: proc(state: ^State, model: ^Model, controls: Controls, seconds: f64) { for _ in 0..<int(seconds / DT) { step(state, model, controls, runway(state^), DT) } }
	run(&state, &model, off, 1)
	testing.expect_value(t, state.propeller_speed, 0)

	off.starter = true
	run(&state, &model, off, 3) // without fuel, it only turns
	testing.expect(t, state.engine_stopped && state.propeller_speed * RPM > 100 && state.propeller_speed * RPM < 250, "the starter turns the engine")
	on := Controls{parking_brake = true, starter = true}
	run(&state, &model, on, 1)
	testing.expect(t, !state.engine_stopped, "the engine starts")
	on.starter = false
	run(&state, &model, on, 4)
	near(t, state.propeller_speed * RPM, 700, 40, "regulated idle speed")

	off.starter = false
	run(&state, &model, off, 6)
	testing.expect_value(t, state.propeller_speed, 0)
}

@(test)
flaps_stop_without_power :: proc(t: ^testing.T) {
	model := model_make(TRAINER)
	state := state_make({0, 0, standing_height(&model)}, 1, 0)
	for _ in 0..<60 { step(&state, &model, {parking_brake = true, flaps = 1}, runway(state), DT) }
	reached := state.surfaces.flaps
	testing.expect(t, reached > 0 && reached < 1, "the flaps move")
	for _ in 0..<60 { step(&state, &model, {parking_brake = true, flaps = 1, flaps_stopped = true}, runway(state), DT) }
	testing.expect_value(t, state.surfaces.flaps, reached)
}
