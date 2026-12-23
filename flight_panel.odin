package fsim

import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:debug_ui"
import mu "vendor:microui"

// What aviation uses. Only for showing: everything else is in SI units.
KNOTS :: 3600.0 / 1852.0 // per m/s
FEET  :: 1 / 0.3048      // per m

// Shows what the plane is doing, and changes how it flies while flying. Drag a slider, or shift + click to type.
flight_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground) {
	ctx := &ui.ctx

	// The window ends together with this block, so everything in it must be inside.
	if mu.window(ctx, "Flight", {20, 20, 340, 670}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		mu.checkbox(ctx, "Stop the plane", &sim.stopped) // to look around with the free camera (C)

		if .ACTIVE in mu.header(ctx, "State", {.EXPANDED}) {
			state := sim.current
			r := flight.readings(state, environment_at(state).air)
			stalled := abs(r.angle_of_attack) > sim.params.stall_angle
			altitude     := earth.height(state.position)
			above_ground := altitude - ground_height(ground, state.position)
			climb        := linalg.dot(state.velocity, earth.axes(state.position).up)

			debug_ui.value(ui, "Airspeed",        "%.1f m/s (%.0f kt)", r.airspeed, r.airspeed * KNOTS)
			debug_ui.value(ui, "Altitude",        "%.0f m (%.0f ft)", altitude, altitude * FEET)
			debug_ui.value(ui, "Above ground",    "%.0f m (%.0f ft)", above_ground, above_ground * FEET)
			debug_ui.value(ui, "Climb",           "%+.1f m/s (%+.0f ft/min)", climb, climb * FEET * 60)
			debug_ui.value(ui, "Angle of attack", "%.1f deg%s", math.to_degrees(r.angle_of_attack), "  STALL" if stalled else "")
			debug_ui.value(ui, "Sideslip",        "%.1f deg", math.to_degrees(r.sideslip))
			debug_ui.value(ui, "Throttle",        "%.0f %%", sim.controls.throttle * 100)
		}

		// Limits stay away from 0 where the simulation divides by the value.
		p := &sim.params
		if .ACTIVE in mu.header(ctx, "Params", {.EXPANDED}) {
			debug_ui.slider(ui, "Mass",            &p.mass,                 300,  3000,    "%.0f kg")
			debug_ui.slider(ui, "Wing area",       &p.wing_area,            4,    40,      "%.1f m2")
			debug_ui.slider(ui, "Lift slope",      &p.lift_slope,           1,    8,       "%.2f")
			debug_ui.slider(ui, "Stall angle",     &p.stall_angle,          0.05, 0.6,     "%.3f rad")
			debug_ui.slider(ui, "Zero lift drag",  &p.zero_lift_drag,       0,    0.2,     "%.3f")
			debug_ui.slider(ui, "Max power",       &p.max_power,            0,    500_000, "%.0f W")
			debug_ui.slider(ui, "Max thrust",      &p.max_static_thrust,    0,    15_000,  "%.0f N")

			debug_ui.slider(ui, "Pitch rate",      &p.max_pitch_rate,       0,    3,       "%.2f rad/s")
			debug_ui.slider(ui, "Roll rate",       &p.max_roll_rate,        0,    6,       "%.2f rad/s")
			debug_ui.slider(ui, "Yaw rate",        &p.max_yaw_rate,         0,    2,       "%.2f rad/s")
			debug_ui.slider(ui, "Pitch stability", &p.pitch_stability,      0,    10,      "%.1f")
			debug_ui.slider(ui, "Yaw stability",   &p.yaw_stability,        0,    10,      "%.1f")
			debug_ui.slider(ui, "Trim angle",      &p.trim_angle,           -0.1, 0.2,     "%.3f rad")
			debug_ui.slider(ui, "Response time",   &p.rotation_response,    0.02, 1,       "%.2f s")

			if .SUBMIT in mu.button(ctx, "Reset") {
				p^ = flight.CESSNA_172
			}
		}
	}
}
