package aircraft

import "base:runtime"
import "core:slice"
import "core:strings"
import "../electrical"

// Loads that other systems depend on. -1 if it works without.
Powers :: struct {
	flaps:   int,
	starter: int,
	engine:  [][]int, // it runs while at least one load of each list has power
}

NO_POWERS :: Powers{flaps = -1, starter = -1}

// `folder` is that of the aircraft, and `file` a path in it, or empty if it has none. The switches refer to the controls by their index.
electrical_read :: proc(folder, file: string, controls: Controls, allocator := context.allocator) -> (circuit: electrical.Circuit, powers: Powers, error: string) {
	powers = NO_POWERS
	if file == "" { return }
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {
		{name = "buses", to = Table{}},
		{name = "switches", to = Table{}},
		{name = "batteries", to = Table{}},
		{name = "alternators", to = Table{}},
		{name = "sources", to = Table{}},
		{name = "links", to = Table{}},
		{name = "loads", to = Table{}},
		{name = "powers", to = Table{}},
	})
	relays: []string // of the switches

	if enter(&r, "buses") {
		circuit.buses = make([]string, count(&r), allocator)
		for &bus, i in circuit.buses {
			bus = strings.clone(text_element(&r, i + 1), allocator)
			if slice.contains(circuit.buses[:i], bus) { fail(&r, "", "has %s twice", bus) }
		}
		if len(circuit.buses) == 0 { fail(&r, "", "must be a list with at least one name") }
		if len(circuit.buses) > electrical.MOST_BUSES { fail(&r, "", "has %d entries, but at most %d are supported", len(circuit.buses), electrical.MOST_BUSES) }
		leave(&r)
	}
	if enter(&r, "switches", optional = true) {
		list := names(&r, 256)
		circuit.switches = make([]electrical.Switch, len(list), allocator)
		relays = make([]string, len(list), context.temp_allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			control: string
			to := &circuit.switches[i]
			to^ = {name = strings.clone(name, allocator), control = -1, from = 0.5}
			fields(&r, {
				{name = "control", to = &control, optional = true},
				{name = "load", to = &relays[i], optional = true},
				{name = "opens", to = &to.opens, optional = true},
				{name = "from", to = &to.from, low = 0.01, high = 0.99, optional = true},
				{name = "amps", to = &to.amps, low = 0.1, high = 10_000, optional = true},
			})
			if control == "" {
				if relays[i] == "" && to.amps == 0 { fail(&r, "", "needs a control, a load if it is a relay, or amps if it is a fuse") }
				if relays[i] == "" && to.opens     { fail(&r, "opens", "is only for switches with a control or load") }
				leave(&r)
				continue
			}
			if relays[i] != "" { fail(&r, "load", "can't be combined with a control") }
			for c, n in controls.list { if c.name == control { to.control = n } }
			if to.control < 0 { fail(&r, "control", "is %s, but the controls file has no control with this name", control) }
			leave(&r)
		}
		leave(&r)
	}
	sources := make([dynamic]electrical.Source, allocator)
	for field, kind in ([electrical.Source_Kind]string{.Constant = "sources", .Battery = "batteries", .Alternator = "alternators"}) {
		if !enter(&r, field, optional = true) { continue }
		for name in names(&r, 32) {
			if !enter(&r, name) { break }
			source := electrical.Source{name = strings.clone(name, allocator), kind = kind, charge = 1}
			bus: string
			common := []Field{{name = "bus", to = &bus}, {name = "volts", to = &source.volts, low = 1, high = 1000}, {name = "through", to = Table{}}}
			switch kind {
			case .Constant: fields(&r, common)
			case .Battery:
				fields(&r, {common[0], common[1], common[2],
					{name = "capacity", to = &source.capacity, low = 0.01, high = 10_000},
					{name = "charge", to = &source.charge, low = 0, high = 1, optional = true},
				})
			case .Alternator:
				fields(&r, {common[0], common[1], common[2],
					{name = "amps", to = &source.amps, low = 0.1, high = 10_000},
					{name = "rpm", to = &source.rpm, low = 1, high = 100_000},
				})
			}
			source.bus     = bus_index(&r, circuit, "bus", bus)
			source.through = through_read(&r, circuit, allocator)
			append(&sources, source)
			leave(&r)
		}
		leave(&r)
	}
	circuit.sources = sources[:]
	if enter(&r, "links", optional = true) {
		list := names(&r, 64)
		circuit.links = make([]electrical.Link, len(list), allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			link := &circuit.links[i]
			link.name = strings.clone(name, allocator)
			fields(&r, {{name = "buses", to = Table{}}, {name = "through", to = Table{}}})
			if enter(&r, "buses") {
				if count(&r) != 2 { fail(&r, "", "must be a list of two buses") }
				for &bus, b in link.buses { bus = bus_index(&r, circuit, "", text_element(&r, b + 1)) }
				if link.buses[0] == link.buses[1] { fail(&r, "", "must be two different buses") }
				leave(&r)
			}
			link.through = through_read(&r, circuit, allocator)
			leave(&r)
		}
		leave(&r)
	}
	if enter(&r, "loads", optional = true) {
		list := names(&r, 256)
		circuit.loads = make([]electrical.Load, len(list), allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			load := &circuit.loads[i]
			load.name = strings.clone(name, allocator)
			bus: string
			fields(&r, {{name = "bus", to = &bus}, {name = "watts", to = &load.watts, low = 0, high = 100_000}, {name = "through", to = Table{}}})
			load.bus     = bus_index(&r, circuit, "bus", bus)
			load.through = through_read(&r, circuit, allocator)
			leave(&r)
		}
		leave(&r)
	}
	if enter(&r, "switches", optional = true) {
		for name, i in relays {
			if name == "" || !enter(&r, circuit.switches[i].name) { continue }
			circuit.switches[i].relay = load_index(&r, circuit, "load", name)
			leave(&r)
		}
		leave(&r)
	}
	if enter(&r, "powers", optional = true) {
		flaps, starter: string
		fields(&r, {{name = "flaps", to = &flaps, optional = true}, {name = "starter", to = &starter, optional = true}, {name = "engine", to = Table{}}})
		if flaps != ""   { powers.flaps   = load_index(&r, circuit, "flaps", flaps) }
		if starter != "" { powers.starter = load_index(&r, circuit, "starter", starter) }
		if enter(&r, "engine", optional = true) {
			if starter == "" { fail(&r, "", "needs a starter, or it could never run again") }
			powers.engine = make([][]int, count(&r), allocator)
			for &list, i in powers.engine {
				if !enter_element(&r, i + 1) { break }
				list = make([]int, count(&r), allocator)
				if len(list) == 0 { fail(&r, "", "must be a list of loads") }
				for &load, l in list { load = load_index(&r, circuit, "", text_element(&r, l + 1)) }
				leave(&r)
			}
			leave(&r)
		}
		leave(&r)
	}
	return circuit, powers, strings.clone(r.error, allocator)
}

@(private="file")
load_index :: proc(r: ^Reader, circuit: electrical.Circuit, field, name: string) -> int {
	for load, i in circuit.loads { if load.name == name { return i } }
	if r.error == "" { fail(r, field, "has %s, which is not in loads", name) }
	return -1
}

@(private="file")
bus_index :: proc(r: ^Reader, circuit: electrical.Circuit, field, name: string) -> int {
	index, found := slice.linear_search(circuit.buses, name)
	if !found { fail(r, field, "has the bus %s, which is not in buses", name) }
	return index
}

// The switches in the field `through` of the current table, which is optional.
@(private="file")
through_read :: proc(r: ^Reader, circuit: electrical.Circuit, allocator: runtime.Allocator) -> (through: []int) {
	if !enter(r, "through", optional = true) { return }
	through = make([]int, count(r), allocator)
	for &index, i in through {
		name := text_element(r, i + 1)
		index = -1
		for s, n in circuit.switches { if s.name == name { index = n } }
		if index < 0 { fail(r, "", "has the switch %s, which is not in switches", name) }
	}
	if len(through) == 0 { fail(r, "", "must be a list of switches, such as {{ \"master\" }}") }
	leave(r)
	return
}
