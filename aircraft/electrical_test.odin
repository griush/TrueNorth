package aircraft

import "core:os"
import "core:strings"
import "core:testing"
import "../electrical"

@(test)
reads_the_electrical_system :: proc(t: ^testing.T) {
	FOLDER :: "build/test_electrical"
	os.make_directory_all(FOLDER)
	defer os.remove_all(FOLDER)
	read :: proc(text: string) -> (electrical.Circuit, string) {
		_ = os.write_entire_file(FOLDER + "/electrical.lua", text)
		return electrical_read(FOLDER, "electrical.lua", {list = {{name = "door"}, {name = "lights"}, {name = "tie"}}}, context.temp_allocator)
	}
	none, no_error := electrical_read(FOLDER, "", {})
	testing.expect_value(t, no_error, "")
	testing.expect_value(t, len(none.buses), 0)

	c, error := read(`return {
		buses = { "main", "essential" },
		switches = { lights = { control = "lights" }, tie = { control = "tie" } },
		sources = { supply = { bus = "main", volts = 28 } },
		links = { tie = { buses = { "main", "essential" }, through = { "tie" } } },
		loads = { lights = { bus = "essential", watts = 20, through = { "lights", "tie" } } },
	}`)
	testing.expect_value(t, error, "")
	if error != "" { return }
	testing.expect_value(t, c.switches[0].control, 1)
	testing.expect_value(t, c.sources[0].volts, 28)
	testing.expect_value(t, c.links[0].buses, [2]int{0, 1})
	testing.expect_value(t, c.loads[0].bus, 1)
	if testing.expect_value(t, len(c.loads[0].through), 2) { testing.expect_value(t, c.loads[0].through[1], 1) }

	START :: `return { buses = { "main" }, sources = { supply = { bus = "main", volts = 28 } }, `
	for c in ([][2]string{
		{"return { sources = {} }", "buses is missing"},
		{"return { buses = {}, sources = {} }", "buses must be a list"},
		{"return { buses = { 'a', 'a' }, sources = {} }", "buses has a twice"},
		{"return { buses = { 'a' }, sources = { s = { bus = 'b', volts = 28 } } }", "sources.s.bus has the bus b, which is not in buses"},
		{"return { buses = { 'a' }, sources = { s = { bus = 'a', volts = 0 } } }", "sources.s.volts must be a number from 1"},
		{START + "switches = { s = { control = 'window' } } }", "switches.s.control is window, but the controls file has no"},
		{START + "loads = { l = { bus = 'main', watts = 5, through = { 'x' } } } }", "loads.l.through has the switch x, which is not in switches"},
		{START + "loads = { l = { bus = 'main' } } }", "loads.l.watts is missing"},
		{START + "links = { l = { buses = { 'main' } } } }", "links.l.buses must be a list of two"},
		{START + "links = { l = { buses = { 'main', 'main' } } } }", "links.l.buses must be two different"},
		{START + "battery = {} }", "battery is not a known field"},
	}) {
		_, error = read(c[0])
		testing.expectf(t, strings.contains(error, c[1]), "got error %q, expected %q", error, c[1])
	}
}
