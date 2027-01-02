package aircraft

import "core:math"
import "core:strings"

// What the controls file adds to those that all aircraft have.
Controls :: struct {
	list:  []Control, // sorted by name
	flaps: []f64,     // positions of the lever, from 0 to 1. At least two.
}

Control :: struct {
	name:      string, // also of its action in device profiles
	kind:      Control_Kind,
	time:      f64,    // s, from one end to the other
	start:     f64,    // 0 to 1
	running:   f64,    // the same, if the flight starts with the engine running
	positions: int,    // of a selector, evenly spaced from 0 to 1
	returns:   bool,   // from the last position to the one before, when released
	keys:      string, // default binding of the keyboard, as in a device profile, or empty
	guard:     Maybe(int), // index of the control that covers it while at 0. A click moves the cover then.
}

Control_Kind :: enum {
	Switch,   // each press moves it to the other end
	Button,   // returns when released
	Lever,    // any position
	Selector, // some positions, one step at a time
}

@(rodata)
DEFAULT_FLAPS := []f64{0, 1.0 / 3, 2.0 / 3, 1}

MOST_CONTROLS :: 128

// Controls that all aircraft have. Objects can move with them, as with those in the file. Some go from -1 to 1, see `Moving` in api.lua.
Built_In :: enum { Flaps, Parking_Brake, Throttle, Pitch, Roll, Yaw, Trim, Brake_Left, Brake_Right }

@(rodata)
BUILT_IN := [Built_In]string{
	.Flaps         = "flaps",
	.Parking_Brake = "parking_brake",
	.Throttle      = "throttle",
	.Pitch         = "pitch",
	.Roll          = "roll",
	.Yaw           = "yaw",
	.Trim          = "trim",
	.Brake_Left    = "brake_left",
	.Brake_Right   = "brake_right",
}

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
		guards := make([]string, len(list), context.temp_allocator)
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
			control.running = -1 // missing
			keys: string
			positions: f64
			fields(&r, {
				{name = "kind", to = &kind, optional = true},
				{name = "time", to = &control.time, low = 0, high = 600, optional = true},
				{name = "start", to = &control.start, low = 0, high = 1, optional = true},
				{name = "running", to = &control.running, low = 0, high = 1, optional = true},
				{name = "positions", to = &positions, low = 2, high = 32, optional = true},
				{name = "returns", to = &control.returns, optional = true},
				{name = "keys", to = &keys, optional = true},
				{name = "guard", to = &guards[i], optional = true},
			})
			control.keys      = strings.clone(keys, allocator)
			control.positions = int(positions)
			if positions != math.floor(positions) { fail(&r, "positions", "must be a whole number") }
			switch kind {
			case "switch": control.kind = .Switch
			case "button": control.kind = .Button
			case "lever":  control.kind = .Lever
			case "selector": control.kind = .Selector
			case: fail(&r, "kind", "must be switch, button, lever or selector")
			}
			if control.kind == .Selector {
				if control.positions == 0 { fail(&r, "positions", "is missing. It is how many a selector has.") }
				if control.returns && control.positions == 2 { fail(&r, "returns", "needs at least 3 positions. With 2, use a button.") }
			} else if control.positions != 0 || control.returns { fail(&r, "", "has positions or returns, which are only for a selector") }
			for taken in BUILT_IN { if name == taken { fail(&r, "", "needs another name, as all aircraft have this one") } }
			if control.running < 0 { control.running = control.start }
			for value, which in ([2]f64{control.start, control.running}) {
				field := "start" if which == 0 else "running"
				#partial switch control.kind {
				case .Switch: if value != 0 && value != 1 { fail(&r, field, "must be 0 or 1 for a switch") }
				case .Button: if value != 0 { fail(&r, field, "must be 0 for a button") }
				case .Selector:
					between := value * f64(control.positions - 1)
					if abs(between - math.round(between)) > 0.01 { fail(&r, field, "must be one of the positions, which are evenly spaced from 0 to 1") }
				}
			}
			if guards[i] != "" {
				for other, n in list { if other == guards[i] && n != i { control.guard = n } }
				if control.guard == nil { fail(&r, "guard", "is %s, but there is no other control with this name", guards[i]) }
			}
			leave(&r)
		}
		leave(&r)
	}
	return controls, strings.clone(r.error, allocator)
}
