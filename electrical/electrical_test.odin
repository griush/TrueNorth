package electrical

import "core:testing"

@(private="file")
near :: proc(t: ^testing.T, got, expected: Supply, loc := #caller_location) {
	testing.expectf(t, abs(got.volts - expected.volts) < 1e-9 && abs(got.amps - expected.amps) < 1e-9, "got %v, expected %v", got, expected, loc = loc)
}

@(test)
a_switch_powers_its_load :: proc(t: ^testing.T) {
	c := Circuit{
		buses    = {"main"},
		switches = {{"lights", 1}},
		sources  = {{name = "supply", bus = 0, volts = 28}},
		loads    = {{name = "lights", bus = 0, watts = 56, through = {0}}, {name = "clock", bus = 0, watts = 14}},
	}
	state := state_create(c, context.temp_allocator)
	update(c, &state, {1, 0}) // another control
	near(t, state.loads[0], {})
	near(t, state.loads[1], {28, 0.5})
	near(t, state.buses[0], {28, 0.5})
	update(c, &state, {0, 1})
	near(t, state.loads[0], {28, 2})
	near(t, state.sources[0], {28, 2.5})
	update(c, &state, {0, 0}) // and back
	near(t, state.loads[0], {})
}

// A battery and a generator on different buses, which a tie connects, and a third bus behind the second.
@(test)
links_connect_buses :: proc(t: ^testing.T) {
	c := Circuit{
		buses    = {"battery", "main", "avionics"},
		switches = {{"master", 0}, {"generator", 1}, {"tie", 2}},
		sources  = {{name = "battery", bus = 0, volts = 24, through = {0}}, {name = "generator", bus = 1, volts = 28, through = {1}}},
		links    = {{name = "avionics", buses = {2, 1}}, {name = "tie", buses = {0, 1}, through = {2}}}, // in an order that needs two rounds
		loads    = {{name = "a", bus = 0, watts = 24}, {name = "b", bus = 2, watts = 168}},
	}
	state := state_create(c, context.temp_allocator)
	update(c, &state, {0, 0, 1})
	for bus in state.buses { near(t, bus, {}) }

	update(c, &state, {1, 0, 0}) // the tie is open
	near(t, state.buses[0], {24, 1})
	near(t, state.buses[2], {})
	near(t, state.loads[1], {})

	update(c, &state, {1, 0, 1}) // the battery feeds everything
	near(t, state.buses[2], {24, 7})
	near(t, state.sources[0], {24, 8})

	update(c, &state, {1, 1, 1}) // the generator takes over
	near(t, state.buses[0], {28, 24.0 / 28})
	near(t, state.sources[0], {24, 0})
	near(t, state.sources[1], {28, 192.0 / 28})

	c.sources[0].volts = 28 // equal ones share
	update(c, &state, {1, 1, 1})
	near(t, state.sources[0], {28, 96.0 / 28})
	near(t, state.sources[1], {28, 96.0 / 28})
}
