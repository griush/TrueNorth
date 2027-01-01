package aircraft

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import "../flight"

@(private="file") FOLDER :: "build/test_design"

// A made-up aircraft.
@(private="file") AIRFRAME :: `
local symmetric = { max_lift = 1.4, drag = 0.0085 }
return {
	wings = {
		fin = {
			root = { position = { 0, -4, 0.2 }, chord = 1.2 },
			tip = { position = { 0, -4.6, 1.4 }, chord = 0.8 },
			profile = symmetric,
			surfaces = { rudder = { from = 0, to = 1, chord = 0.4, up = 25, down = 25 } },
		},
		main = {
			root = { position = { 0.5, 0.6, -0.2 }, chord = 1.4, incidence = 2 },
			tip = { position = { 5.5, 0.4, 0.1 }, chord = 1, incidence = 2 },
			profile = { max_lift = 1.5, drag = 0.008, zero_lift_angle = -3 },
			surfaces = {
				aileron = { from = 0.6, to = 1, chord = 0.25, up = 20, down = 15 },
				flaps = { from = 0, to = 0.6, chord = 0.3, down = 40, slotted = true },
			},
		},
	},
	fuselage = {
		drag_area = { 2.5, 0.3, 4 },
		sections = {
			{ y = 2.5, bottom = -0.3, top = 0.3, width = 0.8 },
			{ y = -4.5, bottom = -0.3, top = 0.3, width = 0.2, roundness = 3 },
		},
	},
	wheels = {
		nose = { position = { 0, 1.8, -0.8 }, radius = 0.2, travel = 0.2, steering = 30 },
		main = { position = { 1.2, -0.2, -0.8 }, radius = 0.2, travel = 0.2, brake = true },
	},
}`

@(private="file") MASS :: `return { masses = {
	rest = { mass = 800, position = { 0, 0, 0 }, size = { 5, 3, 0.5 } },
} }`

@(private="file") ENGINE :: `return { mass = 200, position = { 0, 2, 0 }, size = { 0.8, 0.8, 0.8 } }`

@(private="file")
read :: proc(folder, airframe, mass: string) -> (flight.Design, string) {
	os.make_directory_all(folder)
	defer os.remove_all(folder)
	_ = os.write_entire_file(fmt.tprintf("%s/airframe.lua", folder), airframe)
	_ = os.write_entire_file(fmt.tprintf("%s/mass.lua", folder), mass)
	_ = os.write_entire_file(fmt.tprintf("%s/engine.lua", folder), ENGINE)
	return design_read({folder = folder}, {name = "Plane", files = #partial {.Airframe = "airframe.lua", .Mass = "mass.lua", .Engine = "engine.lua"}}, context.temp_allocator)
}

@(test)
design_has_the_measured_edges :: proc(t: ^testing.T) {
	design, error := read(FOLDER + "_a", AIRFRAME, MASS)
	if !testing.expect_value(t, error, "") { return }
	testing.expect_value(t, design.wing_count, 2)
	wing, fin := design.wings[0], design.wings[1]
	testing.expect_value(t, wing.name, "main") // the first, although fin is before it in the alphabet
	testing.expect(t, wing.mirrored && !fin.mirrored)
	testing.expect(t, abs(fin.dihedral - math.PI / 2) < 1e-9)
	edge :: proc(wing: flight.Wing, t: f64) -> [3]f64 { // leading edge
		return flight.wing_point(wing, t, 1) + flight.wing_axes(wing, t, 1).forward * math.lerp(wing.root_chord, wing.tip_chord, t) / 4
	}
	for c in ([?]struct{at, expected: [3]f64}{
		{edge(wing, 0), {0.5, 0.6, -0.2}}, {edge(wing, 1), {5.5, 0.4, 0.1}},
		{edge(fin, 0), {0, -4, 0.2}}, {edge(fin, 1), {0, -4.6, 1.4}},
	}) { testing.expectf(t, linalg.distance(c.at, c.expected) < 1e-3, "edge at %v, expected %v", c.at, c.expected) }

	testing.expect_value(t, wing.surfaces[0].control, flight.Control.Aileron)
	testing.expect_value(t, wing.surfaces[1].control, flight.Control.Flaps)
	testing.expect(t, abs(wing.surfaces[1].down - math.to_radians(f64(40))) < 1e-9)
	testing.expect_value(t, design.wheels[1].name, "nose")
	testing.expect_value(t, design.wheels[1].mirrored, false)
	testing.expect(t, design.body.position.y < 2.5 && design.body.position.y > -4.5)

	model := new(flight.Model, context.temp_allocator)
	model^ = flight.model_make(design)
	testing.expect_value(t, model.mass, 1000)
	testing.expect(t, abs(model.center.y - 0.4) < 1e-9)
}

@(test)
design_errors_name_the_field :: proc(t: ^testing.T) {
	for c, i in ([?]struct{in_mass: bool, from, to, expected: string}{
		{false, "chord = 1.4,", "chrd = 1.4,", "airframe.lua: wings.main.root.chrd is not a known field"},
		{false, "chord = 1.4,", "", "airframe.lua: wings.main.root.chord is missing"},
		{false, "chord = 1.4,", "chord = '1.4',", "wings.main.root.chord must be a number"},
		{false, "chord = 1.4,", "chord = 0/0,", "wings.main.root.chord must be a number"},
		{false, "{ 0.5, 0.6, -0.2 }", "{ 0.5, 0.6 }", "wings.main.root.position must be { x, y, z }"},
		{false, "{ 5.5, 0.4, 0.1 }", "{ -5.5, 0.4, 0.1 }", "must be on the right side"},
		{false, "main = {\n\t\t\troot", "wing = {\n\t\t\troot", "wings.main is missing"},
		{false, "aileron", "airelon", "wings.main.surfaces.airelon is not a known surface"},
		{false, "y = -4.5", "y = 4.5", "fuselage.sections.2.y must be less"},
		{false, "slotted = true", "slotted = 1", "slotted must be true or false"},
		{false, "nose = {", "nose = 5, other = {", "wheels.nose must be a table"},
		{false, "-0.8 }, radius", "-0.1 }, radius", "below the ground"},
		{true,  "{ 0, 0, 0 }", "{ 0, -1, 0 }", "nose carries less than 5%"},
		{true,  "mass = 800,", "", "mass.lua: masses.rest.mass is missing"},
		{true,  "rest", "engine", "engine.lua: mass is also in the masses"},
		{true,  "return", "return return", "mass.lua:1:"},
	}) {
		a, _ := strings.replace_all(AIRFRAME, c.from, c.to, context.temp_allocator)
		m, _ := strings.replace_all(MASS, c.from, c.to, context.temp_allocator)
		testing.expectf(t, (m if c.in_mass else a) != (MASS if c.in_mass else AIRFRAME), "case %d changes nothing", i)
		_, error := read(FOLDER + "_b", AIRFRAME if c.in_mass else a, m if c.in_mass else MASS)
		testing.expectf(t, strings.contains(error, c.expected), "got error %q, expected %q", error, c.expected)
	}
}
