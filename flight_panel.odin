package fsim

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:debug_draw"
import "forge:debug_ui"
import mu "vendor:microui"

// What aviation uses. Only for showing: everything else is in SI units.
KNOTS :: 3600.0 / 1852.0 // per m/s
FEET  :: 1 / 0.3048      // per m

@(rodata)
FORCE_COLORS := [Force][3]f32{
	.Lift   = {0.10, 0.90, 0.15},
	.Drag   = {1.00, 0.10, 0.05},
	.Thrust = {1.00, 0.55, 0.02},
	.Weight = {0.15, 0.45, 1.00},
}

Force :: enum { Lift, Drag, Thrust, Weight }

Force_View :: struct {
	visible: bool,
	size:    f64, // m, how long the arrow of the plane's weight on the ground is. The others are to scale.
}

plane_forces :: proc(sim: Simulation, plane: flight.State) -> [Force][3]f64 {
	f := flight.forces(plane, sim.params, sim.controls, environment_at(plane))
	return {.Lift = f.lift, .Drag = f.drag, .Thrust = f.thrust, .Weight = f.weight}
}

// All forces act on the center of mass for now, as the flight model doesn't calculate how they turn the plane.
draw_forces :: proc(lines: ^debug_draw.State, view: Force_View, sim: Simulation, plane: flight.State) {
	if !view.visible { return }
	meters_per_newton := view.size / (sim.params.mass * 9.81)
	for force, name in plane_forces(sim, plane) {
		debug_draw.arrow(lines, plane.position, force * meters_per_newton, FORCE_COLORS[name], 4)
	}
	debug_draw.point(lines, plane.position, {1, 1, 1})
}

// Shows what the plane is doing, and changes how it flies while flying. Drag a slider, or shift + click to type.
flight_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Force_View) {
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

		if .ACTIVE in mu.header(ctx, "Forces", {.EXPANDED}) {
			mu.checkbox(ctx, "Show arrows", &view.visible)
			debug_ui.slider(ui, "Arrow size", &view.size, 1, 30, "%.0f m")
			for force, name in plane_forces(sim^, sim.current) {
				mu.layout_row(ctx, {12, debug_ui.NAME_WIDTH - 12 - ctx.style.spacing, -1})
				mu.draw_rect(ctx, mu.layout_next(ctx), ui_color(FORCE_COLORS[name]))
				mu.label(ctx, fmt.tprint(name))
				newtons := linalg.length(force)
				mu.label(ctx, fmt.tprintf("%.0f N (%.2f x weight)", newtons, newtons / (sim.params.mass * 9.81)))
			}
			mu.layout_row(ctx, {-1})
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

// microui's colors are as they look on a screen, and ours are amounts of light.
@(private="file")
ui_color :: proc(linear: [3]f32) -> mu.Color {
	c := linalg.pow(linear, 1 / 2.2) * 255
	return {u8(c.r), u8(c.g), u8(c.b), 255}
}
