package aircraft

import "base:runtime"
import "core:slice"
import "core:strings"
import "../electrical"

// `folder` is that of the aircraft, and `file` a path in it, or empty if it has none. The switches refer to the controls by their index.
electrical_read :: proc(folder, file: string, controls: Controls, allocator := context.allocator) -> (circuit: electrical.Circuit, error: string) {
	if file == "" { return }
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {
		{name = "buses", to = Table{}},
		{name = "switches", to = Table{}},
		{name = "sources", to = Table{}},
		{name = "links", to = Table{}},
		{name = "loads", to = Table{}},
	})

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
		list := names(&r, MOST_CONTROLS)
		circuit.switches = make([]electrical.Switch, len(list), allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			control: string
			fields(&r, {{name = "control", to = &control}})
			circuit.switches[i] = {strings.clone(name, allocator), -1}
			for c, n in controls.list { if c.name == control { circuit.switches[i].control = n } }
			if circuit.switches[i].control < 0 { fail(&r, "control", "is %s, but the controls file has no control with this name", control) }
			leave(&r)
		}
		leave(&r)
	}
	if enter(&r, "sources") {
		list := names(&r, 32)
		circuit.sources = make([]electrical.Source, len(list), allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			source := &circuit.sources[i]
			source.name = strings.clone(name, allocator)
			bus: string
			fields(&r, {{name = "bus", to = &bus}, {name = "volts", to = &source.volts, low = 1, high = 1000}, {name = "through", to = Table{}}})
			source.bus     = bus_index(&r, circuit, "bus", bus)
			source.through = through_read(&r, circuit, allocator)
			leave(&r)
		}
		leave(&r)
	}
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
	return circuit, strings.clone(r.error, allocator)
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
