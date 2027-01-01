package aircraft

import "core:strings"

// What the controls file adds to those that all aircraft have.
Controls :: struct {
	list:  []Control, // sorted by name
	flaps: []f64,     // positions of the lever, from 0 to 1. At least two.
}

Control :: struct {
	name:  string, // also of its action in device profiles
	kind:  Control_Kind,
	time:  f64,    // s, from one end to the other
	start: f64,    // 0 to 1
	keys:  string, // default binding of the keyboard, as in a device profile, or empty
}

Control_Kind :: enum {
	Switch, // each press moves it to the other end
	Button, // returns when released
	Lever,  // any position
}

@(rodata)
DEFAULT_FLAPS := []f64{0, 1.0 / 3, 2.0 / 3, 1}

MOST_CONTROLS :: 64

// `folder` is that of the aircraft, and `file` a path in it, or empty if it has none.
controls_read :: proc(folder, file: string, allocator := context.allocator) -> (controls: Controls, error: string) {
	controls.flaps = DEFAULT_FLAPS
	if file == "" { return }
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {{name = "flaps", to = Table{}}, {name = "controls", to = Table{}}})

	if enter(&r, "flaps", optional = true) {
		flaps := make([]f64, count(&r), allocator)
		for &position, i in flaps {
			position = element(&r, i + 1, 0, 1)
			if r.error == "" && i > 0 && position <= flaps[i - 1] { fail(&r, "", "must be in ascending order") }
		}
		if len(flaps) < 2 { fail(&r, "", "must have at least two positions") }
		controls.flaps = flaps
		leave(&r)
	}
	if enter(&r, "controls", optional = true) {
		list := names(&r, MOST_CONTROLS)
		controls.list = make([]Control, len(list), allocator)
		for name, i in list {
			if !enter(&r, name) { break }
			control := &controls.list[i]
			control.name = strings.clone(name, allocator)
			for letter in name {
				switch letter {
				case 'a'..='z', 'A'..='Z', '0'..='9', '_':
				case: fail(&r, "", "must only have letters, digits and _ in its name")
				}
			}
			kind := "switch"
			keys: string
			fields(&r, {
				{name = "kind", to = &kind, optional = true},
				{name = "time", to = &control.time, low = 0, high = 600, optional = true},
				{name = "start", to = &control.start, low = 0, high = 1, optional = true},
				{name = "keys", to = &keys, optional = true},
			})
			control.keys = strings.clone(keys, allocator)
			switch kind {
			case "switch": control.kind = .Switch
			case "button": control.kind = .Button
			case "lever":  control.kind = .Lever
			case: fail(&r, "kind", "must be switch, button or lever")
			}
			if control.kind == .Switch && control.start != 0 && control.start != 1 { fail(&r, "start", "must be 0 or 1 for a switch") }
			if control.kind == .Button && control.start != 0 { fail(&r, "start", "must be 0 for a button") }
			leave(&r)
		}
		leave(&r)
	}
	return controls, strings.clone(r.error, allocator)
}
