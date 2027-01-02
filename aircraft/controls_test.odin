package aircraft

import "core:os"
import "core:strings"
import "core:testing"

@(test)
reads_controls :: proc(t: ^testing.T) {
	FOLDER :: "build/test_controls"
	os.make_directory_all(FOLDER)
	defer os.remove_all(FOLDER)
	read :: proc(text: string) -> (Controls, string) {
		_ = os.write_entire_file(FOLDER + "/controls.lua", text)
		return controls_read(FOLDER, "controls.lua", context.temp_allocator)
	}
	controls, error := controls_read(FOLDER, "", context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(controls.flaps), 4)

	controls, error = read("return { flaps = { 0, 0.5, 1 }, controls = { heat = { kind = 'lever', start = 0.5 }, door = { time = 2, keys = 'L' } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(controls.flaps), 3) { testing.expect_value(t, controls.flaps[1], 0.5) }
	if testing.expect_value(t, len(controls.list), 2) {
		testing.expect_value(t, controls.list[0], Control{name = "door", time = 2, keys = "L"})
		testing.expect_value(t, controls.list[1], Control{name = "heat", kind = .Lever, start = 0.5, running = 0.5})
	}
	controls, error = read("return { controls = { cap = {}, fire = { guard = 'cap' } } }")
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(controls.list), 2) { testing.expect_value(t, controls.list[1].guard, 0) }
	for c in ([][2]string{
		{"return { flaps = { 0 } }", "flaps must have at least two"},
		{"return { flaps = { 0, 1, 0.5 } }", "flaps must be in ascending order"},
		{"return { flaps = { 0, 20 } }", "flaps.2 must be a number from 0 to 1"},
		{"return { flaps = { 0, '1' } }", "flaps.2 must be a number"},
		{"return { controls = { ['my door'] = {} } }", "must only have letters"},
		{"return { controls = { door = { kind = 'knob' } } }", "controls.door.kind must be switch, button, lever or selector"},
		{"return { controls = { door = { guard = 'cap' } } }", "controls.door.guard is cap, but there is no other control"},
		{"return { controls = { pitch = {} } }", "needs another name"},
		{"return { controls = { door = { start = 0.5 } } }", "controls.door.start must be 0 or 1"},
		{"return { controls = { door = { running = 0.5 } } }", "controls.door.running must be 0 or 1"},
		{"return { controls = { door = { key = 'L' } } }", "controls.door.key is not a known field"},
	}) {
		_, error = read(c[0])
		testing.expectf(t, strings.contains(error, c[1]), "got error %q, expected %q", error, c[1])
	}
}
