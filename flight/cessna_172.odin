package flight

import "core:math"

@(private="file") DEG :: math.RAD_PER_DEG

/*
Cessna 172S Skyhawk, the most produced airplane ever.

Areas, angles of the control surfaces, power and the total mass are published. Positions are measured roughly from
drawings, and the masses are estimates that add up to about the published inertia.
*/
@(rodata)
CESSNA_172 := Design{
	name = "Cessna 172",

	wing_count = 3,
	wings = {
		0 = {
			name            = "Wing",
			position        = {0, 0.05, 0.80},
			mirrored        = true,
			length          = 5.5,
			root_chord      = 1.63,
			tip_chord       = 1.31,
			dihedral        = 1.73 * DEG,
			root_angle      = 1.5 * DEG,
			tip_angle       = -1.5 * DEG, // the tips stall last, so the ailerons keep working
			span_efficiency = 0.8,
			profile         = NACA_2412,
			surfaces        = {
				0 = {control = .Aileron, from = 0.55, to = 0.97, chord = 0.22, up = 20 * DEG, down = 15 * DEG},
				1 = {control = .Flaps,   from = 0.09, to = 0.53, chord = 0.28, down = 30 * DEG, slotted = true},
			},
			strips          = 12,
		},
		1 = {
			name            = "Horizontal tail",
			position        = {0, -4.55, 0.10},
			mirrored        = true,
			length          = 1.72,
			root_chord      = 1.15,
			tip_chord       = 0.80,
			root_angle      = -2 * DEG,
			tip_angle       = -2 * DEG,
			span_efficiency = 0.8,
			profile         = NACA_0012,
			surfaces        = {0 = {control = .Elevator, from = 0, to = 1, chord = 0.40, up = 28 * DEG, down = 23 * DEG}},
			strips          = 4,
		},
		2 = {
			name            = "Vertical tail",
			position        = {0, -4.40, 0.20},
			length          = 1.55,
			root_chord      = 1.40,
			tip_chord       = 0.83,
			dihedral        = 90 * DEG,
			sweep           = 35 * DEG,
			span_efficiency = 0.8,
			profile         = NACA_0012,
			surfaces        = {0 = {control = .Rudder, from = 0, to = 1, chord = 0.40, up = 16 * DEG, down = 16 * DEG}},
			strips          = 5,
		},
	},

	body   = {position = {0, 0.1, -0.2}, drag_area = {2.5, 0.40, 4}, section_count = 11, sections = {
		//     y      bottom   belt   top   width  roundness
		0  = { 2.32, -0.32, -0.10,  0.10,  0.55, 2.2, .None},
		1  = { 2.15, -0.52, -0.10,  0.17,  0.85, 2.6, .None},
		2  = { 1.60, -0.68, -0.05,  0.20,  1.02, 3.0, .None},
		3  = { 1.05, -0.74,  0.05,  0.23,  1.08, 3.5, .All}, // windshield
		4  = { 0.42, -0.76,  0.08,  0.80,  1.10, 4.5, .Sides},
		5  = {-0.38, -0.76,  0.08,  0.80,  1.10, 4.5, .None},
		6  = {-0.46, -0.76,  0.08,  0.80,  1.10, 4.5, .Sides},
		7  = {-1.10, -0.72,  0.10,  0.78,  1.02, 4.0, .None},
		8  = {-1.18, -0.70,  0.10,  0.77,  1.00, 4.0, .All}, // rear window
		9  = {-1.95, -0.55,  0.12,  0.32,  0.80, 3.0, .None},
		10 = {-5.25, -0.06,  0.10,  0.24,  0.12, 2.2, .None},
	}},
	engine = {
		position             = {0, 2.4, -0.1},
		max_power            = 134_000, // 180 hp
		max_speed            = 2700 * math.TAU / 60,
		propeller            = {blades = 2, radius = 0.965, pitch = 1.52, blade_chord = 0.15, inertia = 1.6}, // 76 by 60 inches
		max_static_thrust    = 2200,
		propeller_efficiency = 0.8,
	},

	wheel_count = 2,
	wheels = {
		0 = {name = "Main wheels", position = {1.25, -0.45, -1.18}, mirrored = true, radius = 0.22, travel = 0.30, brake = true},
		1 = {name = "Nose wheel",  position = {0,     1.20, -1.20},                  radius = 0.18, travel = 0.25, steering = 10 * DEG},
	},
	cruise_speed       = 60,
	full_control_speed = 50,
	flaps_time         = 7,

	mass_count = 9,
	masses = {
		0 = {"Engine",            165, {0,  1.75, -0.10}, {0.8, 0.9, 0.7}},
		1 = {"Wings",             130, {0, -0.35,  0.80}, {8.5, 1.3, 0.1}},
		2 = {"Fuel",              120, {0, -0.35,  0.80}, {4.5, 0.8, 0.1}},
		3 = {"Cabin",             240, {0, -0.30, -0.30}, {1.1, 3.0, 1.3}},
		4 = {"Tail boom",          45, {0, -2.80, -0.10}, {0.5, 3.0, 0.6}},
		5 = {"Tail",               26, {0, -4.90,  0.40}, {2.5, 0.7, 1.0}},
		6 = {"People",            160, {0,  0.30, -0.30}, {0.9, 0.4, 0.9}},
		7 = {"Seats, instruments", 140, {0,  0.50, -0.30}, {1.0, 1.2, 0.8}},
		8 = {"Wheels",             85, {0, -0.10, -1.00}, {2.2, 1.2, 0.4}},
	},

	// Typical published estimates, and everything about rotation is tuned by feel.
	simple = {
		wing_area = 16.2,
		section   = {
			lift_slope = 5.0, zero_lift_angle = -0.06, stall_angle = 15 * DEG,
			zero_lift_drag = 0.031, aspect_ratio = 7.45, span_efficiency = 0.8,
		},
		reference_airspeed = 60,
		max_pitch_rate     = 0.8,
		max_roll_rate      = 1.2,
		max_yaw_rate       = 0.4,
		pitch_stability    = 3.0,
		yaw_stability      = 2.5,
		rotation_response  = 0.15,
	},
}

// Shapes that were measured in wind tunnels long ago, and that many planes still use.
NACA_2412 :: Profile{lift_slope = 6.0, zero_lift_angle = -2.1 * DEG, max_lift = 1.6, drag = 0.0085, lift_drag = 0.006, pitching_moment = -0.047}
NACA_0012 :: Profile{lift_slope = 6.0, zero_lift_angle = 0,          max_lift = 1.4, drag = 0.0085, lift_drag = 0.006, pitching_moment = 0} // the same on both sides
