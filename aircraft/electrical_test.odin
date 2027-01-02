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
	read :: proc(text: string) -> (electrical.Circuit, Powers, string) {
		_ = os.write_entire_file(FOLDER + "/electrical.lua", text)
		return electrical_read(FOLDER, "electrical.lua", {list = {{name = "door"}, {name = "lights"}, {name = "tie"}}}, context.temp_allocator)
	}
	none, _, no_error := electrical_read(FOLDER, "", {})
	testing.expect_value(t, no_error, "")
	testing.expect_value(t, len(none.buses), 0)

	c, powers, error := read(`return {
		buses = { "main", "essential" },
		switches = { lights = { control = "lights" }, relay = { load = "lights" }, tie = { control = "tie", opens = true }, fuse = { amps = 5 } },
		sources = { supply = { bus = "main", volts = 28 } },
		batteries = { main = { bus = "main", volts = 24, capacity = 13.6, through = { "lights" } }, backup = { bus = "main", volts = 24, capacity = 7.2, charge = 0.5 } },
		alternators = { main = { bus = "main", volts = 28, amps = 70, rpm = 500 } },
		links = { tie = { buses = { "main", "essential" }, through = { "tie" } } },
		loads = { lights = { bus = "essential", watts = 20, through = { "lights", "tie" } } },
		powers = { starter = "lights", engine = { { "lights" } } },
	}`)
	testing.expect_value(t, error, "")
	if error != "" { return }
	testing.expect_value(t, c.switches[0], electrical.Switch{name = "fuse", control = -1, from = 0.5, amps = 5}) // in alphabetical order
	testing.expect_value(t, c.switches[1], electrical.Switch{name = "lights", control = 1, from = 0.5})
	testing.expect_value(t, c.switches[2], electrical.Switch{name = "relay", control = -1, from = 0.5, relay = 0})
	testing.expect_value(t, c.switches[3], electrical.Switch{name = "tie", control = 2, from = 0.5, opens = true})
	if !testing.expect_value(t, len(c.sources), 4) { return }
	testing.expect_value(t, c.sources[0].volts, 28)
	testing.expect_value(t, c.sources[1].charge, 0.5)
	testing.expect_value(t, c.sources[2].kind, electrical.Source_Kind.Battery)
	testing.expect_value(t, c.sources[2].charge, 1)
	testing.expect_value(t, c.sources[3].rpm, 500)
	testing.expect_value(t, c.links[0].buses, [2]int{0, 1})
	testing.expect_value(t, c.loads[0].bus, 1)
	if testing.expect_value(t, len(c.loads[0].through), 2) { testing.expect_value(t, c.loads[0].through[1], 3) }
	testing.expect_value(t, powers.flaps, -1)
	testing.expect_value(t, powers.starter, 0)
	if testing.expect_value(t, len(powers.engine), 1) { testing.expect_value(t, powers.engine[0][0], 0) }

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
		{START + "switches = { s = {} } }", "switches.s needs a control, a load"},
		{START + "switches = { s = { load = 'x' } } }", "switches.s.load has x, which is not in loads"},
		{START + "switches = { s = { load = 'x', control = 'door' } } }", "switches.s.load can't be combined"},
		{START + "powers = { flaps = 'x' } }", "powers.flaps has x, which is not in loads"},
		{START + "powers = { engine = { { 'x' } } } }", "powers.engine needs a starter"},
		{START + "switches = { s = { amps = 5, opens = true } } }", "switches.s.opens is only for"},
		{START + "batteries = { b = { bus = 'main', volts = 24 } } }", "batteries.b.capacity is missing"},
		{START + "alternators = { a = { bus = 'main', volts = 28, amps = 70 } } }", "alternators.a.rpm is missing"},
	}) {
		_, _, error = read(c[0])
		testing.expectf(t, strings.contains(error, c[1]), "got error %q, expected %q", error, c[1])
	}
}
