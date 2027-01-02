package aircraft

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "../flight"

@(private="file") FAR :: 100.0 // m, largest coordinate

/*
Reads the airframe, mass and engine of a variant, as a design for the flight model. Without an engine, or with
one that has no propeller, it is a glider.

Names in the design are allocated with `allocator`, and so is `error`.
*/
design_read :: proc(plane: Aircraft, variant: Variant, allocator := context.allocator) -> (design: flight.Design, error: string) {
	for part in ([]Part{.Airframe, .Mass}) {
		if variant.files[part] == "" { return design, fmt.aprintf("%s: %s is missing, it is required for the physics", ENTRY, PART_NAMES[part], allocator = allocator) }
	}
	design.name = strings.clone(variant.name, allocator)
	if error = airframe_read(plane.folder, variant.files[.Airframe], &design, allocator); error == "" {
		error = mass_read(plane.folder, variant.files[.Mass], &design, allocator)
	}
	if engine := variant.files[.Engine]; error == "" && engine != "" { error = engine_read(plane.folder, engine, &design, allocator) }
	if error == "" { error = design_check(design, variant) }
	return design, strings.clone(error, allocator)
}

@(private="file")
airframe_read :: proc(folder, file: string, design: ^flight.Design, allocator := context.allocator) -> (error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)

	design.flaps_time = 5
	fields(&r, {
		{name = "wings", to = Table{}},
		{name = "fuselage", to = Table{}},
		{name = "wheels", to = Table{}},
		{name = "full_control_speed", to = &design.full_control_speed, high = 1000, optional = true},
		{name = "flaps_time", to = &design.flaps_time, low = 0.1, high = 120, optional = true},
	})

	if enter(&r, "wings") {
		list := names(&r, flight.MAX_WINGS)
		// The main wing must be the first, regardless of its name.
		has_main := false
		for name, i in list {
			if name != "main" { continue }
			copy(list[1:i + 1], list[:i])
			list[0]  = name
			has_main = true
			break
		}
		if !has_main { fail(&r, "main", "is missing") }
		strips := 0
		for name in list {
			if !enter(&r, name) { break }
			wing := &design.wings[design.wing_count]
			wing_read(&r, wing, allocator)
			if name == "main" && !wing.mirrored { fail(&r, "mirrored", "must be true, as the main wing has two sides") }
			// A gap would make them two wings, with vortices at their inner ends, which make the tail ineffective.
			if name == "main" && wing.position.x != 0 { fail(&r, "root.position", "must have x = 0, as the wing continues through the fuselage") }
			wing.name = strings.clone(name, allocator)
			design.wing_count += 1
			strips += wing.strips * (2 if wing.mirrored else 1)
			leave(&r)
		}
		if strips > flight.MAX_STRIPS { fail(&r, "", "are too many for the flight model") }
		leave(&r)
	}
	if enter(&r, "fuselage") {
		fuselage_read(&r, &design.body)
		leave(&r)
	}
	if enter(&r, "wheels") {
		wheels := 0
		for name in names(&r, flight.MAX_WHEELS) {
			if !enter(&r, name) { break }
			wheel := &design.wheels[design.wheel_count]
			fields(&r, {
				{name = "position", to = &wheel.position, low = -FAR, high = FAR},
				{name = "radius", to = &wheel.radius, low = 0.02, high = 3},
				{name = "travel", to = &wheel.travel, low = 0.02, high = 3},
				{name = "steering", to = Angle(&wheel.steering), high = 90, optional = true},
				{name = "caster", to = Angle(&wheel.caster), high = 90, optional = true},
				{name = "brake", to = &wheel.brake, optional = true},
				{name = "mirrored", to = &wheel.mirrored, optional = true},
			})
			if wheel.mirrored && wheel.position.x <= 0 { fail(&r, "position", "must be on the right side, as the wheel is mirrored") }
			if wheel.caster > 0 && wheel.steering > 0 { fail(&r, "caster", "must not be set together with steering, as the wheel would turn freely") }
			wheel.name = strings.clone(name, allocator)
			design.wheel_count += 1
			wheels += 2 if wheel.mirrored else 1
			leave(&r)
		}
		if wheels < 3 || wheels > flight.MAX_WHEELS { fail(&r, "", "must be from 3 to %d, including mirrored ones", flight.MAX_WHEELS) }
		leave(&r)
	}
	return r.error
}

/*
In Lua, a wing is defined by its leading edge and chord at the root and the tip, which can be measured on a model. The flight model instead needs the
quarter-chord line, as a length with angles.
*/
@(private="file")
wing_read :: proc(r: ^Reader, wing: ^flight.Wing, allocator := context.allocator) {
	fields(r, {{name = "root", to = Table{}}, {name = "tip", to = Table{}}, {name = "profile", to = Table{}}, {name = "surfaces", to = Table{}}, {name = "mirrored", to = &wing.mirrored, optional = true}})

	edges: [2][3]f64
	chords, angles: [2]f64
	for name, i in ([2]string{"root", "tip"}) {
		if !enter(r, name) { return }
		fields(r, {
			{name = "position", to = &edges[i], low = -FAR, high = FAR},
			{name = "chord", to = &chords[i], low = 0.02, high = 50},
			{name = "incidence", to = Angle(&angles[i]), low = -45, high = 45, optional = true},
		})
		if wing.mirrored && edges[i].x < 0 { fail(r, "position", "must be on the right side, as the wing is mirrored") }
		leave(r)
	}
	if r.error != "" { return }
	across := edges[1] - edges[0]
	if math.hypot(across.x, across.z) < 0.05 {
		fail(r, "tip", "must be at least 0.05 m away from the root, to the side or up")
		return
	}
	if wing.mirrored && edges[0].x == 0 && edges[1].x == 0 {
		fail(r, "mirrored", "must not be set for a wing in the center")
		return
	}
	// Its lift would point down.
	if across.x < -abs(across.z) {
		fail(r, "tip", "must not be on the left of the root. For a left side, describe the right one, with mirrored = true")
		return
	}
	wing.dihedral = math.atan2(across.z, across.x)
	wing.root_angle, wing.tip_angle = angles[0], angles[1]
	wing.root_chord, wing.tip_chord = chords[0], chords[1]
	quarters: [2][3]f64
	for &quarter, i in quarters { quarter = edges[i] - flight.wing_axes(wing^, f64(i), 1).forward * chords[i] / 4 }
	across        = quarters[1] - quarters[0]
	wing.position = quarters[0]
	if edges[0].x == 0 { wing.position.x = 0 } // incidence and dihedral together move it by less than 1 mm, which would be a gap
	wing.length   = math.hypot(across.x, across.z)
	wing.dihedral = math.atan2(across.z, across.x)
	wing.sweep    = math.atan(-across.y / wing.length)
	wing.strips   = clamp(int(math.ceil(wing.length * 2.2)), 4, 12)

	if enter(r, "profile") {
		p := &wing.profile
		p.lift_slope, p.lift_drag = 6, 0.006
		fields(r, {
			{name = "max_lift", to = &p.max_lift, low = 0.1, high = 5},
			{name = "drag", to = &p.drag, low = 0.001, high = 1},
			{name = "zero_lift_angle", to = Angle(&p.zero_lift_angle), low = -20, high = 20, optional = true},
			{name = "lift_slope", to = &p.lift_slope, low = 1, high = 7, optional = true},
			{name = "lift_drag", to = &p.lift_drag, high = 1, optional = true},
			{name = "pitching_moment", to = &p.pitching_moment, low = -1, high = 1, optional = true},
		})
		leave(r)
	}
	if enter(r, "surfaces", optional = true) {
		for name, i in names(r, flight.MAX_SURFACES) {
			if !enter(r, name) { break }
			s := &wing.surfaces[i]
			s.name = strings.clone(name, allocator)
			fields(r, {
				{name = "from", to = &s.from, high = 1},
				{name = "to", to = &s.to, high = 1},
				{name = "chord", to = &s.chord, low = 0.02, high = 1},
				{name = "up", to = Angle(&s.up), high = 90, optional = true},
				{name = "down", to = Angle(&s.down), high = 90, optional = true},
				{name = "slotted", to = &s.slotted, optional = true},
				{name = "inputs", to = Table{}},
			})
			if enter(r, "inputs") {
				n := &s.inputs
				fields(r, {
					{name = "pitch", to = &n.pitch, low = -1, high = 1, optional = true},
					{name = "roll", to = &n.roll, low = -1, high = 1, optional = true},
					{name = "yaw", to = &n.yaw, low = -1, high = 1, optional = true},
					{name = "flaps", to = &n.flaps, low = -1, high = 1, optional = true},
				})
				if n^ == {} { fail(r, "", "is empty, it needs at least one of pitch, roll, yaw and flaps") }
				leave(r)
			}
			if s.to <= s.from { fail(r, "to", "must be greater than from") }
			leave(r)
		}
		leave(r)
	}
}

@(private="file")
fuselage_read :: proc(r: ^Reader, body: ^flight.Body) {
	center := [3]f64{}
	fields(r, {
		{name = "drag_area", to = &body.drag_area, low = 0.001, high = 1000},
		{name = "drag_center", to = &center, low = -FAR, high = FAR, optional = true},
		{name = "sections", to = Table{}},
	})
	if !enter(r, "sections") { return }
	defer leave(r)
	body.section_count = count(r)
	if body.section_count < 2 || body.section_count > flight.MAX_BODY_SECTIONS {
		fail(r, "", "must be a list of 2 to %d sections", flight.MAX_BODY_SECTIONS)
		return
	}
	for &s, i in body.sections[:body.section_count] {
		if !enter_element(r, i + 1) { return }
		s.roundness = 2
		fields(r, {
			{name = "y", to = &s.y, low = -FAR, high = FAR},
			{name = "bottom", to = &s.bottom, low = -FAR, high = FAR},
			{name = "top", to = &s.top, low = -FAR, high = FAR},
			{name = "width", to = &s.width, low = 0.01, high = FAR},
			{name = "roundness", to = &s.roundness, low = 1, high = 20, optional = true},
		})
		if s.top <= s.bottom { fail(r, "top", "must be higher than bottom") }
		if i > 0 && s.y >= body.sections[i - 1].y { fail(r, "y", "must be less than that of the section before, as they are sorted from front to back") }
		leave(r)
	}
	if center == 0 { // by default, the center of the side view
		total: f64
		for i in 1..<body.section_count {
			a, b := body.sections[i - 1], body.sections[i]
			area := (a.y - b.y) * (a.top - a.bottom + b.top - b.bottom) / 2
			center += area * [3]f64{0, (a.y + b.y) / 2, (a.top + a.bottom + b.top + b.bottom) / 4}
			total  += area
		}
		center /= max(total, 1e-6)
	}
	body.position = center
}

@(private="file")
mass_read :: proc(folder, file: string, design: ^flight.Design, allocator := context.allocator) -> (error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {{name = "masses", to = Table{}}})
	if enter(&r, "masses") {
		for name in names(&r, flight.MAX_MASSES - 1) {
			if !enter(&r, name) { break }
			m := &design.masses[design.mass_count]
			fields(&r, mass_fields(m))
			m.name = strings.clone(name, allocator)
			design.mass_count += 1
			leave(&r)
		}
		if design.mass_count == 0 { fail(&r, "", "is empty") }
		leave(&r)
	}
	return r.error
}

@(private="file")
mass_fields :: proc(m: ^flight.Mass) -> []Field {
	return slice.clone([]Field{
		{name = "mass", to = &m.mass, low = 0.1, high = 1e6},
		{name = "position", to = &m.position, low = -FAR, high = FAR},
		{name = "size", to = &m.size, low = 0.01, high = FAR},
	}, context.temp_allocator)
}

// The engine has its own mass, so that it can be replaced as a whole.
@(private="file")
engine_read :: proc(folder, file: string, design: ^flight.Design, allocator := context.allocator) -> (error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	m := &design.masses[design.mass_count] // `mass_read` leaves one
	e := &design.engine
	p := &e.propeller
	all := make([dynamic]Field, context.temp_allocator)
	append(&all, ..mass_fields(m))
	append(&all, ..[]Field{
		{name = "max_power", to = &e.max_power, low = 1, high = 1e8, optional = true},
		{name = "max_speed", to = &e.max_speed, low = 10, high = 20_000, optional = true},
		{name = "idle_speed", to = &e.idle_speed, low = 10, high = 10_000, optional = true},
		{name = "cruise_speed", to = &design.cruise_speed, low = 5, high = 400, optional = true},
		{name = "propeller", to = Table{}},
	})
	fields(&r, all[:])
	m.name = strings.clone("engine", allocator)
	if enter(&r, "propeller", optional = true) {
		blades: f64
		fields(&r, {
			{name = "position", to = &e.position, low = -FAR, high = FAR},
			{name = "blades", to = &blades, low = 1, high = 12},
			{name = "radius", to = &p.radius, low = 0.1, high = 10},
			{name = "pitch", to = &p.pitch, low = 0.05, high = 20},
			{name = "blade_chord", to = &p.blade_chord, low = 0.01, high = 2},
			{name = "inertia", to = &p.inertia, low = 0.001, high = 1e4},
		})
		if blades != math.floor(blades) { fail(&r, "blades", "must be a whole number") }
		p.blades = int(blades)
		leave(&r)
		if e.max_power == 0 { fail(&r, "max_power", "is missing, it is required with a propeller") }
		if e.max_speed == 0 { fail(&r, "max_speed", "is missing, it is required with a propeller") }
	}
	if e.idle_speed > 0.6 * e.max_speed { fail(&r, "idle_speed", "must be at most 60%% of max_speed") }
	e.max_speed  *= math.TAU / 60 // from rpm
	e.idle_speed *= math.TAU / 60
	for other in design.masses[:design.mass_count] {
		if other.name == m.name { fail(&r, "mass", "is also in the masses, as %s. Remove it there", other.name) }
	}
	design.mass_count += 1
	return r.error
}

// Whether it can stand on its wheels. Otherwise it would crash and restart forever.
@(private="file")
design_check :: proc(design: flight.Design, variant: Variant) -> (error: string) {
	model := new(flight.Model, context.temp_allocator)
	model^ = flight.model_make(design)
	weight := model.mass * flight.GRAVITY
	for w in model.wheels[:model.wheel_count] {
		// The flight model assumes at least 5 %, also for a wheel that would lift off.
		if w.share < 0.0501 * weight {
			return fmt.tprintf("%s: it would tip over, as %s carries less than 5%% of the weight. The center of mass is at y = %.2f, z = %.2f",
				variant.files[.Mass], w.name, model.center.y, model.center.z)
		}
	}
	height := flight.standing_height(model)
	lowest := math.INF_F64
	for corner in model.corners[:model.corner_count] { lowest = min(lowest, height + corner.z) }
	if lowest <= 0 {
		return fmt.tprintf("%s: the fuselage or a wing would be %.2f m below the ground when it stands on its wheels", variant.files[.Airframe], -lowest)
	}
	if p := model.engine.propeller; p.blades > 0 && height + model.engine.position.z - p.radius <= 0 {
		return fmt.tprintf("%s: the propeller would be %.2f m below the ground when the aircraft stands on its wheels", variant.files[.Engine], p.radius - height - model.engine.position.z)
	}
	return ""
}
