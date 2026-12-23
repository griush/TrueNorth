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
METHOD_NAMES := [flight.Method]string{
	.Simple         = "Simple (before)",
	.Blade_Elements = "Blade elements (step 1)",
	.Vortices       = "Vortices (step 2)",
	.Propeller      = "Propeller (step 4)",
	.Tuned          = "Tuned (step 6)",
}

@(rodata)
FORCE_COLORS := [Force][3]f32{
	.Lift   = {0.10, 0.90, 0.15},
	.Drag   = {1.00, 0.10, 0.05},
	.Thrust = {1.00, 0.55, 0.02},
	.Weight = {0.15, 0.45, 1.00},
	.Ground = {0.70, 0.30, 1.00},
}

Force :: enum { Lift, Drag, Thrust, Weight, Ground }

Force_View :: struct {
	visible: bool,
	strips:  bool,
	wake:    bool,
	air:     bool, // that the plane moves, at its tail
	size:    f64, // m, how long the arrow of the plane's weight on the ground is. The others are to scale.
}

// Enough to mention it. A parked plane also has air coming from anywhere, but nobody cares.
is_stalled :: proc(f: flight.Forces, r: flight.Readings) -> bool { return f.stall > 0.2 && r.airspeed > 10 }

plane_forces :: proc(f: flight.Forces) -> [Force][3]f64 {
	return {.Lift = f.lift, .Drag = f.drag, .Thrust = f.thrust, .Weight = f.weight, .Ground = f.ground}
}

draw_forces :: proc(lines: ^debug_draw.State, view: Force_View, sim: ^Simulation, ground: ^Ground, plane: flight.State) {
	if !view.visible && !view.strips { return }
	f := flight.forces(plane, &sim.model, plane.surfaces, environment_at(plane, ground))
	weight := sim.model.mass * flight.GRAVITY

	// All together, as if they acted on the center of mass.
	if view.visible {
		for force, name in plane_forces(f) {
			debug_draw.arrow(lines, plane.position, force * view.size / weight, FORCE_COLORS[name], 4)
		}
		debug_draw.point(lines, plane.position, {1, 1, 1})
	}

	if view.strips && sim.method != .Simple {
		to_world :: proc(plane: flight.State, v: [3]f64) -> [3]f64 {
			return linalg.quaternion256_mul_vector3(plane.orientation, v)
		}
		// By how hard the air pushes on each m². A quarter of `size` is what the wing needs to carry the plane.
		meters_per_pascal := view.size / 4 * sim.model.wing_area / weight
		for strip, i in sim.model.strips[:sim.model.strip_count] {
			s        := f.strips[i]
			position := plane.position + to_world(plane, strip.position)
			front    := to_world(plane, strip.to_front)
			half     := to_world(plane, strip.along) * strip.width / 2
			color    := linalg.lerp([3]f32{0.1, 0.8, 0.2}, [3]f32{1, 0.05, 0.02}, f32(s.stall))
			debug_draw.quad(lines, {position + front - half, position + front + half, position - front * 3 + half, position - front * 3 - half}, color, width = 1.5)
			debug_draw.arrow(lines, position, to_world(plane, s.lift + s.drag) / strip.area * meters_per_pascal, color)
		}
	}
}

/*
The wake: every line is a leg of a vortex, moving with the air. Orange ones turn clockwise as seen by the pilot, and blue
ones the other way.

The air: how fast the plane makes it move, on a sheet through its tail. Between the wing tips it goes down, and outside
of them up again.
*/
draw_air :: proc(lines: ^debug_draw.State, view: Force_View, sim: ^Simulation, ground: ^Ground, wake: ^flight.Wake, plane: flight.State, dt: f64) {
	if sim.method < .Vortices || !(view.wake || view.air) {
		wake^ = {}
		return
	}
	environment := environment_at(plane, ground)

	if view.wake {
		if !sim.stopped { flight.wake_update(wake, plane, &sim.model, environment, dt) }
		STRONG :: 0.2 // of the strongest strip: a leg like this is drawn as clearly as possible
		strongest := 0.001
		for c in plane.circulation { strongest = max(strongest, abs(c)) }

		// From the plane to the newest row, and from there to older ones.
		newer := flight.wake_row(plane, &sim.model, environment)
		for i in 1..=wake.count {
			older := &wake.rows[(wake.next - i + flight.MAX_WAKE_ROWS) % flight.MAX_WAKE_ROWS]
			if older.count != newer.count { break } // the design changed
			fade := 1 - older.age / (flight.MAX_WAKE_ROWS * flight.WAKE_INTERVAL)
			for point, j in older.points[:older.count] {
				strength := point.circulation / (strongest * STRONG)
				opacity  := min(abs(strength), 1) * fade
				if opacity < 0.03 { continue }
				color := [3]f32{1, 0.35, 0.03} if strength < 0 else [3]f32{0.1, 0.45, 1}
				debug_draw.line(lines, newer.points[j].position, point.position, color, 2, f32(opacity))
			}
			newer = older^
		}
	}

	if view.air {
		COLUMNS :: 25
		ROWS    :: 7
		METERS  :: 0.4 // of arrow, for every m/s
		back := 0.0
		for strip in sim.model.strips[:sim.model.strip_count] { back = min(back, strip.position.y) }
		for row in 0..<ROWS {
			for column in 0..<COLUMNS {
				x := (f64(column) / (COLUMNS - 1) - 0.5) * 1.5 * sim.model.wing_span
				z := (f64(row)    / (ROWS - 1)    - 0.5) * 0.5 * sim.model.wing_span
				moved := flight.air_moved_by_plane(plane, &sim.model, environment, {x, back, z})
				up    := f32(clamp(moved.z / 2, -1, 1))
				color := linalg.lerp([3]f32{0.8, 0.8, 0.8}, [3]f32{1, 0.35, 0.03} if up > 0 else [3]f32{0.1, 0.45, 1}, abs(up))
				at    := plane.position + linalg.quaternion256_mul_vector3(plane.orientation, [3]f64{x, back, z})
				debug_draw.arrow(lines, at, linalg.quaternion256_mul_vector3(plane.orientation, moved * METERS), color, 2)
			}
		}
	}
}

// Where the origin of the plane's design is now. The simulation moves its center of mass.
plane_origin :: proc(model: flight.Model, plane: flight.State) -> [3]f64 {
	return plane.position - linalg.quaternion256_mul_vector3(plane.orientation, model.center)
}

// Shows what the plane is doing, and changes how it flies while flying. Drag a slider, or shift + click to type.
flight_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Force_View) {
	ctx := &ui.ctx
	f := flight.forces(sim.current, &sim.model, sim.current.surfaces, environment_at(sim.current, ground))
	weight := sim.model.mass * flight.GRAVITY

	// The window ends together with this block, so everything in it must be inside.
	if mu.window(ctx, "Flight", {20, 20, 340, 730}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		mu.checkbox(ctx, "Stop the plane", &sim.stopped) // to look around with the free camera (C)
		method := sim.method
		if debug_ui.dropdown(ui, "Flight model", &method, METHOD_NAMES) { simulation_set_method(sim, method) }

		if .ACTIVE in mu.header(ctx, "State", {.EXPANDED}) {
			state := sim.current
			r := flight.readings(state, environment_at(state, ground).air)
			felt := linalg.dot(f.lift + f.drag + f.thrust + f.ground, linalg.quaternion256_mul_vector3(state.orientation, [3]f64{0, 0, 1}))
			altitude     := earth.height(state.position)
			above_ground := altitude - ground_height(ground, state.position)
			climb        := linalg.dot(state.velocity, earth.axes(state.position).up)

			debug_ui.value(ui, "Airspeed",        "%.1f m/s (%.0f kt)", r.airspeed, r.airspeed * KNOTS)
			debug_ui.value(ui, "Altitude",        "%.0f m (%.0f ft)", altitude, altitude * FEET)
			debug_ui.value(ui, "Above ground",    "%.0f m (%.0f ft)", above_ground, above_ground * FEET)
			debug_ui.value(ui, "Climb",           "%+.1f m/s (%+.0f ft/min)", climb, climb * FEET * 60)
			debug_ui.value(ui, "Angle of attack", "%.1f deg%s", math.to_degrees(r.angle_of_attack), "  STALL" if is_stalled(f, r) else "")
			debug_ui.value(ui, "Sideslip",        "%.1f deg", math.to_degrees(r.sideslip))
			debug_ui.value(ui, "G force",         "%.1f", felt / weight)
			debug_ui.value(ui, "Throttle",        "%.0f %%", sim.controls.throttle * 100)
			debug_ui.value(ui, "Propeller",       "%.0f rpm", state.propeller_speed * 60 / math.TAU)
			debug_ui.value(ui, "Trim",            "%+.0f %%", sim.controls.trim * 100)
			debug_ui.value(ui, "Flaps",           "%.0f %%", state.surfaces.flaps * 100)
			debug_ui.value(ui, "Brakes",          "%s", "until 10 % throttle" if sim.parked else "on" if state.surfaces.brake > 0 else "off")
		}

		if .ACTIVE in mu.header(ctx, "Forces", {.EXPANDED}) {
			mu.checkbox(ctx, "Show arrows", &view.visible)
			mu.checkbox(ctx, "Show strips of the wings", &view.strips)
			if sim.method >= .Vortices {
				mu.checkbox(ctx, "Show the wake", &view.wake)
				mu.checkbox(ctx, "Show the air at the tail", &view.air)
			}
			debug_ui.slider(ui, "Arrow size", &view.size, 1, 30, "%.0f m")
			for force, name in plane_forces(f) {
				mu.layout_row(ctx, {12, debug_ui.NAME_WIDTH - 12 - ctx.style.spacing, -1})
				mu.draw_rect(ctx, mu.layout_next(ctx), ui_color(FORCE_COLORS[name]))
				mu.label(ctx, fmt.tprint(name))
				newtons := linalg.length(force)
				mu.label(ctx, fmt.tprintf("%.0f N (%.2f x weight)", newtons, newtons / weight))
			}
			mu.layout_row(ctx, {-1})
		}

		if .ACTIVE in mu.header(ctx, "Design", {.EXPANDED}) { design_section(ui, sim) }
	}
}

// Changes the shape of the plane while flying. Limits stay away from 0 where the simulation divides by the value.
@(private="file")
design_section :: proc(ui: ^debug_ui.State, sim: ^Simulation) {
	DEG :: math.DEG_PER_RAD
	ctx := &ui.ctx
	d   := &sim.design

	if sim.method == .Simple { mu.label(ctx, "Ignored by this model, except engine and masses") }
	for &wing in d.wings[:d.wing_count] {
		// Closes together with this block.
		if .ACTIVE in mu.treenode(ctx, wing.name) {
			debug_ui.slider(ui, "Forward",    &wing.position.y, -8,   3,   "%.2f m")
			debug_ui.slider(ui, "Up",         &wing.position.z, -1.5, 2,   "%.2f m")
			debug_ui.slider(ui, "Length",     &wing.length,     0.3,  15,  "%.2f m")
			debug_ui.slider(ui, "Root chord", &wing.root_chord, 0.1,  4,   "%.2f m")
			debug_ui.slider(ui, "Tip chord",  &wing.tip_chord,  0.1,  4,   "%.2f m")
			debug_ui.slider(ui, "Root angle", &wing.root_angle, -10,  10,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Tip angle",  &wing.tip_angle,  -10,  10,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Dihedral",   &wing.dihedral,   -20,  90,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Sweep",      &wing.sweep,      -30,  60,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Max lift",   &wing.profile.max_lift, 0.5, 3,   "%.2f")
			debug_ui.slider(ui, "Drag",       &wing.profile.drag,     0,   0.1, "%.4f")
		}
	}
	if .ACTIVE in mu.treenode(ctx, "Engine and body") {
		debug_ui.slider(ui, "Max power",  &d.engine.max_power,         0, 500_000, "%.0f W")
		debug_ui.slider(ui, "Max speed",  &d.engine.max_speed,         500, 8000,  "%.0f rpm", 60 / math.TAU)
		debug_ui.slider(ui, "Propeller radius", &d.engine.propeller.radius, 0.2, 3, "%.2f m")
		debug_ui.slider(ui, "Propeller pitch",  &d.engine.propeller.pitch,  0.1, 5, "%.2f m")
		debug_ui.slider(ui, "Blade width",      &d.engine.propeller.blade_chord, 0.03, 0.5, "%.2f m")
		debug_ui.slider(ui, "Front drag", &d.body.drag_area.y,         0, 3,       "%.2f m2")
		debug_ui.slider(ui, "Side drag",  &d.body.drag_area.x,         0, 10,      "%.2f m2")
	}
	if .ACTIVE in mu.treenode(ctx, "Controls") {
		debug_ui.slider(ui, "Full up to", &d.full_control_speed, 0, 300, "%.0f m/s")
		debug_ui.slider(ui, "Flaps take", &d.flaps_time,         0, 30,  "%.0f s")
	}
	if .ACTIVE in mu.treenode(ctx, "Wheels") {
		for &wheel in d.wheels[:d.wheel_count] {
			mu.label(ctx, wheel.name)
			debug_ui.slider(ui, "    Forward", &wheel.position.y, -6,   4,    "%.2f m")
			debug_ui.slider(ui, "    Up",      &wheel.position.z, -3,   1,    "%.2f m")
			debug_ui.slider(ui, "    Side",    &wheel.position.x, 0,    5,    "%.2f m")
			debug_ui.slider(ui, "    Radius",  &wheel.radius,     0.05, 1,    "%.2f m")
			debug_ui.slider(ui, "    Travel",  &wheel.travel,     0.03, 1,    "%.2f m")
		}
	}
	if .ACTIVE in mu.treenode(ctx, "Masses") {
		for &m in d.masses[:d.mass_count] {
			mu.label(ctx, m.name)
			debug_ui.slider(ui, "    Mass",    &m.mass,       1,  1000, "%.0f kg")
			debug_ui.slider(ui, "    Forward", &m.position.y, -6, 4,    "%.2f m")
		}
	}
	mu.layout_row(ctx, {-1})
	if .SUBMIT in mu.button(ctx, "Reset") { d^ = flight.CESSNA_172 }

	simulation_redesign(sim)
}

// microui's colors are as they look on a screen, and ours are amounts of light.
@(private="file")
ui_color :: proc(linear: [3]f32) -> mu.Color {
	c := linalg.pow(linear, 1 / 2.2) * 255
	return {u8(c.r), u8(c.g), u8(c.b), 255}
}
