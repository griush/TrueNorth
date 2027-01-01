/*
Electrical system of an aircraft: sources feed buses, which feed loads, through switches.

Wires have no resistance and sources are ideal, so all buses that are connected have the same voltage. This package is independent of rendering and input:
switches follow controls, which are only numbers here.
*/
package electrical

// What the aircraft has. It doesn't change in flight. All numbers are indices, `through` are switches, which must all be closed.
Circuit :: struct {
	buses:    []string,
	switches: []Switch,
	sources:  []Source,
	links:    []Link,
	loads:    []Load,
}

Switch :: struct {
	name:    string,
	control: int, // closed with this one beyond the middle
}

Source :: struct {
	name:    string,
	bus:     int,
	volts:   f64,
	through: []int,
}

// Connects two buses, in both directions.
Link :: struct {
	name:    string,
	buses:   [2]int,
	through: []int,
}

Load :: struct {
	name:    string,
	bus:     int,
	watts:   f64, // while it has power
	through: []int,
}

State :: struct {
	closed:  []bool,   // switches
	buses:   []Supply, // the current is that of their own loads
	sources: []Supply, // the current is what they deliver. Without volts they are disconnected.
	loads:   []Supply, // without volts they don't work
}

Supply :: struct { volts, amps: f64 }

state_create :: proc(c: Circuit, allocator := context.allocator) -> State {
	return {
		closed  = make([]bool, len(c.switches), allocator),
		buses   = make([]Supply, len(c.buses), allocator),
		sources = make([]Supply, len(c.sources), allocator),
		loads   = make([]Supply, len(c.loads), allocator),
	}
}

// `controls` are the positions of those of the aircraft, from 0 to 1. Nothing depends on the previous state, so it can be called at any rate.
update :: proc(c: Circuit, state: ^State, controls: []f64) {
	for s, i in c.switches { state.closed[i] = controls[s.control] > 0.5 }
	for &bus in state.buses { bus = {} }
	for source in c.sources {
		if all_closed(state^, source.through) { state.buses[source.bus].volts = max(state.buses[source.bus].volts, source.volts) }
	}
	// The highest voltage spreads through the links. Each round reaches at least one more bus.
	for _ in c.buses {
		changed := false
		for link in c.links {
			a, b := &state.buses[link.buses[0]], &state.buses[link.buses[1]]
			if a.volts == b.volts || !all_closed(state^, link.through) { continue }
			a.volts = max(a.volts, b.volts)
			b.volts = a.volts
			changed = true
		}
		if !changed { break }
	}

	for load, i in c.loads {
		bus := &state.buses[load.bus]
		if bus.volts > 0 && all_closed(state^, load.through) {
			state.loads[i] = {bus.volts, load.watts / bus.volts}
		} else {
			state.loads[i] = {}
		}
		bus.amps += state.loads[i].amps
	}

	// Of the sources that are connected to each other, the ones with the highest voltage share the current. Lower ones deliver none.
	for &source in state.sources { source = {} }
	for source, i in c.sources {
		if !all_closed(state^, source.through) { continue }
		state.sources[i].volts = source.volts
		if source.volts < state.buses[source.bus].volts { continue }
		sharing := 0
		for other in c.sources {
			if other.volts == source.volts && all_closed(state^, other.through) && connected(c, state^, source.bus, other.bus) { sharing += 1 }
		}
		for bus, b in state.buses { if connected(c, state^, source.bus, b) { state.sources[i].amps += bus.amps / f64(sharing) } }
	}
}

@(private="file")
all_closed :: proc(state: State, through: []int) -> bool {
	for s in through { if !state.closed[s] { return false } }
	return true
}

// Whether closed links lead from one bus to the other.
@(private="file")
connected :: proc(c: Circuit, state: State, from, to: int) -> bool {
	reached := bit_set[0..<MOST_BUSES]{from}
	for {
		before := reached
		for link in c.links {
			if (link.buses[0] in reached) != (link.buses[1] in reached) && all_closed(state, link.through) { reached += {link.buses[0], link.buses[1]} }
		}
		if to in reached { return true }
		if reached == before { return false }
	}
}

MOST_BUSES :: 32
