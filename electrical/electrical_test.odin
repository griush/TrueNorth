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
		switches = {{name = "lights", control = 1}},
		sources  = {{name = "supply", bus = 0, volts = 28}},
		loads    = {{name = "lights", bus = 0, watts = 56, through = {0}}, {name = "clock", bus = 0, watts = 14}},
	}
	state := state_create(c, context.temp_allocator)
	update(c, &state, {1, 0}, 0, 0) // another control
	near(t, state.loads[0], {})
	near(t, state.loads[1], {28, 0.5})
	near(t, state.buses[0], {28, 0.5})
	update(c, &state, {0, 1}, 0, 0)
	near(t, state.loads[0], {28, 2})
	near(t, state.sources[0], {28, 2.5})
	update(c, &state, {0, 0}, 0, 0) // and back
	near(t, state.loads[0], {})
}

// A battery and a generator on different buses, which a tie connects, and a third bus behind the second.
@(test)
links_connect_buses :: proc(t: ^testing.T) {
	c := Circuit{
		buses    = {"battery", "main", "avionics"},
		switches = {{name = "master", control = 0}, {name = "generator", control = 1}, {name = "tie", control = 2}},
		sources  = {{name = "battery", bus = 0, volts = 24, through = {0}}, {name = "generator", bus = 1, volts = 28, through = {1}}},
		links    = {{name = "avionics", buses = {2, 1}}, {name = "tie", buses = {0, 1}, through = {2}}}, // in an order that needs two rounds
		loads    = {{name = "a", bus = 0, watts = 24}, {name = "b", bus = 2, watts = 168}},
	}
	state := state_create(c, context.temp_allocator)
	update(c, &state, {0, 0, 1}, 0, 0)
	for bus in state.buses { near(t, bus, {}) }

	update(c, &state, {1, 0, 0}, 0, 0) // the tie is open
	near(t, state.buses[0], {24, 1})
	near(t, state.buses[2], {})
	near(t, state.loads[1], {})

	update(c, &state, {1, 0, 1}, 0, 0) // the battery feeds everything
	near(t, state.buses[2], {24, 7})
	near(t, state.sources[0], {24, 8})
	testing.expect_value(t, state.links[1], 7)  // from the battery bus
	testing.expect_value(t, state.links[0], -7) // to the avionics, which are its first bus
	testing.expect_value(t, state.switches[2].amps, 7)

	update(c, &state, {1, 1, 1}, 0, 0) // the generator takes over
	near(t, state.buses[0], {28, 24.0 / 28})
	near(t, state.sources[0], {24, 0})
	near(t, state.sources[1], {28, 192.0 / 28})

	c.sources[0].volts = 28 // equal ones share
	update(c, &state, {1, 1, 1}, 0, 0)
	near(t, state.sources[0], {28, 96.0 / 28})
	near(t, state.sources[1], {28, 96.0 / 28})
}

@(private="file")
SYSTEM := Circuit{
	buses    = {"main"},
	switches = {{name = "battery", control = 0}, {name = "load", control = 1}},
	sources  = {
		{name = "battery", kind = .Battery, bus = 0, volts = 24, capacity = 10, charge = 0.5, through = {0}},
		{name = "alternator", kind = .Alternator, bus = 0, volts = 28, amps = 20, rpm = 500},
	},
	loads    = {{name = "load", bus = 0, watts = 280, through = {1}}},
}

@(test)
a_battery_runs_down_and_charges :: proc(t: ^testing.T) {
	c     := SYSTEM
	state := state_create(c, context.temp_allocator)
	update(c, &state, {1, 1}, 0, 0)
	full := battery_volts(c.sources[0], 1)
	testing.expectf(t, full > 25 && full < 26, "a full battery has %v V", full)
	near(t, state.buses[0], {24.24, 280 / 24.24})
	near(t, state.sources[0], {24.24, 280 / 24.24})

	// 5 Ah at an average of 23.6 V are 118 Wh, which last for 25.3 minutes.
	minutes := 0
	for state.buses[0].volts > 0 && minutes < 100 {
		for _ in 0..<60 { update(c, &state, {1, 1}, 0, 1) }
		minutes += 1
	}
	testing.expect_value(t, minutes, 26)
	testing.expect_value(t, state.charges[0], 0)

	// With the alternator, which also feeds the load.
	update(c, &state, {1, 1}, 600, 0)
	near(t, state.buses[0], {28, 10})
	testing.expect_value(t, state.sources[0].amps, -5)
	testing.expect_value(t, state.sources[1].amps, 15)
	for _ in 0..<6 * 3600 { update(c, &state, {1, 1}, 600, 1) }
	testing.expectf(t, state.charges[0] > 0.99 && state.sources[0].amps > -0.3, "charged to %v with %v A", state.charges[0], state.sources[0].amps)

	state_reset(c, &state)
	testing.expect_value(t, state.charges[0], 0.5)
}

@(test)
an_overloaded_alternator_needs_the_battery :: proc(t: ^testing.T) {
	c := SYSTEM
	c.loads = {{name = "load", bus = 0, watts = 1120, through = {1}}} // 40 A
	state := state_create(c, context.temp_allocator)
	update(c, &state, {1, 1}, 600, 0)
	near(t, state.buses[0], {24.24, 1120 / 24.24})
	testing.expect_value(t, state.sources[1].amps, 20)
	testing.expect(t, abs(state.sources[0].amps - (1120 / 24.24 - 20)) < 1e-9)
	update(c, &state, {0, 1}, 600, 0) // without it, the voltage falls
	near(t, state.buses[0], {14, 20})
	update(c, &state, {0, 1}, 400, 0) // too slow
	near(t, state.buses[0], {})
}

@(test)
breakers_trip :: proc(t: ^testing.T) {
	c := Circuit{
		buses    = {"main"},
		switches = {{name = "breaker", control = 0, opens = true, amps = 5}, {name = "fuse", control = -1, amps = 5}},
		sources  = {{name = "supply", bus = 0, volts = 28}},
		loads    = {{name = "a", bus = 0, watts = 28 * 5.3, through = {0}}, {name = "b", bus = 0, watts = 28 * 10, through = {1}}},
	}
	state := state_create(c, context.temp_allocator)
	update(c, &state, {1}, 0, 0.1)
	testing.expect(t, !state.switches[0].closed) // pulled by hand
	time := 0.0
	for !state.switches[1].tripped && time < 100 { update(c, &state, {0}, 0, 0.1); time += 0.1 }
	testing.expectf(t, time > 1 && time < 3, "twice the rating trips after %v s", time)
	for _ in 0..<1000 { update(c, &state, {0}, 0, 0.1) }
	testing.expect(t, state.switches[0].closed && !state.switches[1].closed)
	testing.expect_value(t, state.loads[1].volts, 0)

	c.loads[0].watts = 28 * 20
	for _ in 0..<50 { update(c, &state, {0}, 0, 0.1) }
	testing.expect(t, state.switches[0].tripped && !state.switches[0].closed)
	c.loads[0].watts = 28
	update(c, &state, {1}, 0, 0.1) // its button pops out
	for _ in 0..<100 { update(c, &state, {1}, 0, 0.1) }
	update(c, &state, {0}, 0, 0.1) // and is pressed again
	testing.expect(t, state.switches[0].closed && state.loads[0].volts == 28)
}

@(test)
a_relay_follows_its_load :: proc(t: ^testing.T) {
	c := Circuit{
		buses    = {"main"},
		switches = {{name = "key", control = 0}, {name = "starter_relay", control = -1, relay = 0}},
		sources  = {{name = "supply", bus = 0, volts = 20}},
		loads    = {{name = "coil", bus = 0, watts = 20, through = {0}}, {name = "starter", bus = 0, watts = 2000, through = {1}}},
	}
	state := state_create(c, context.temp_allocator)
	for _ in 0..<2 { update(c, &state, {0}, 0, 0) }
	near(t, state.loads[1], {})
	for _ in 0..<2 { update(c, &state, {1}, 0, 0) }
	near(t, state.loads[1], {20, 100})
	testing.expect_value(t, state.switches[0].amps, 1) // the key only carries the coil
	for _ in 0..<2 { update(c, &state, {0}, 0, 0) }
	near(t, state.loads[1], {})
}

@(test)
a_resting_load_has_power :: proc(t: ^testing.T) {
	c := Circuit{buses = {"main"}, sources = {{name = "supply", bus = 0, volts = 28}}, loads = {{name = "flaps", bus = 0, watts = 56}, {name = "clock", bus = 0, watts = 14}}}
	state := state_create(c, context.temp_allocator)
	state.resting[0] = true
	update(c, &state, nil, 0, 0)
	near(t, state.loads[0], {28, 0})
	near(t, state.sources[0], {28, 0.5})
}
