/*
Electrical system of an aircraft: sources feed buses, which feed loads, through switches and breakers.

Wires have no resistance, so all buses that are connected have the same voltage. This package is independent of rendering and input: switches follow controls,
which are only numbers here.
*/
package electrical

import "core:math"

// What the aircraft has. It doesn't change in flight. All numbers are indices, `through` are switches, which must all be closed.
Circuit :: struct {
	buses:    []string,
	switches: []Switch,
	sources:  []Source,
	links:    []Link,
	loads:    []Load,
}

// Also breakers and fuses.
Switch :: struct {
	name:    string,
	control: int,  // closed with this one beyond `from`, or -1 if it has none
	opens:   bool, // the opposite: open with it beyond that
	from:    f64,  // 0 to 1
	amps:    f64,  // trips with more than this, or 0 if it never does
	relay:   Maybe(int), // closed while this load has power, or the opposite with `opens`
}

Source :: struct {
	name:     string,
	kind:     Source_Kind,
	bus:      int,
	volts:    f64, // nominal for a battery
	through:  []int,
	capacity: f64, // Ah, of a battery
	charge:   f64, // of a battery at the start, 0 to 1
	amps:     f64, // the most that an alternator delivers
	rpm:      f64, // of the propeller, from which an alternator works
}

Source_Kind :: enum {
	Constant, // unlimited, such as external power
	Battery,
	Alternator,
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
	switches: []Switch_State,
	buses:    []Supply, // the current is that of their own loads
	sources:  []Supply, // the current is what they deliver, negative for a battery that charges. Without volts they are disconnected, empty or too slow.
	links:    []f64,    // A, from the first to the second bus. 0 if there is also another way, as its share is unknown.
	loads:    []Supply, // without volts they don't work
	charges:  []f64,    // of the sources that are batteries, 0 to 1
	resting:  []bool,   // loads that use nothing for now, such as a motor at its end. They still have power. Set by the caller.
}

Supply :: struct { volts, amps: f64 }

Switch_State :: struct {
	closed:  bool,
	tripped: bool, // until its control is in the open position, see `update`
	amps:    f64,
	heat:    f64,  // relative to that at its rating
}

MOST_BUSES :: 32

state_create :: proc(c: Circuit, allocator := context.allocator) -> (state: State) {
	state = {
		switches = make([]Switch_State, len(c.switches), allocator),
		buses    = make([]Supply, len(c.buses), allocator),
		sources  = make([]Supply, len(c.sources), allocator),
		links    = make([]f64, len(c.links), allocator),
		loads    = make([]Supply, len(c.loads), allocator),
		charges  = make([]f64, len(c.sources), allocator),
		resting  = make([]bool, len(c.loads), allocator),
	}
	state_reset(c, &state)
	return
}

// Charges the batteries, and resets the breakers.
state_reset :: proc(c: Circuit, state: ^State) {
	for source, i in c.sources { state.charges[i] = source.charge }
	for &s in state.switches { s = {} }
}

/*
Advances by `dt` seconds. `controls` are the positions of those of the aircraft, from 0 to 1, and `rpm` is the speed of the propeller.

If a breaker with a control has tripped, move that control to the open position, as the button of a real one pops out. Then closing it again resets it.
*/
update :: proc(c: Circuit, state: ^State, controls: []f64, rpm, dt: f64) {
	for s, i in c.switches {
		to   := &state.switches[i]
		open := s.control >= 0 && (controls[s.control] > s.from) == s.opens
		if open { to.tripped = false }
		if load, relay := s.relay.?; relay { open = (state.loads[load].volts > 0) == s.opens } // from the last update
		to.closed = !open && !to.tripped
		to.amps   = 0
	}
	for &bus    in state.buses   { bus = {} }
	for &source in state.sources { source = {} }
	for &load   in state.loads   { load = {} }
	for &link   in state.links   { link = 0 }

	left := all_buses(c)
	for b in 0..<len(c.buses) {
		if b not_in left { continue }
		group := connected(c, state^, b)
		left -= group
		group_solve(c, state, group, rpm)
	}
	links_measure(c, state)

	for source, i in c.sources {
		carry(state, source.through, state.sources[i].amps)
		if source.kind == .Battery { state.charges[i] = clamp(state.charges[i] - state.sources[i].amps * dt / 3600 / source.capacity, 0, 1) }
	}
	for link, i in c.links { carry(state, link.through, state.links[i]) }
	for load, i in c.loads { carry(state, load.through, state.loads[i].amps) }
	for s, i in c.switches {
		if s.amps == 0 { continue }
		// Thermal: 10% too much never trips it, twice the rating does after 2 s, and ten times at once.
		WARMS :: 5.0 // s
		TRIPS :: 1.25
		to := &state.switches[i]
		to.heat += (math.pow(to.amps / s.amps, 2) - to.heat) * (1 - math.exp(-dt / WARMS))
		if to.heat > TRIPS { to.tripped = true }
	}
}

// Without load, by its charge: 2.12 V per cell of lead and acid if it is full, and 1.92 V if it is nearly empty.
battery_volts :: proc(source: Source, charge: f64) -> f64 { return source.volts * (0.96 + 0.1 * charge) if charge > 0 else 0 }

@(private="file") Buses :: bit_set[0..<MOST_BUSES]

@(private="file")
all_buses :: proc(c: Circuit) -> (all: Buses) {
	for _, b in c.buses { all += {b} }
	return
}

@(private="file")
all_closed :: proc(state: State, through: []int) -> bool {
	for s in through { if !state.switches[s].closed { return false } }
	return true
}

// Buses that closed links connect to this one, including itself. `except` is a link that is ignored.
@(private="file")
connected :: proc(c: Circuit, state: State, from: int, except := -1) -> Buses {
	reached := Buses{from}
	for {
		before := reached
		for link, i in c.links {
			if i != except && (link.buses[0] in reached) != (link.buses[1] in reached) && all_closed(state, link.through) { reached += {link.buses[0], link.buses[1]} }
		}
		if reached == before { return reached }
	}
}

// Voltage and currents of buses that are connected to each other.
@(private="file")
group_solve :: proc(c: Circuit, state: ^State, group: Buses, rpm: f64) {
	highest: [Source_Kind]f64 // V
	most, capacity: f64 // A of the alternators, and Ah of the batteries
	for source, i in c.sources {
		if source.bus not_in group || !all_closed(state^, source.through) { continue }
		volts := source.volts
		switch source.kind {
		case .Constant:
		case .Battery:    volts = battery_volts(source, state.charges[i])
		case .Alternator: if rpm < source.rpm { volts = 0 }
		}
		if volts == 0 { continue }
		state.sources[i].volts = volts
		highest[source.kind]   = max(highest[source.kind], volts)
		#partial switch source.kind {
		case .Alternator: most     += source.amps
		case .Battery:    capacity += source.capacity
		}
	}
	watts: f64
	for load, i in c.loads { if load.bus in group && !state.resting[i] && all_closed(state^, load.through) { watts += load.watts } }

	// The highest voltage feeds the loads. Alternators that can't deliver enough are supported by the batteries, or their voltage falls.
	volts := max(highest[.Constant], highest[.Alternator], highest[.Battery])
	if volts == 0 { return }
	amps  := watts / volts
	from  := Source_Kind.Battery
	if highest[.Constant] == volts { from = .Constant } else if highest[.Alternator] == volts { from = .Alternator }
	alternators, batteries, spare: f64 // A
	switch from {
	case .Constant: spare = math.INF_F64
	case .Battery:  batteries = amps
	case .Alternator:
		alternators = min(amps, most)
		spare       = most - alternators
		if amps > most {
			if highest[.Battery] > 0 {
				volts     = highest[.Battery]
				amps      = watts / volts
				batteries = amps - most
			} else {
				volts *= most / amps
				amps   = most
			}
		}
	}

	// A battery charges with up to half of its capacity per hour, and less once it is nearly full.
	charging: f64
	for source, i in c.sources {
		if source.kind != .Battery || source.bus not_in group || !all_closed(state^, source.through) || volts <= state.sources[i].volts { continue }
		state.sources[i].volts = volts if state.charges[i] == 0 else state.sources[i].volts // an empty one charges too
		rate := min(source.capacity * min(0.5, 2 * (1 - state.charges[i])), spare)
		state.sources[i].amps = 0 - rate // not -0
		spare    -= rate
		charging += rate
	}
	sharing := 0
	for source, i in c.sources { if source.bus in group && source.kind == .Constant && state.sources[i].volts == volts { sharing += 1 } }
	for source, i in c.sources {
		to := &state.sources[i]
		if source.bus not_in group || to.volts == 0 { continue }
		switch source.kind {
		case .Constant:   if from == .Constant && to.volts == volts { to.amps = (amps + charging) / f64(sharing) }
		case .Alternator: if from == .Alternator { to.amps = (alternators + charging) * source.amps / most }
		case .Battery:    if batteries > 0 && state.charges[i] > 0 { to.amps = batteries * source.capacity / capacity }
		}
	}

	for &bus, b in state.buses { if b in group { bus.volts = volts } }
	for load, i in c.loads {
		if load.bus not_in group || !all_closed(state^, load.through) { continue }
		state.loads[i] = {volts, load.watts / watts * amps if watts > 0 && !state.resting[i] else 0}
		state.buses[load.bus].amps += state.loads[i].amps
	}
}

// Each link carries what the sources on one side deliver beyond the loads there.
@(private="file")
links_measure :: proc(c: Circuit, state: ^State) {
	for link, i in c.links {
		if !all_closed(state^, link.through) { continue }
		side := connected(c, state^, link.buses[0], except = i)
		if link.buses[1] in side { continue }
		for source, s in c.sources { if source.bus in side { state.links[i] += state.sources[s].amps } }
		for bus, b in state.buses { if b in side { state.links[i] -= bus.amps } }
	}
}

@(private="file")
carry :: proc(state: ^State, through: []int, amps: f64) {
	for s in through { if state.switches[s].closed { state.switches[s].amps += abs(amps) } }
}
