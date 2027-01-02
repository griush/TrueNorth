package truenorth

import "airports"
import "astronomy"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "earth"
import "electrical"
import "flight"
import "forge:debug_draw"
import "forge:debug_ui"
import "forge:gpu"
import "forge:input"
import "forge:platform"
import "pack"
import "terrain"
import mu "vendor:microui"

// All debug panels, ordered by function key. main.odin toggles them.

// ---- Aircraft, F1

// Aviation units, for display only. All other code uses SI units.
KNOTS :: 3600.0 / 1852.0 // per m/s
FEET  :: 1 / 0.3048      // per m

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
	design:  bool, // geometry and masses
	wake:    bool,
	air:     bool, // induced velocity at the tail
	size:    f64, // m, length of the arrow that represents the weight. The others use the same scale.
}

// Threshold for the stall indication. At low airspeed the angle of attack is not meaningful.
is_stalled :: proc(f: flight.Forces, r: flight.Readings) -> bool { return f.stall > 0.2 && r.airspeed > 10 }

plane_forces :: proc(f: flight.Forces) -> [Force][3]f64 {
	return {.Lift = f.lift, .Drag = f.drag, .Thrust = f.thrust, .Weight = f.weight, .Ground = f.ground}
}

draw_forces :: proc(lines: ^debug_draw.State, view: Force_View, sim: ^Simulation, ground: ^Ground, plane: flight.State) {
	if !view.visible && !view.strips { return }
	f := flight.forces(plane, &sim.model, plane.surfaces, environment_at(sim, plane, ground))
	weight := sim.model.mass * flight.GRAVITY

	// All forces are drawn at the center of mass.
	if view.visible {
		for force, name in plane_forces(f) {
			debug_draw.arrow(lines, plane.position, force * view.size / weight, FORCE_COLORS[name], 4)
		}
		debug_draw.point(lines, plane.position, {1, 1, 1})
	}

	if view.strips {
		// Color by dynamic pressure on the strip. A quarter of `size` corresponds to the mean wing loading.
		meters_per_pascal := view.size / 4 * sim.model.wing_area / weight
		for strip, i in sim.model.strips[:sim.model.strip_count] {
			s        := f.strips[i]
			position := plane.position + flight.to_world(plane, strip.position)
			front    := flight.to_world(plane, strip.to_front)
			half     := flight.to_world(plane, strip.along) * strip.width / 2
			color    := linalg.lerp([3]f32{0.1, 0.8, 0.2}, [3]f32{1, 0.05, 0.02}, f32(s.stall))
			debug_draw.quad(lines, {position + front - half, position + front + half, position - front * 3 + half, position - front * 3 - half}, color, width = 1.5)
			debug_draw.arrow(lines, position, flight.to_world(plane, s.lift + s.drag) / strip.area * meters_per_pascal, color)
		}
	}
}

// The design as the flight model sees it, to compare it with the exterior. What is inside of that is faint.
draw_design :: proc(lines: ^debug_draw.State, view: Force_View, sim: ^Simulation, plane: flight.State) {
	if !view.design { return }
	WING    :: [3]f32{0.1, 0.8, 0.2}
	SURFACE :: [3]f32{1, 0.35, 0.03}
	BODY    :: [3]f32{0.1, 0.45, 1}
	WHEEL   :: [3]f32{1, 0.9, 0.1}
	MASS    :: [3]f32{1, 0.1, 0.6}
	d := &sim.design
	origin := plane.position - flight.to_world(plane, sim.model.center)
	world :: proc(plane: flight.State, origin, at: [3]f64) -> [3]f64 { return origin + flight.to_world(plane, at) }

	for wing in d.wings[:d.wing_count] {
		for side in ([2]f64{1, -1}) {
			if side < 0 && !wing.mirrored { continue }
			// `t` is from the root to the tip, and `back` from the leading to the trailing edge.
			on_wing :: proc(wing: flight.Wing, side, t, back: f64) -> [3]f64 {
				return flight.wing_point(wing, t, side) + flight.wing_axes(wing, t, side).forward * math.lerp(wing.root_chord, wing.tip_chord, t) * (0.25 - back)
			}
			patch :: proc(wing: flight.Wing, side, from, to, front: f64) -> [4][3]f64 {
				return {on_wing(wing, side, from, front), on_wing(wing, side, to, front), on_wing(wing, side, to, 1), on_wing(wing, side, from, 1)}
			}
			corners := patch(wing, side, 0, 1, 0)
			for &c in corners { c = world(plane, origin, c) }
			debug_draw.quad(lines, corners, WING)
			for s in wing.surfaces {
				if s.name == "" { continue }
				corners = patch(wing, side, s.from, s.to, 1 - s.chord)
				for &c in corners { c = world(plane, origin, c) }
				debug_draw.quad(lines, corners, SURFACE)
			}
		}
	}

	POINTS :: 24
	before: [POINTS][3]f64
	for s, i in d.body.sections[:d.body.section_count] {
		outline: [POINTS][3]f64
		for &p, j in outline {
			sin, cos := math.sincos(f64(j) * math.TAU / POINTS)
			x := math.sign(cos) * math.pow(abs(cos), 2 / s.roundness)
			z := math.sign(sin) * math.pow(abs(sin), 2 / s.roundness)
			p  = world(plane, origin, {x * s.width / 2, s.y, (s.top + s.bottom) / 2 + z * (s.top - s.bottom) / 2})
		}
		for p, j in outline {
			debug_draw.line(lines, p, outline[(j + 1) % POINTS], BODY)
			if i > 0 && j % (POINTS / 4) == 0 { debug_draw.line(lines, before[j], p, BODY) }
		}
		before = outline
	}

	up, forward := flight.to_world(plane, {0, 0, 1}), flight.to_world(plane, {0, 1, 0})
	for w in d.wheels[:d.wheel_count] {
		for side in ([2]f64{1, -1}) {
			if side < 0 && !w.mirrored { continue }
			at := world(plane, origin, w.position * {side, 1, 1})
			debug_draw.circle(lines, at, forward * w.radius, up * w.radius, WHEEL)
			debug_draw.line(lines, at, at + up * w.travel, WHEEL) // suspension travel
		}
	}
	if p := d.engine.propeller; p.blades > 0 {
		debug_draw.circle(lines, world(plane, origin, d.engine.position), flight.to_world(plane, {p.radius, 0, 0}), up * p.radius, WHEEL)
	}
	for m in d.masses[:d.mass_count] { debug_draw.box(lines, world(plane, origin, m.position), m.size, plane.orientation, MASS) }
	debug_draw.point(lines, plane.position, {1, 1, 1})
}

/*
The wake: each line is a trailing vortex filament, advected with the air. Orange is clockwise circulation as seen by the pilot, and blue
counterclockwise.

The induced velocity field, on a plane through the tail: downwash between the wing tips, and upwash outside of them.
*/
draw_air :: proc(lines: ^debug_draw.State, view: Force_View, sim: ^Simulation, ground: ^Ground, wake: ^flight.Wake, plane: flight.State, dt: f64) {
	if !view.wake && !view.air {
		wake^ = {}
		return
	}
	environment := environment_at(sim, plane, ground)

	if view.wake {
		if !sim.stopped { flight.wake_update(wake, plane, &sim.model, environment, dt) }
		STRONG :: 0.2 // fraction of the maximum circulation that is drawn at full opacity
		strongest := 0.001
		for c in plane.circulation { strongest = max(strongest, abs(c)) }

		// From the wing to the newest row, and then to older ones.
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
		METERS  :: 0.4 // of arrow length, per m/s
		back := 0.0
		for strip in sim.model.strips[:sim.model.strip_count] { back = min(back, strip.position.y) }
		for row in 0..<ROWS {
			for column in 0..<COLUMNS {
				x := (f64(column) / (COLUMNS - 1) - 0.5) * 1.5 * sim.model.wing_span
				z := (f64(row)    / (ROWS - 1)    - 0.5) * 0.5 * sim.model.wing_span
				moved := flight.air_moved_by_plane(plane, &sim.model, environment, {x, back, z})
				up    := f32(clamp(moved.z / 2, -1, 1))
				color := linalg.lerp([3]f32{0.8, 0.8, 0.8}, [3]f32{1, 0.35, 0.03} if up > 0 else [3]f32{0.1, 0.45, 1}, abs(up))
				at    := plane.position + flight.to_world(plane, {x, back, z})
				debug_draw.arrow(lines, at, flight.to_world(plane, moved * METERS), color, 2)
			}
		}
	}
}

// In the middle of the screen, without any controls.
loading_window :: proc(ui: ^debug_ui.State, window: ^platform.Window) {
	SIZE :: [2]i32{160, 44}
	ctx  := &ui.ctx
	from := (linalg.array_cast(window.size, i32) / i32(ui.scale) - SIZE) / 2
	if mu.window(ctx, "Loading", {from.x, from.y, SIZE.x, SIZE.y}, {.NO_TITLE, .NO_CLOSE, .NO_RESIZE, .NO_SCROLL, .NO_INTERACT}) {
		mu.get_current_container(ctx).rect = {from.x, from.y, SIZE.x, SIZE.y} // after a resize of the screen
		mu.layout_row(ctx, {-1}, -1)
		mu.draw_control_text(ctx, "Loading...", mu.layout_next(ctx), .TEXT, {.ALIGN_CENTER})
	}
}

// Installed aircraft, and the telemetry and design of the current one.
aircraft_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Force_View, installed: ^Installed_Aircraft) {
	ctx := &ui.ctx
	// Scope-deferred: the window ends with this block.
	if mu.window(ctx, "Aircraft", {20, 20, 340, 730}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		if .ACTIVE in mu.header(ctx, "Installed", {.EXPANDED}) {
			switch {
			case installed.folder == "":
				mu.text(ctx, "There is no data directory, see the log")
			case len(installed.list) == 0:
				mu.label(ctx, "No aircraft found in")
				mu.text(ctx, installed.folder)
			case:
				for &entry, i in installed.list {
					mu.label(ctx, entry.name if entry.name == entry.id else fmt.tprintf("%s (%s)", entry.name, entry.id))
					if entry.error != "" { mu.text(ctx, entry.error) }
					mu.push_id(ctx, entry.id)
					for &variant, v in entry.variants {
						m := installed.model
						shown := m != nil && m.id == entry.id && m.variant == variant.id
						mu.push_id(ctx, variant.id)
						if .SUBMIT in mu.button(ctx, fmt.tprintf("%s (selected, reload)", variant.name) if shown else variant.name) { installed.wanted = {i, v, true} }
						mu.pop_id(ctx)
					}
					mu.pop_id(ctx)
				}
				if installed.error != "" { mu.text(ctx, installed.error) }
				mu.text(ctx, "Without an airframe and masses, an aircraft is only parked at the start position (R). Select it again after editing its files.")
			}
		}
		if installed.model != nil && len(installed.model.circuit.buses) > 0 { electrical_section(ui, installed.model) }
		if sim.has_aircraft { flight_sections(ui, sim, ground, view) }
	}
}

@(private="file")
electrical_section :: proc(ui: ^debug_ui.State, plane: ^Aircraft_Model) {
	if .ACTIVE not_in mu.header(&ui.ctx, "Electrical", {.EXPANDED}) { return }
	c, state := plane.circuit, plane.power
	for bus, i in c.buses { debug_ui.value(ui, fmt.tprintf("Bus %s", bus), "%.1f V, %.2f A", state.buses[i].volts, state.buses[i].amps) }
	for source, i in c.sources {
		KINDS := [electrical.Source_Kind]string{.Constant = "Source", .Battery = "Battery", .Alternator = "Alternator"}
		charge := fmt.tprintf(", %.1f %%", state.charges[i] * 100) if source.kind == .Battery else ""
		debug_ui.value(ui, fmt.tprintf("%s %s", KINDS[source.kind], source.name), "%s%s", supply_text(state.sources[i]), charge)
	}
	for link, i in c.links { debug_ui.value(ui, fmt.tprintf("Link %s", link.name), "%.2f A", state.links[i]) }
	for contact, i in c.switches {
		s := state.switches[i]
		debug_ui.value(ui, fmt.tprintf("Switch %s", contact.name), "%s, %.2f A", "tripped" if s.tripped else "closed" if s.closed else "open", s.amps)
	}
	for load, i in c.loads { debug_ui.value(ui, fmt.tprintf("Load %s", load.name), "%s", supply_text(state.loads[i])) }

	supply_text :: proc(s: electrical.Supply) -> string { return fmt.tprintf("%.1f V, %.2f A", s.volts, s.amps) if s.volts > 0 else "off" }
}

@(private="file")
brakes_text :: proc(c: flight.Controls) -> string {
	if c.parking_brake { return "parking" }
	return fmt.tprintf("left %.0f %%, right %.0f %%", c.brake_left * 100, c.brake_right * 100) if c.brake_left > 0 || c.brake_right > 0 else "off"
}

// Flight telemetry and live editing of the flight model. Sliders accept drag, or shift + click for text input.
@(private="file")
flight_sections :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Force_View) {
	ctx := &ui.ctx
	f := flight.forces(sim.current, &sim.model, sim.current.surfaces, environment_at(sim, sim.current, ground))
	weight := sim.model.mass * flight.GRAVITY

	mu.checkbox(ctx, "Freeze aircraft", &sim.stopped) // allows inspection with the free camera (C)
	if sim.has_starter {
		if .CHANGE in mu.checkbox(ctx, "Start with the engine running", &sim.starts_running) && sim.start.on_ground && linalg.length(sim.current.velocity) < 1 { simulation_restart(sim) }
	}

	// For gliders, and aircraft without an engine yet.
	if sim.design.engine.propeller.blades == 0 {
		if .SUBMIT in mu.button(ctx, "Push (+5 m/s)") {
			sim.controls.parking_brake = false
			sim.current.velocity += flight.nose(sim.current) * 5
		}
	}

	if .ACTIVE in mu.header(ctx, "State", {.EXPANDED}) {
		state := sim.current
		r := flight.readings(state, environment_at(sim, state, ground).air)
		felt := linalg.dot(f.lift + f.drag + f.thrust + f.ground, flight.to_world(state, {0, 0, 1}))
		altitude     := earth.height(state.position)
		above_ground := altitude - ground_height(ground, state.position)
		climb        := linalg.dot(state.velocity, earth.axes(state.position).up)

		debug_ui.value(ui, "Airspeed",        "%.1f m/s (%.0f kt)", r.airspeed, r.airspeed * KNOTS)
		over_ground := linalg.length(state.velocity - earth.axes(state.position).up * climb)
		debug_ui.value(ui, "Ground speed",    "%.1f m/s (%.0f kt)", over_ground, over_ground * KNOTS)
		debug_ui.value(ui, "Altitude MSL",    "%.0f m (%.0f ft)", altitude, altitude * FEET)
		debug_ui.value(ui, "Height AGL",      "%.0f m (%.0f ft)", above_ground, above_ground * FEET)
		debug_ui.value(ui, "Vertical speed",  "%+.1f m/s (%+.0f ft/min)", climb, climb * FEET * 60)
		debug_ui.value(ui, "Angle of attack", "%.1f deg%s", math.to_degrees(r.angle_of_attack), "  STALL" if is_stalled(f, r) else "")
		debug_ui.value(ui, "Sideslip",        "%.1f deg", math.to_degrees(r.sideslip))
		debug_ui.value(ui, "Load factor",     "%.1f g", felt / weight)
		debug_ui.value(ui, "Throttle",        "%.0f %%", sim.controls.throttle * 100)
		debug_ui.value(ui, "Propeller",       "%.0f rpm", state.propeller_speed * 60 / math.TAU)
		if sim.has_starter { debug_ui.value(ui, "Engine", "%s", "running" if !state.engine_stopped else "starting" if state.surfaces.starter else "off") }
		debug_ui.value(ui, "Trim",            "%+.0f %%", sim.controls.trim * 100)
		debug_ui.value(ui, "Flaps",           "%.0f %%", state.surfaces.flaps * 100)
		debug_ui.value(ui, "Brakes",          "%s", brakes_text(state.surfaces))
	}

	if .ACTIVE in mu.header(ctx, "Forces", {.EXPANDED}) {
		mu.checkbox(ctx, "Geometry and masses", &view.design)
		mu.checkbox(ctx, "Force vectors", &view.visible)
		mu.checkbox(ctx, "Blade elements", &view.strips)
		mu.checkbox(ctx, "Trailing vortices", &view.wake)
		mu.checkbox(ctx, "Downwash at the tail", &view.air)
		debug_ui.slider(ui, "Vector scale", &view.size, 1, 30, "%.0f m")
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

// Live editing of the aircraft geometry. Ranges exclude 0 where the value is a divisor.
@(private="file")
design_section :: proc(ui: ^debug_ui.State, sim: ^Simulation) {
	DEG :: math.DEG_PER_RAD
	ctx := &ui.ctx
	d   := &sim.design

	for &wing in d.wings[:d.wing_count] {
		// Scope-deferred: ends with this block.
		if .ACTIVE in mu.treenode(ctx, wing.name) {
			debug_ui.slider(ui, "Forward",    &wing.position.y, -8,   3,   "%.2f m")
			debug_ui.slider(ui, "Up",         &wing.position.z, -1.5, 2,   "%.2f m")
			debug_ui.slider(ui, "Length",     &wing.length,     0.3,  15,  "%.2f m")
			debug_ui.slider(ui, "Root chord", &wing.root_chord, 0.1,  4,   "%.2f m")
			debug_ui.slider(ui, "Tip chord",  &wing.tip_chord,  0.1,  4,   "%.2f m")
			debug_ui.slider(ui, "Root incidence", &wing.root_angle, -10,  10,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Tip incidence",  &wing.tip_angle,  -10,  10,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Dihedral",   &wing.dihedral,   -20,  90,  "%.1f deg", DEG)
			debug_ui.slider(ui, "Sweep",      &wing.sweep,      -30,  60,  "%.1f deg", DEG)
			debug_ui.slider(ui, "CL max",     &wing.profile.max_lift, 0.5, 3,   "%.2f")
			debug_ui.slider(ui, "CD0",        &wing.profile.drag,     0,   0.1, "%.4f")
		}
	}
	if .ACTIVE in mu.treenode(ctx, "Engine and fuselage") {
		debug_ui.slider(ui, "Max power",  &d.engine.max_power,         0, 500_000, "%.0f W")
		debug_ui.slider(ui, "Max speed",  &d.engine.max_speed,         500, 8000,  "%.0f rpm", 60 / math.TAU)
		debug_ui.slider(ui, "Propeller radius", &d.engine.propeller.radius, 0.2, 3, "%.2f m")
		debug_ui.slider(ui, "Propeller pitch",  &d.engine.propeller.pitch,  0.1, 5, "%.2f m")
		debug_ui.slider(ui, "Blade chord",      &d.engine.propeller.blade_chord, 0.03, 0.5, "%.2f m")
		debug_ui.slider(ui, "Frontal CdA",      &d.body.drag_area.y,   0, 3,       "%.2f m2")
		debug_ui.slider(ui, "Lateral CdA",      &d.body.drag_area.x,   0, 10,      "%.2f m2")
	}
	if .ACTIVE in mu.treenode(ctx, "Controls") {
		debug_ui.slider(ui, "Full deflection",  &d.full_control_speed, 0, 300, "up to %.0f m/s")
		debug_ui.slider(ui, "Flap travel time", &d.flaps_time,         0, 30,  "%.0f s")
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
	if .ACTIVE in mu.treenode(ctx, "Mass and balance") {
		debug_ui.value(ui, "Total mass", "%.0f kg", sim.model.mass)
		debug_ui.value(ui, "Center of mass", "y %.2f m, z %.2f m", sim.model.center.y, sim.model.center.z)
		for w in sim.model.wheels[:sim.model.wheel_count] {
			if w.mirrored && w.position.x + sim.model.center.x < 0 { continue } // the same as on the right
			debug_ui.value(ui, fmt.tprintf("Load on %s", w.name), "%.0f %%", w.share / (sim.model.mass * flight.GRAVITY) * 100)
		}
		for &m in d.masses[:d.mass_count] {
			mu.label(ctx, m.name)
			debug_ui.slider(ui, "    Mass",    &m.mass,       1,  1000, "%.0f kg")
			debug_ui.slider(ui, "    Forward", &m.position.y, -6, 4,    "%.2f m")
		}
	}
	mu.layout_row(ctx, {-1})
	if .SUBMIT in mu.button(ctx, "Reset") { d^ = sim.original }

	simulation_redesign(sim)
}

// microui colors are sRGB-encoded, and ours are linear.
@(private="file")
ui_color :: proc(linear: [3]f32) -> mu.Color {
	c := linalg.pow(linear, 1 / 2.2) * 255
	return {u8(c.r), u8(c.g), u8(c.b), 255}
}

// ---- World, F2

// Time, weather and position. Sliders accept drag, or shift + click for text input.
world_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Weather_View, road_view: ^Road_View, building_view: ^Building_View, clock: ^Clock, maker: ^Terrain_Generator) {
	ctx := &ui.ctx

	// Storage for the sliders. Must persist until the next frame.
	@(static) target := BARCELONA

	if mu.window(ctx, "World", {380, 20, 350, 740}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		here := earth.location(sim.current.position)

		if .ACTIVE in mu.header(ctx, "Time", {.EXPANDED}) {
			longitude := math.to_degrees(here.longitude)
			clock_move(clock, math.to_degrees(here.latitude), longitude)
			offset := clock_offset(clock^, longitude, sim.time)
			debug_ui.value(ui, "Time (UTC)", "%s", time_text(sim.time))
			debug_ui.value(ui, "Local time", "%s", time_text(sim.time + astronomy.Time(offset)))
			debug_ui.value(ui, "Time zone",  "UTC%+.4g %s", offset / 3600, clock.name if clock.rules != nil else "")

			days := f64(sim.time) / SECONDS_PER_DAY
			hour := (days - math.floor(days)) * 24 // floor, as the time is negative before 1970
			before := hour
			if .CHANGE in debug_ui.slider(ui, "Hour (UTC)", &hour, 0, 23.99, "%.2f") {
				sim.time += astronomy.Time((hour - before) * 3600)
			}

			mu.layout_row(ctx, {76, 76, 76, -1})
			if .SUBMIT in mu.button(ctx, "-30 days") { sim.time -= 30 * SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "-1 day")   { sim.time -= SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "+1 day")   { sim.time += SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "+30 days") { sim.time += 30 * SECONDS_PER_DAY }
			mu.layout_row(ctx, {157, -1})
			if .SUBMIT in mu.button(ctx, "Now")        { sim.time = real_time() }
			if .SUBMIT in mu.button(ctx, "Noon today") { sim.time = noon_today(sim.start) }

			// Global weather and snow cover follow the simulated time. The aircraft, wind and waves run in real time.
			debug_ui.slider(ui, "Time speed", &sim.time_speed, 0, 1000, "%.0f x")
			mu.layout_row(ctx, {60, 60, 60, 60, -1})
			if .SUBMIT in mu.button(ctx, "Stop")   { sim.time_speed = 0 }
			if .SUBMIT in mu.button(ctx, "1 x")    { sim.time_speed = 1 }
			if .SUBMIT in mu.button(ctx, "10 x")   { sim.time_speed = 10 }
			if .SUBMIT in mu.button(ctx, "100 x")  { sim.time_speed = 100 }
			if .SUBMIT in mu.button(ctx, "1000 x") { sim.time_speed = 1000 }

			// Local date and time for the jump. Must persist until the next frame.
			@(static) date: struct{day, month, year, hour, minute: f32}
			if date.year == 0 {
				year, month, day, hour, minute := date_at(sim.time + astronomy.Time(offset))
				date = {f32(day), f32(month), f32(year), f32(hour), f32(minute)}
			}
			mu.layout_row(ctx, {debug_ui.NAME_WIDTH, 50, 50, -1})
			mu.label(ctx, "Day, month, year")
			mu.slider(ctx, &date.day,   1,    31,   1, "%.0f")
			mu.slider(ctx, &date.month, 1,    12,   1, "%.0f")
			mu.slider(ctx, &date.year,  1900, 2100, 1, "%.0f")
			mu.layout_row(ctx, {debug_ui.NAME_WIDTH, 50, 50, -1})
			mu.label(ctx, "Local hour, min")
			mu.slider(ctx, &date.hour,   0, 23, 1, "%.0f")
			mu.slider(ctx, &date.minute, 0, 59, 1, "%.0f")
			if .SUBMIT in mu.button(ctx, "Set time") {
				sim.time = clock_moment(clock^, longitude, int(date.year), int(date.month), int(date.day), int(date.hour), int(date.minute))
			}
			mu.layout_row(ctx, {-1})
		}

		weather_sections(ui, sim, ground, view)

		if .ACTIVE in mu.header(ctx, "Teleport", {.EXPANDED}) {
			debug_ui.value(ui, "Position", "%.4f, %.4f", math.to_degrees(here.latitude), math.to_degrees(here.longitude))
			debug_ui.slider(ui, "Latitude",  &target.latitude,  -90,  90,     "%.4f")
			debug_ui.slider(ui, "Longitude", &target.longitude, -180, 180,    "%.4f")
			debug_ui.slider(ui, "Height",    &target.height,    100,  20_000, "%.0f m")
			debug_ui.slider(ui, "Heading",   &target.heading,   0,    360,    "%.0f deg")
			if .SUBMIT in mu.button(ctx, "Snap to ground") {
				sim.start.name, sim.start.on_ground = "", true
				sim.start.latitude, sim.start.longitude = math.to_degrees(here.latitude), math.to_degrees(here.longitude)
				sim.start.heading = math.to_degrees(earth.heading(earth.axes(sim.current.position), flight.nose(sim.current)))
				simulation_teleport(sim, sim.start)
			}
			mu.push_id(ctx, "target") // the header has the same label, and otherwise the same ID
			if .SUBMIT in mu.button(ctx, "Teleport") {
				target.on_ground = false
				simulation_teleport(sim, target)
			}
			mu.pop_id(ctx)
		}

		terrain_generator_section(ui, maker, sim, ground)

		if .ACTIVE in mu.header(ctx, "Terrain") {
			debug_ui.value(ui, "Tiles", "%s", ground_status(ground))
			mu.checkbox(ctx, "Road center lines", &road_view.lines)
			mu.checkbox(ctx, "Road arcs and junctions", &road_view.points)
			mu.checkbox(ctx, "Building outlines", &building_view.show)
			if building_view.show { mu.text(ctx, "Height source: green tagged, blue from levels, red estimated") }
			regions: for region, i in ground.regions {
				for other in ground.regions[:i] { if other.notice == region.notice { continue regions } }
				// Attribution required by the ODbL. The font has no glyphs for © or ö.
				notice, _ := strings.replace_all(region.notice, "©", "(c)", context.temp_allocator)
				mu.text(ctx, notice)
			}
			colors_notice, _ := strings.replace_all(terrain.WORLD_COLORS_NOTICE, "ö", "o", context.temp_allocator)
			mu.text(ctx, colors_notice)
			lights_notice, _ := strings.replace_all(terrain.WORLD_LIGHTS_NOTICE, "á", "a", context.temp_allocator)
			mu.text(ctx, lights_notice)
		}
	}
}

// ---- Performance, F3

// Frame time statistics. Updated twice per second, for legibility.
Performance :: struct {
	shown:     Frame_Times, // averages of the last interval
	worst:     f64,         // maximum of the interval

	measuring: Frame_Times, // sums of the current interval
	worst_now: f64,
	frames:    int,
}

// In seconds.
Frame_Times :: struct {
	total: f64, // frame to frame, including presentation wait
	cpu:   f64, // excluding waits
	gpu:   [dynamic; gpu.MAX_TIMINGS]gpu.Timing, // GPU timestamps of `cmd_time`
}

PERFORMANCE_PERIOD :: 0.5 // s

// Call once per frame, regardless of panel visibility. `waited` is the CPU idle time included in `total`.
performance_measure :: proc(p: ^Performance, total, waited: f64, timings: []gpu.Timing) {
	p.measuring.total += total
	p.measuring.cpu   += total - waited
	p.worst_now        = max(p.worst_now, total)
	p.frames          += 1
	outer: for timing in timings {
		for &part in p.measuring.gpu {
			if part.name == timing.name {
				part.seconds += timing.seconds
				continue outer
			}
		}
		append(&p.measuring.gpu, timing)
	}

	if p.measuring.total >= PERFORMANCE_PERIOD {
		average := p.measuring
		average.total /= f64(p.frames)
		average.cpu   /= f64(p.frames)
		for &part in average.gpu { part.seconds /= f64(p.frames) }
		p^ = {shown = average, worst = p.worst_now}
	}
}

// Groups of GPU passes, by their `cmd_time` label. Unlisted passes go to the last group.
Part_Group :: enum { Ground, Sky, Sea, Picture, Other }

@(rodata)
PART_GROUPS := [Part_Group][]string{
	.Ground  = {"Terrain", "Runways", "Forests", "Buildings", "Lights", "Models", "Shadows"},
	.Sky     = {"Clouds", "Atmosphere", "Sky", "Stars"},
	.Sea     = {"Waves", "Sea"},
	.Picture = {"SSAO", "TAA", "Bloom", "Tone mapping"},
	.Other   = {},
}

performance_panel :: proc(ui: ^debug_ui.State, p: Performance) {
	milliseconds :: proc(ui: ^debug_ui.State, name: string, seconds: f64) {
		debug_ui.value(ui, name, "%.2f ms", seconds * 1000)
	}
	group_of :: proc(name: string) -> Part_Group {
		for names, group in PART_GROUPS {
			if slice.contains(names, name) { return group }
		}
		return .Other
	}

	ctx := &ui.ctx
	if mu.window(ctx, "Performance", {740, 20, 260, 370}, {.NO_CLOSE}) {
		gpu_total: f64
		groups: [Part_Group]f64
		for part in p.shown.gpu {
			gpu_total += part.seconds
			groups[group_of(part.name)] += part.seconds
		}

		mu.layout_row(ctx, {-1})
		if .ACTIVE in mu.header(ctx, "Frame", {.EXPANDED}) {
			debug_ui.value(ui, "FPS", "%.0f", 1 / p.shown.total if p.shown.total > 0 else 0)
			milliseconds(ui, "Frame time",  p.shown.total)
			milliseconds(ui, "Worst frame", p.worst)
			milliseconds(ui, "CPU",         p.shown.cpu)
			milliseconds(ui, "GPU",         gpu_total)
		}

		mu.layout_row(ctx, {-1})
		if .ACTIVE in mu.header(ctx, "GPU", {.EXPANDED}) {
			for seconds, group in groups {
				// Expandable groups, with the sum always visible.
				open := .ACTIVE in mu.begin_treenode(ctx, fmt.tprint(group))
				mu.draw_control_text(ctx, fmt.tprintf("%.2f ms", seconds * 1000), ctx.last_rect, .TEXT, {.ALIGN_RIGHT})
				if !open { continue }
				for part in p.shown.gpu {
					if group_of(part.name) == group { milliseconds(ui, part.name, part.seconds) }
				}
				mu.end_treenode(ctx)
			}
		}
	}
}

// ---- Controls, F4

// Device state and bindings.
controls_panel :: proc(ui: ^debug_ui.State, controls: ^input.State, plane: ^Aircraft_Model) {
	// Scope-deferred: the window ends with this block.
	if mu.window(&ui.ctx, "Controls", {380, 20, 460, 670}, {.NO_CLOSE}) {
		actions_section(ui, controls)
		for slot in 0..<len(controls.slots) { device_section(ui, controls, slot, plane) }
	}
}

@(private="file")
actions_section :: proc(ui: ^debug_ui.State, controls: ^input.State) {
	ctx := &ui.ctx
	if .ACTIVE in mu.header(ctx, "Actions", {.EXPANDED}) {
		for action, a in controls.actions {
			mu.layout_row(ctx, {110, 100, 130, -1})
			mu.label(ctx, action.name)
			debug_ui.bar(ui, action.value, -1 if action.kind == .Axis else 0, 1)

			// Current binding.
			owner_text := ""
			if owner, owned := action.owner.?; owned {
				profile := controls.profiles[controls.slots[owner.slot].profile]
				owner_text = input.binding_sources(profile, profile.bindings[owner.binding])
			}
			listening := controls.listening
			if listening.stage != .No && listening.action == a {
				owner_text = "now the opposite direction" if listening.stage == .Negative else "waiting for input..."
			}
			mu.label(ctx, owner_text)

			mu.push_id(ctx, uintptr(a + 1))
			if listening.stage != .No && listening.action == a {
				if .SUBMIT in mu.button(ctx, "Cancel") { input.listen_cancel(controls) }
			} else if .SUBMIT in mu.button(ctx, "Bind") {
				input.listen(controls, a)
			}
			mu.pop_id(ctx)
		}
		mu.layout_row(ctx, {-1})
	}
}

@(private="file")
device_section :: proc(ui: ^debug_ui.State, controls: ^input.State, s: int, plane: ^Aircraft_Model) {
	ctx  := &ui.ctx
	slot := controls.slots[s]
	if slot.profile < 0 { return }
	mu.push_id(ctx, uintptr(1000 + s))
	defer mu.pop_id(ctx)

	profile := &controls.profiles[slot.profile]
	mu.layout_row(ctx, {-1})
	if .ACTIVE not_in mu.header(ctx, profile.name, {.EXPANDED} if s != input.KEYBOARD else {}) { return }
	if plane == nil {
		mu.layout_row(ctx, {110, 110})
		if .SUBMIT in mu.button(ctx, "Save") { controls_save(controls, profile^, nil) }
	} else {
		saved: bool
		if path, ok := controls_file(profile^, plane); ok { saved = os.is_file(path) }
		mu.layout_row(ctx, {-90, -1})
		mu.label(ctx, fmt.tprintf("Saved for %s" if saved else "Nothing saved for %s", plane.id))
		if !saved { mu.label(ctx, "") } else if .SUBMIT in mu.button(ctx, "Delete") { controls_forget(controls, profile^, plane) }
		mu.layout_row(ctx, {150, 130, 110})
		if .SUBMIT in mu.button(ctx, "Save for this aircraft") { controls_save(controls, profile^, plane) }
		if .SUBMIT in mu.button(ctx, "Save for all") { controls_save(controls, profile^, nil) }
	}
	if .SUBMIT in mu.button(ctx, "Defaults") { _ = controls_reload(controls, plane, {.Defaults}, profile.ids[0]) }
	mu.layout_row(ctx, {-1})
	if s != input.KEYBOARD {
		debug_ui.value(ui, "Device", "%04x:%04x", slot.device.maker, slot.device.product)
		device_state(ui, profile^, slot)
	}

	removed := -1
	for &binding, b in profile.bindings {
		mu.push_id(ctx, uintptr(b + 1))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {110, -70, -1})
		mu.label(ctx, controls.actions[binding.action].name)
		mu.label(ctx, input.binding_sources(profile^, binding))
		if .SUBMIT in mu.button(ctx, "Remove") { removed = b }
		if controls.actions[binding.action].kind != .Button {
			debug_ui.slider(ui, "    dead zone", &binding.deadzone, 0, 0.5)
			debug_ui.slider(ui, "    curve", &binding.curve, 0.5, 4, "%.2f")
		}
	}
	if removed >= 0 { input.unbind(controls, slot.profile, profile.bindings[removed].action) }
}

// Raw state of every axis, button and hat, bound or not, to identify their indices.
@(private="file")
device_state :: proc(ui: ^debug_ui.State, profile: input.Profile, slot: input.Slot) {
	device := slot.device
	mu.layout_row(&ui.ctx, {110, 100, 110, -1})
	for axis in 0..<device.axis_count {
		mu.label(&ui.ctx, fmt.tprintf("%d %s", axis, input.part_name(profile, {kind = .Axis, index = axis})))
		debug_ui.bar(ui, f64(device.axes[axis]), -1, 1)
	}
	mu.layout_row(&ui.ctx, {-1})

	buttons := ""
	for button in device.buttons {
		name := input.part_name(profile, {kind = .Button, index = button})
		buttons = fmt.tprintf("%s %d (%s)", buttons, button, name)
	}
	debug_ui.value(ui, "Buttons", "%s", buttons)
	for hat in 0..<device.hat_count { debug_ui.value(ui, fmt.tprintf("Hat %d", hat), "%d %d", device.hats[hat].x, device.hats[hat].y) }
}

// ---- Graphics, F5

graphics_panel :: proc(ui: ^debug_ui.State, g: ^Graphics) {
	ctx := &ui.ctx
	if mu.window(ctx, "Graphics", {900, 20, 340, 790}, {.NO_CLOSE}) {
		if .ACTIVE in mu.header(ctx, "Camera", {.EXPANDED}) {
			if debug_ui.dropdown(ui, "Preset", &g.view, VIEW_NAMES) { g.look = LOOKS[g.view] }
			debug_ui.slider(ui, "Field of view", &g.field_of_view, 2, 110, "%.0f deg")
			mu.layout_row(ctx, {-1})
		}
		if .ACTIVE in mu.header(ctx, "Quality", {.EXPANDED}) {
			debug_ui.dropdown(ui, "Resolution", &g.resolution, RESOLUTION_NAMES)
			debug_ui.slider(ui, "Terrain LOD", &g.terrain_detail, 0.5, 1.5, "%.2f x")
			debug_ui.slider(ui, "Tree distance", &g.forests, 0, 2, "%.2f x")
			debug_ui.slider(ui, "Building distance", &g.buildings, 0, 2, "%.2f x")
			mu.layout_row(ctx, {-1})
			mu.checkbox(ctx, "Terrain shadows", &g.terrain_shadows)
			mu.checkbox(ctx, "Aircraft shadow", &g.plane_shadows)
			mu.checkbox(ctx, "Tree and building shadows", &g.near_shadows)
			mu.checkbox(ctx, "Anti-aliasing (TAA)",      &g.antialias)
			mu.checkbox(ctx, "Reflections (SSR)",        &g.reflections)
			mu.checkbox(ctx, "Bloom",                    &g.show_bloom)
			mu.checkbox(ctx, "Ambient occlusion (SSAO)", &g.show_corners)
		}
		if .ACTIVE in mu.header(ctx, "Effects", {.EXPANDED}) {
			if .ACTIVE in mu.treenode(ctx, "Exposure", {.EXPANDED}) {
				debug_ui.slider(ui, "Compensation", &g.exposure, -5, 5, "%+.1f EV")
				mu.layout_row(ctx, {-1})
				mu.checkbox(ctx, "Auto exposure", &g.automatic)
				if g.automatic {
					debug_ui.slider(ui, "Strength",         &g.adaptation, 0,    1,  "%.2f")
					debug_ui.slider(ui, "Maximum",          &g.limit,      0,    20, "%+.1f EV")
					debug_ui.slider(ui, "Light adaptation", &g.brighter,   0.05, 5,  "%.1f s")
					debug_ui.slider(ui, "Dark adaptation",  &g.darker,     0.05, 20, "%.1f s")
					debug_ui.slider(ui, "Local exposure",   &g.local,      0,    1,  "%.2f")
					debug_ui.slider(ui, "Night desat.",     &g.night,      0,    1,  "%.2f")
				}
				mu.layout_row(ctx, {-1})
			}
			if .ACTIVE in mu.treenode(ctx, "Color grading", {.EXPANDED}) {
				debug_ui.dropdown(ui, "Tone mapper", &g.curve, CURVE_NAMES)
				debug_ui.slider(ui, "Satellite tint", &g.tint,    0,   1, "%.2f")
				debug_ui.slider(ui, "Contrast",    &g.contrast,   0.5, 2, "%.2f")
				debug_ui.slider(ui, "Saturation",  &g.saturation, 0,   2, "%.2f")
				debug_ui.slider(ui, "Temperature", &g.warmth,     -1,  1, "%+.2f")
				mu.layout_row(ctx, {-1})
			}
			if .ACTIVE in mu.treenode(ctx, "Light", {.EXPANDED}) {
				debug_ui.slider(ui, "God rays", &g.beams, 0, 20, "%.1f x")
				if g.show_bloom { debug_ui.slider(ui, "Bloom", &g.bloom, 0, 0.5, "%.3f") }
				if g.show_bloom && g.view == .Camera {
					debug_ui.slider(ui, "Aperture blades", &g.blades,    3, 12, "%.0f")
					debug_ui.slider(ui, "Blade curvature", &g.roundness, 0, 1,  "%.2f")
				}
				if g.show_corners { debug_ui.slider(ui, "SSAO", &g.corners, 0, 2, "%.2f") }
				debug_ui.slider(ui, "Vignette", &g.vignette, 0, 1, "%.2f")
				mu.layout_row(ctx, {-1})
			}
		}
		if .SUBMIT in mu.button(ctx, "Reset") { g^ = graphics_default() }
	}
}

// ---- Airports, F6

// Search by ICAO code or name, then select a runway end or a stand as the start position.
airports_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, a: ^Airports) {
	ctx := &ui.ctx
	if mu.window(ctx, "Airports", {740, 20, 340, 380}, {.NO_CLOSE}) { airports_list(ctx, sim, a) }
}

@(private="file")
airports_list :: proc(ctx: ^mu.Context, sim: ^Simulation, a: ^Airports) {
	SHOWN :: 8
	@(static) typed: [64]u8
	@(static) typed_size: int
	@(static) chosen := -1
	@(static) results: [SHOWN]int
	@(static) result_count, total: int
	@(static) searched: int // Airports.version

	mu.layout_row(ctx, {50, -1})
	mu.label(ctx, "Search")
	changed := .CHANGE in mu.textbox(ctx, typed[:], &typed_size)
	mu.layout_row(ctx, {-1})
	if changed || searched != a.version {
		searched, chosen = a.version, -1
		result_count, total = airports_search(a, string(typed[:typed_size]), results[:])
	}

	if chosen < 0 {
		if len(a.list) > 0 { mu.label(ctx, fmt.tprintf("%d detailed airport%s", len(a.list), "" if len(a.list) == 1 else "s")) }
		for i in results[:result_count] {
			mu.push_id(ctx, uintptr(i))
			if .SUBMIT in mu.button(ctx, airport_title(a.list[i])) { chosen = i }
			mu.pop_id(ctx)
		}
		if total > result_count { mu.label(ctx, fmt.tprintf("... and %d more", total - result_count)) }
		if len(a.list) == 0 {
			mu.text(ctx, "Airports are part of detailed terrain. Generate a region in the World panel (F2).")
		} else if total == 0 {
			mu.label(ctx, "None")
		}
		return
	}

	airport := a.list[chosen]
	mu.label(ctx, airport_title(airport))
	mu.label(ctx, "Start on runway")
	for r, i in airport.runways {
		mu.layout_row(ctx, {60, 60, -1})
		for end, e in r.ends {
			mu.push_id(ctx, uintptr(i * 2 + e))
			if .SUBMIT in mu.button(ctx, end.name if end.name != "" else "?") { simulation_teleport(sim, runway_place(airport, i, e)) }
			mu.pop_id(ctx)
		}
		mu.label(ctx, fmt.tprintf("%.0f x %.0f m, %v%s", airports.runway_length(r), r.width, r.surface, ", lit" if is_lit(r) else ""))
	}
	mu.layout_row(ctx, {-1})
	if len(airport.stands) > 0 {
		mu.label(ctx, fmt.tprintf("Start on stand (%d)", len(airport.stands)))
		COLUMNS :: 5
		rows := (len(airport.stands) + COLUMNS - 1) / COLUMNS
		mu.layout_row(ctx, {-1}, i32(min(rows * 26 + 10, 140)))
		mu.begin_panel(ctx, "Stands")
		mu.layout_row(ctx, {52, 52, 52, 52, 52})
		for s, i in airport.stands {
			mu.push_id(ctx, uintptr(0x1000 + i))
			if .SUBMIT in mu.button(ctx, s.name if s.name != "" else "-") { simulation_teleport(sim, stand_start(airport, i)) }
			mu.pop_id(ctx)
		}
		mu.end_panel(ctx)
		mu.layout_row(ctx, {-1})
	}
	// For future navigation radios.
	BEACON_DISTANCE :: 30_000 // m
	names := airports.BEACON_NAMES
	here  := earth.position(airport.location)
	for beacon in a.beacons {
		distance := linalg.distance(here, earth.position(beacon.location))
		if distance > BEACON_DISTANCE { continue }
		frequency := fmt.tprintf("%.2f MHz", beacon.frequency / 1e6) if beacon.frequency > 2e6 else fmt.tprintf("%.0f kHz", beacon.frequency / 1e3)
		mu.label(ctx, fmt.tprintf("%s %s  %s, %.1f km", names[beacon.kind], beacon.code, frequency, distance / 1000))
	}
	if .SUBMIT in mu.button(ctx, "Back") { chosen = -1 }
}

// A PAPI alone doesn't count as lighting, as it is also used by day.
@(private="file")
is_lit :: proc(r: airports.Runway) -> bool {
	for row in r.lights { if row.kind == .Edge { return true } }
	return false
}

// The font has no accented glyphs.
@(private="file")
airport_title :: proc(airport: Airport_Entry) -> string {
	name := strings.to_upper(airport.search[:len(airport.code)], context.temp_allocator)
	return fmt.tprintf("%s %s", name, airports.plain(airport.name, context.temp_allocator))
}

// All words must match the code or the name. Exact code matches rank first.
@(private="file")
airports_search :: proc(a: ^Airports, text: string, results: []int) -> (count, total: int) {
	simple := airports.simplify(strings.trim_space(text), context.temp_allocator)
	words  := strings.fields(simple, context.temp_allocator)
	for round in 0..<2 {
		search: for entry, i in a.list {
			exact := len(entry.code) == len(simple) && strings.has_prefix(entry.search, simple) && simple != ""
			if exact != (round == 0) { continue }
			for word in words { if !strings.contains(entry.search, word) { continue search } }
			total += 1
			if count < len(results) {
				results[count] = i
				count += 1
			}
		}
	}
	return
}

// ---- Asset packs, F7

// Panel state. For pack modification, see pack_editor.odin.
Inspector :: struct {
	source:  int, // index into `Models.packs`
	id:      u32, // entry ID in that pack. 0 is none.
	version: f64, // LOD of the placed models, 0 is the most detailed
}

// Pack browser: the list of entries on the left, and the properties of the selection on the right.
models_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, models: ^Models, forests: ^Forest_Renderer, editor: ^Pack_Editor) {
	ctx := &ui.ctx
	inspector := &editor.inspector
	visible := mu.window(ctx, "Asset packs", {740, 40, 640, 640}, {.NO_CLOSE}) // scope-deferred: the window ends with this procedure
	if !visible { return }
	pack_editor_status(ctx, editor)
	mu.layout_row(ctx, {240, -1}, -1)
	mu.begin_panel(ctx, "list")
	for p, source in models.packs {
		mu.push_id(ctx, uintptr(source))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {-1})
		if .ACTIVE not_in mu.header(ctx, p.name, {.EXPANDED}) { continue }
		entry_list(ctx, p, source, .Model,    "Models",    inspector)
		entry_list(ctx, p, source, .Material, "Materials", inspector)
		entry_list(ctx, p, source, .Texture,  "Textures",  inspector)
		mu.layout_row(ctx, {-1})
		if .SUBMIT in mu.button(ctx, "Import model...") { pack_editor_start_adding(editor, p.name) }
	}
	mu.layout_row(ctx, {-1})
	if .SUBMIT in mu.button(ctx, "Import model into a new pack...") { pack_editor_start_adding(editor, "") }
	mu.end_panel(ctx)

	mu.begin_panel(ctx, "details")
	defer mu.end_panel(ctx)
	mu.layout_row(ctx, {-1})
	if inspector.id != 0 { editor.adding = false } // an entry was selected in the list
	if editor.adding {
		pack_editor_add_form(ui, editor, forests)
		return
	}
	if inspector.source >= len(models.packs) {
		mu.text(ctx, "No packs in data/packs. Import a model to create one.")
		return
	}
	p := &models.packs[inspector.source]
	index, found := p.by_id[inspector.id]
	if !found {
		mu.text(ctx, "No selection")
		return
	}
	entry := p.entries[index]
	mu.label(ctx, pack.text(p.pack, entry.name))
	switch entry.kind {
	case .Model:    model_details(ui, sim, ground, models, inspector)
	case .Material: material_details(ui, models, p, inspector)
	case .Texture:  texture_details(ui, models, p, inspector)
	}
	debug_ui.value(ui, "Data size", "%.1f kB compressed, %.1f kB raw", f64(entry.stored_size) / 1000, f64(entry.size) / 1000)
	mu.label(ctx, "Attribution")
	mu.text(ctx, pack.text(p.pack, entry.notice))
	pack_editor_change_form(ui, editor, forests, p^, entry)
}

@(private="file")
entry_list :: proc(ctx: ^mu.Context, p: Loaded_Pack, source: int, kind: pack.Kind, title: string, inspector: ^Inspector) {
	count := 0
	for e in p.entries { if e.kind == kind { count += 1 } }
	if count == 0 { return }
	mu.layout_row(ctx, {-1})
	if .ACTIVE in mu.begin_treenode(ctx, fmt.tprintf("%s: %d", title, count), {.EXPANDED} if kind != .Texture else {}) {
		mu.layout_row(ctx, {-1})
		for e in p.entries { if e.kind == kind { entry_button(ctx, p, source, e.id, inspector) } }
		mu.end_treenode(ctx)
	}
}

// Selects the entry.
@(private="file")
entry_button :: proc(ctx: ^mu.Context, p: Loaded_Pack, source: int, id: u32, inspector: ^Inspector) {
	mu.push_id(ctx, uintptr(id))
	defer mu.pop_id(ctx)
	chosen := inspector.source == source && inspector.id == id
	color  := ctx.style.colors[.BUTTON]
	if chosen { ctx.style.colors[.BUTTON] = ctx.style.colors[.BUTTON_FOCUS] }
	name := "(missing)"
	if index, found := p.by_id[id]; found { name = pack.text(p.pack, p.entries[index].name) }
	if .SUBMIT in mu.button(ctx, name, opt = {}) { inspector.source, inspector.id = source, id }
	ctx.style.colors[.BUTTON] = color
}

// Shows the load error, if there is one.
@(private="file")
loaded_or_label :: proc(ctx: ^mu.Context, state: Load_State) -> (ready: bool) {
	if state != .Ready { mu.label(ctx, "Failed to load, see the log" if state == .Failed else "Loading...") }
	return state == .Ready
}

@(private="file")
model_details :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, models: ^Models, inspector: ^Inspector) {
	// Places `count` models in a row in front of the aircraft, or of the camera without one, starting at the index `first`.
	place :: proc(models: ^Models, sim: ^Simulation, ground: ^Ground, first, count: int) {
		AWAY    :: 35.0 // m
		SPACING :: 13.0
		nose    := flight.nose(sim.current)
		right   := flight.to_world(sim.current, {1, 0, 0})
		clear(&models.placed)
		for i in 0..<count {
			position := sim.current.position + nose * AWAY + right * SPACING * (f64(i) - f64(count - 1) / 2)
			at := earth.location(position)
			at.height = ground_height(ground, position)
			append(&models.placed, Placed_Model{model = first + i, position = earth.position(at)})
		}
	}

	ctx   := &ui.ctx
	index, found := models_find(models, models.packs[inspector.source].name, inspector.id)
	if !found || !loaded_or_label(ctx, model_use(models, index)) { return }
	model := models.list[index]
	debug_ui.value(ui, "Size", "%.1f x %.1f x %.1f m", model.size.x, model.size.y, model.size.z)
	for v, i in model.versions {
		count := 0
		for part in model.parts[v.first_part:][:v.part_count] { count += int(part.index_count) / 3 }
		debug_ui.value(ui, fmt.tprintf("LOD %d", i), "%d triangles", count)
	}

	if model.cluster_count > 0 { debug_ui.value(ui, "Clusters", "%d, with continuous LOD", model.cluster_count) }

	mu.label(ctx, "Materials")
	p := models.packs[model.source]
	for part, i in (version_parts(model, 0) if len(model.versions) > 0 else model.parts) {
		mu.push_id(ctx, uintptr(i))
		entry_button(ctx, p, model.source, part.material, inspector)
		mu.pop_id(ctx)
	}

	mu.label(ctx, "Place in front")
	mu.layout_row(ctx, {110, 110, -1})
	if .SUBMIT in mu.button(ctx, "Selected")   { place(models, sim, ground, index, 1) }
	if .SUBMIT in mu.button(ctx, "Entire pack") {
		first, count := -1, 0
		for m, i in models.list {
			if m.source != inspector.source { continue }
			if first < 0 { first = i }
			count += 1
		}
		place(models, sim, ground, first, count)
	}
	if .SUBMIT in mu.button(ctx, "Clear")      { clear(&models.placed) }
	debug_ui.slider(ui, "LOD", &inspector.version, 0, 2, "%.0f")
}

@(private="file")
material_details :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, inspector: ^Inspector) {
	ctx := &ui.ctx
	material, err := pack.read_material(p.pack, inspector.id)
	if err != nil {
		mu.label(ctx, fmt.tprintf("Failed to load: %v", err))
		return
	}
	mu.layout_row(ctx, {180, 180}, 180)
	texture_image(ui, models, p, material.color, material.surface != .Opaque)
	if material.normal != 0 { texture_image(ui, models, p, material.normal, false) }
	if material.orm != 0 { texture_image(ui, models, p, material.orm, false) }
	mu.layout_row(ctx, {-1})
	entry_button(ctx, p^, inspector.source, material.color, inspector)
	if material.normal != 0 { entry_button(ctx, p^, inspector.source, material.normal, inspector) }
	if material.orm != 0 { entry_button(ctx, p^, inspector.source, material.orm, inspector) }
	debug_ui.value(ui, "Average albedo", "%.2f, %.2f, %.2f", material.average.r, material.average.g, material.average.b)
	debug_ui.value(ui, "Surface", "%v", material.surface)
	if material.surface != .Foliage {
		debug_ui.value(ui, "Average occlusion, roughness, metalness", "%.2f, %.2f, %.2f", material.average_orm.r, material.average_orm.g, material.average_orm.b)
	}
	if material.cut > 0 { debug_ui.value(ui, "Alpha cutoff", "%.2f", material.cut) }
	if material.repeats > 0 {
		debug_ui.value(ui, "Tiling", "%.1f m, up to %.0f m at a distance", UNIT_SIZE / material.repeats, UNIT_SIZE / material.repeats * power_of_4(material.largest))
	}
	power_of_4 :: proc(n: f32) -> f32 { return f32(uint(1) << uint(2 * n)) }
}

@(private="file") UNIT_SIZE :: 19.09 // m, see `repeats` in pack.odin

@(private="file")
texture_details :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, inspector: ^Inspector) {
	ctx := &ui.ctx
	mu.layout_row(ctx, {-1}, 360)
	texture_image(ui, models, p, inspector.id, false)
	mu.layout_row(ctx, {-1})
	if t := models.textures[p.textures[inspector.id]]; t.state == .Ready {
		debug_ui.value(ui, "Size", "%d x %d px, %d mip levels", t.content.width, t.content.height, t.content.mipmaps)
		debug_ui.value(ui, "Format", "%v", t.content.format)
	}
	mu.label(ctx, "Referenced by")
	for e in p.entries {
		if e.kind != .Material { continue }
		material, err := pack.read_material(p.pack, e.id)
		if err == nil && (material.color == inspector.id || material.normal == inspector.id || material.orm == inspector.id) { entry_button(ctx, p^, inspector.source, e.id, inspector) }
	}
}

@(private="file")
texture_image :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, id: u32, transparent: bool) {
	index, found := p.textures[id]
	if !loaded_or_label(&ui.ctx, texture_use(models, index) if found else .Failed) { return }
	t := models.textures[index]
	debug_ui.image(ui, t.index, {int(t.content.width), int(t.content.height)}, transparent)
}
