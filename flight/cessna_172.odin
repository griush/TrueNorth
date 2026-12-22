package flight

import "core:math"

/*
Cessna 172S Skyhawk, the most produced airplane ever. Mass, dimensions and power are from its handbook.
The coefficients are typical published estimates, and everything about rotation is tuned by feel.
*/
CESSNA_172 :: Params{
	name                 = "Cessna 172",
	mass                 = 1111, // the maximum is 1157

	wing_area            = 16.2,
	aspect_ratio         = 7.45,
	span_efficiency      = 0.8,
	lift_slope           = 5.0,
	zero_lift_angle      = -0.06,
	stall_angle          = 15 * math.RAD_PER_DEG,
	zero_lift_drag       = 0.031,

	max_power            = 134_000, // 180 hp
	max_static_thrust    = 2200,
	propeller_efficiency = 0.8,

	reference_airspeed   = 60,
	max_pitch_rate       = 0.8,
	max_roll_rate        = 1.2,
	max_yaw_rate         = 0.4,
	pitch_stability      = 3.0,
	yaw_stability        = 2.5,
	trim_angle           = 0,
	rotation_response    = 0.15,
}
