package aircraft

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

@(private="file")
read :: proc(text: string, folder := "") -> (aircraft: Aircraft, error: string) {
	aircraft.folder = folder
	error = entry_read(&aircraft, transmute([]u8)text, context.temp_allocator)
	return
}

@(private="file")
fails :: proc(t: ^testing.T, text, expected: string, loc := #caller_location) {
	_, error := read(text)
	testing.expectf(t, strings.contains(error, expected), "got error %q, expected %q", error, expected, loc = loc)
}

@(test)
variants_replace_shared_files :: proc(t: ^testing.T) {
	FOLDER :: "build/test_aircraft/plane"
	defer os.remove_all("build/test_aircraft")
	os.make_directory_all(FOLDER + "/b")
	for file in ([]string{"mass.lua", "engine.lua", "b/engine.lua"}) { _ = os.write_entire_file(fmt.tprintf("%s/%s", FOLDER, file), "") }
	_ = os.write_entire_file(FOLDER + "/" + ENTRY, `
		local engine = "engine.lua"
		return {
			api = 1, name = "Plane", mass = "mass.lua", engine = engine,
			variants = {
				b = { name = "Plane B", engine = "b/" .. engine },
				a = { name = "Plane A" },
			},
		}`)
	plane, error := aircraft_read(FOLDER, context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect_value(t, plane.id, "plane")
	testing.expect_value(t, plane.name, "Plane")
	if !testing.expect_value(t, len(plane.variants), 2) { return }
	a, b := plane.variants[0], plane.variants[1]
	testing.expect_value(t, a.name, "Plane A")
	testing.expect_value(t, a.files[.Engine], "engine.lua")
	testing.expect_value(t, b.id, "b")
	testing.expect_value(t, b.files[.Engine], "b/engine.lua")
	testing.expect_value(t, b.files[.Mass], "mass.lua")
	testing.expect_value(t, b.files[.Interior], "")
}

@(test)
errors_name_the_problem :: proc(t: ^testing.T) {
	fails(t, "", "must return a table")
	fails(t, "return {\n\tapi = = 1\n}", "aircraft.lua:2:")
	fails(t, "\n\nreturn { api = missing.field }", "aircraft.lua:3:")
	fails(t, "error({})", "error without a message")
	fails(t, "return {}", "api must be")
	fails(t, "return { api = '1' }", "api must be")
	fails(t, "return { api = 99, something_new = 1 }", "api is 99")
	fails(t, "return { api = 1, variants = {} }", "name is missing")
	fails(t, "return { api = 1, name = 5 }", "name must be a text")
	fails(t, "return { api = 1, name = 'A' }", "variants must be a table")
	fails(t, "return { api = 1, name = 'A', variants = {} }", "variants is empty")
	fails(t, "return { api = 1, name = 'A', variants = { { name = 'B' } } }", "variants must have names")
	fails(t, "return { api = 1, name = 'A', variants = { b = {} } }", "variants.b.name is missing")
	fails(t, "return { api = 1, name = 'A', variants = { b = { name = 'B', engin = 'x.lua' } } }", "variants.b.engin is not a known field")
	fails(t, "return { api = 1, name = 'A', variants = { b = { name = 'B', engine = 'none.lua' } } }", "variants.b.engine: none.lua not found")
	fails(t, "return { api = 1, name = 'A', engine = '../other/engine.lua' }", "inside the aircraft directory")
}

@(test)
paths_stay_inside :: proc(t: ^testing.T) {
	for path in ([]string{"a.lua", "ng/a.lua", "a..b.lua"}) { testing.expect(t, path_allowed(path, ".lua"), path) }
	for path in ([]string{"", "a.txt", "/a.lua", "../a.lua", "a/../b.lua", "./a.lua", "a//b.lua", "C:/a.lua", "a\\b.lua", "a\x00.lua"}) {
		testing.expect(t, !path_allowed(path, ".lua"), path)
	}
}

@(test)
scripts_are_confined :: proc(t: ^testing.T) {
	// None of these exist.
	fails(t, `for _, name in ipairs { "io", "os", "debug", "package", "require", "coroutine", "load", "loadfile", "dofile", "setmetatable", "collectgarbage" } do
		if _G[name] then error("has " .. name) end
	end
	if string.dump then error("has string.dump") end
	error("confined")`, "confined")
	fails(t, "\x1bLua", "binary chunk")
	fails(t, "local a = 1\nwhile true do end", "aircraft.lua:2: the script takes too long")
	// Catching the error must not help.
	fails(t, "while true do pcall(function() while true do end end) end", "takes too long")
	fails(t, "return ('x'):rep(1000000000)", "not enough memory")
	fails(t, "local t = {} for i = 1, 1e9 do t[i] = ('x'):rep(100000) .. i end", "not enough memory")
}

@(test)
exterior_has_a_model :: proc(t: ^testing.T) {
	FOLDER :: "build/test_exterior"
	defer os.remove_all(FOLDER)
	os.make_directory_all(FOLDER)
	_ = os.write_entire_file(FOLDER + "/a.glb", "")
	read :: proc(text: string) -> (Exterior, string) {
		_ = os.write_entire_file(FOLDER + "/exterior.lua", text)
		return exterior_read(FOLDER, "exterior.lua", context.temp_allocator)
	}
	exterior, error := read("return { model = 'a.glb' }")
	testing.expect_value(t, error, "")
	testing.expect_value(t, exterior.model, "a.glb")
	exterior, error = read("return { model = 'a.glb', moving = { tip = { surface = 'aileron', axis = '-x', side = 'left' } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) {
		testing.expect_value(t, exterior.moving[0], Moving_Part{object = "tip", with = .Surface, name = "aileron", side = -1, axis = {-1, 0, 0}})
	}
	exterior, error = read("return { model = 'a.glb', moving = { fork = { steering = 'nose', axis = 'z' } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) { testing.expect_value(t, exterior.moving[0], Moving_Part{object = "fork", with = .Steering, name = "nose", axis = {0, 0, 1}}) }
	exterior, error = read("return { model = 'a.glb', moving = { blades = { propeller = true, axis = 'y', blurred = true } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) { testing.expect_value(t, exterior.moving[0], Moving_Part{object = "blades", with = .Propeller, axis = {0, 1, 0}, blurred = true}) }
	exterior, error = read("return { model = 'a.glb', lights = { tail = { load = 'position', position = { 0, -5, 1 }, color = 'white', candela = 20, sector = { 90, 270 } } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.lights), 1) { testing.expect_value(t, exterior.lights[0], Light{"tail", "position", {0, -5, 1}, .White, 20, {math.PI / 2, math.PI * 1.5}, nil, {}}) }
	exterior, error = read("return { model = 'a.glb', lights = { l = { load = 'x', position = { 0, 0, 0 }, color = 'white', candela = 9, beam = { width = 90, height = 180 / 4, down = 45 }, flash = { rate = 45, duration = 0.25 } } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.lights), 1) {
		testing.expect_value(t, exterior.lights[0].beam, Beam{math.PI / 2, math.PI / 4, 0, math.PI / 4})
		testing.expect_value(t, exterior.lights[0].flash, Flash{45, 0.25})
	}
	exterior, error = read("return { model = 'a.glb', moving = { button = { control = 'breaker', axis = '-y', slide = 0.004 } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) { testing.expect_value(t, exterior.moving[0].slide, 0.004) }
	exterior, error = read("return { model = 'a.glb', moving = { door = { control = 'door', axis = 'y', angle = 180 } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) { testing.expect_value(t, exterior.moving[0], Moving_Part{object = "door", with = .Control, name = "door", axis = {0, 1, 0}, angle = math.PI}) }
	exterior, error = read("return { model = 'a.glb', moving = { needle = { instrument = 'airspeed', axis = '-z', dial = { { 0, 0 }, { 40, 20 }, { 200, 340 } } } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(exterior.moving), 1) {
		dial := exterior.moving[0].dial
		for c in ([][2]f64{{-5, 0}, {0, 0}, {20, 10}, {40, 20}, {120, 180}, {200, 340}, {300, 340}}) { testing.expectf(t, abs(math.to_degrees(dial_angle(dial, c[0])) - c[1]) < 1e-6, "%v", c) }
	}
	for c in ([][2]string{
		{"return { model = 'a.glb', moving = { n = { instrument = 'airspeed', axis = 'z' } } }", "moving.n.dial is missing"},
		{"return { model = 'a.glb', moving = { n = { instrument = 'fuel', axis = 'z', dial = { { 0, 0 }, { 1, 1 } } } } }", "moving.n.instrument must be airspeed"},
		{"return { model = 'a.glb', moving = { n = { instrument = 'airspeed', axis = 'z', dial = { { 0, 0 }, { 0, 1 } } } } }", "moving.n.dial.2.1 must be larger"},
		{"return { model = 'a.glb', moving = { n = { control = 'door', angle = 5, axis = 'z', dial = { { 0, 0 }, { 1, 1 } } } } }", "moving.n.dial is only"},
		{"return { model = 'a.glb', moving = { door = { control = 'door', axis = 'y' } } }", "moving.door.angle is missing"},
		{"return { model = 'a.glb', moving = { fin = { surface = 'rudder', axis = 'z', angle = 5 } } }", "moving.fin.angle is only"},
		{"", "exterior.lua: must return a table"},
		{"return { model = 'a.glb', lights = { a = { load = 'b', position = { 0, 0, 0 }, color = 'pink', candela = 5 } } }", "lights.a.color must be red, green or white"},
		{"return { model = 'a.glb', lights = { a = { load = 'b', position = { 0, 0, 0 }, color = 'red', candela = 5, sector = { 110, 0 } } } }", "lights.a.sector must be { from, to }"},
		{"return { model = 'a.glb', lights = { a = { load = 'b', position = { 0, 0, 0 }, color = 'red', candela = 5, sector = { 0, 9 }, beam = { width = 9, height = 9 } } } }", "lights.a.beam can't be combined"},
		{"return { model = 'a.glb', lights = { a = { load = 'b', position = { 0, 0, 0 }, color = 'red', candela = 5, flash = { rate = 60, duration = 1 } } } }", "lights.a.flash.duration must be shorter"},
		{"return {}", "model is missing"},
		{"return { model = 'b.glb' }", "model is b.glb, which was not found"},
		{"return { model = '../a.glb' }", "inside the aircraft directory"},
		{"return { model = 'a.glb', modle = 1 }", "modle is not a known field"},
		{"return { model = 1 }", "model must be a text"},
		{"return { model = 'a.glb', moving = { fin = { surface = 'rudder' } } }", "moving.fin.axis is missing"},
		{"return { model = 'a.glb', moving = { fin = { axis = 'z' } } }", "moving.fin must have one of surface, wheel"},
		{"return { model = 'a.glb', moving = { fin = { surface = 'rudder', wheel = 'nose', axis = 'z' } } }", "moving.fin must have one of surface, wheel"},
		{"return { model = 'a.glb', moving = { fin = { surface = 'rudder', axis = 'z', blurred = true } } }", "moving.fin.blurred is only"},
		{"return { model = 'a.glb', moving = { fin = { surface = 'rudder', axis = 'w' } } }", "moving.fin.axis must be"},
		{"return { model = 'a.glb', moving = { a = { surface = 'aileron', axis = 'x', side = 'up' } } }", "moving.a.side must be"},
	}) {
		_, error = read(c[0])
		testing.expectf(t, strings.contains(error, c[1]), "got error %q, expected %q", error, c[1])
	}
}

@(test)
reads_the_interior :: proc(t: ^testing.T) {
	FOLDER :: "build/test_interior"
	os.make_directory_all(FOLDER)
	defer os.remove_all(FOLDER)
	_ = os.write_entire_file(FOLDER + "/a.glb", "")
	read :: proc(text: string) -> (Interior, string) {
		_ = os.write_entire_file(FOLDER + "/interior.lua", text)
		return interior_read(FOLDER, "interior.lua", context.temp_allocator)
	}
	interior, error := read("return { eyes = { -0.3, 1, 0.5 } }")
	testing.expect_value(t, error, "")
	testing.expect_value(t, interior.eyes, [3]f64{-0.3, 1, 0.5})
	interior, error = read("return { eyes = { 0, 0, 0 }, model = 'a.glb', replaces = { 'seat', 'floor' }, moving = { key = { control = 'key', axis = 'z', angle = 90 } } }")
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(interior.moving), 1)
	interior, error = read("return { eyes = { 0, 0, 0 }, model = 'a.glb', lamps = { up = { load = 'flap_lights', color = 'green', flaps = 0 }, oil = { load = 'oil', color = 'red' } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(interior.lamps), 2) {
		testing.expect_value(t, interior.lamps[0], Lamp{"oil", "oil", .Red, nil})
		testing.expect_value(t, interior.lamps[1], Lamp{"up", "flap_lights", .Green, 0.0})
	}
	interior, error = read("return { eyes = { 0, 0, 0 }, model = 'a.glb', replaces = { 'seat', 'floor' } }")
	if testing.expect_value(t, len(interior.replaces), 2) { testing.expect_value(t, interior.replaces[1], "floor") }
	for c in ([][2]string{
		{"return {}", "eyes is missing"},
		{"return { eyes = { 0, 0, 0 }, model = 'b.glb' }", "model is b.glb, which was not found"},
		{"return { eyes = { 0, 0, 0 }, model = 'a.glb', replaces = { 1 } }", "replaces.1 must be a text"},
		{"return { eyes = { 0, 0, 0 }, model = 'a.glb', lamps = { up = { load = 'a', color = 'blue' } } }", "lamps.up.color must be red, green or white"},
		{"return { eyes = { 0, 0, 0 }, moving = { key = { control = 'key', axis = 'z', angle = 90 } } }", "moving needs a model"},
	}) {
		_, error = read(c[0])
		testing.expectf(t, strings.contains(error, c[1]), "got error %q, expected %q", error, c[1])
	}
}
