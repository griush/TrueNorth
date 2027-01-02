package truenorth

import "aircraft"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:reflect"
import "core:strings"
import "electrical"
import "flight"
import "folders"
import "forge:input"

// Default bindings of the keyboard. Those of all other devices are optional assets in data/devices.
@(private="file") KEYBOARD :: #load("keyboard.ini", string)

// All input actions. Input profiles bind them to keys, buttons and axes.
Action :: enum {
	Pitch,    // positive is nose up
	Roll,     // positive is right wing down
	Yaw,      // positive is nose right
	Throttle,
	Trim,     // above 0.5 is nose up
	Brake,    // 1 is full braking. With the rudder, only on that side.
	Brake_Left, // for pedals
	Brake_Right,
	Parking_Brake, // sets or releases it
	Flaps_Down, // one step
	Flaps_Up,
	Look_X,   // rotates the chase camera. Positive is right
	Look_Y,   // positive is up
	Look_Reset, // recenters the view
	Switch_Camera,
	Restart,
}

@(rodata)
ACTION_KINDS := [Action]input.Kind{
	.Pitch         = .Axis,
	.Roll          = .Axis,
	.Yaw           = .Axis,
	.Throttle      = .Lever,
	.Trim          = .Lever,
	.Brake         = .Axis,
	.Brake_Left    = .Axis,
	.Brake_Right   = .Axis,
	.Parking_Brake = .Button,
	.Flaps_Down    = .Button,
	.Flaps_Up      = .Button,
	.Look_X        = .Axis,
	.Look_Y        = .Axis,
	.Look_Reset    = .Button,
	.Switch_Camera = .Button,
	.Restart       = .Button,
}

FLIGHT_ACTIONS :: bit_set[Action]{.Pitch, .Roll, .Yaw, .Throttle, .Trim, .Brake, .Brake_Left, .Brake_Right, .Parking_Brake, .Flaps_Down, .Flaps_Up}

// Where bindings come from. Later ones replace those of the same device.
Bindings_Source :: enum {
	Defaults, // keyboard.ini, data/devices, and the keys of the controls of the aircraft
	Saved,    // by the user, for all aircraft
	Aircraft, // by the user, for this one
}

controls_create :: proc() -> ^input.State {
	controls := input.create(ACTION_KINDS)
	_ = controls_reload(controls, nil)
	return controls
}

// Call when another aircraft is selected, as it has other controls and bindings. Unsaved changes are discarded. `error` is for the author of the aircraft.
controls_open :: proc(controls: ^input.State, plane: ^Aircraft_Model) -> (error: string) {
	KINDS := [aircraft.Control_Kind]input.Kind{.Switch = .Button, .Button = .Button, .Lever = .Lever, .Selector = .Button}
	extra := make([dynamic]input.Extra, context.temp_allocator)
	for control in plane.controls.list { append(&extra, input.Extra{control.name, KINDS[control.kind]}) }
	// Selectors have a second one, for a step back.
	for control in plane.controls.list { if control.kind == .Selector { append(&extra, input.Extra{fmt.tprintf("%s_back", control.name), .Button}) } }
	input.set_extra(controls, extra[:])
	for control, i in plane.controls.list { if control.kind == .Lever { input.set_extra_lever(controls, i, control.start) } }
	return controls_reload(controls, plane)
}

/*
Reads the bindings again, of all devices or only the one with this `id`. Unsaved changes are discarded, but not those of the keyboard if it is excluded.
Without an aircraft, `plane` is nil.
*/
@(require_results)
controls_reload :: proc(
	controls: ^input.State, plane: ^Aircraft_Model, sources := ~bit_set[Bindings_Source]{}, id: Maybe(input.Device_Id) = nil, keyboard := true,
) -> (error: string) {
	wanted :: proc(device: input.Device_Id, id: Maybe(input.Device_Id), keyboard: bool) -> bool {
		if only, has := id.?; has && only != device { return false }
		return keyboard || device != {}
	}
	load_folder :: proc(controls: ^input.State, folder: string, id: Maybe(input.Device_Id), keyboard: bool) {
		files, err := os.read_all_directory_by_path(folder, context.temp_allocator)
		if err != nil { return } // the directory is optional
		for file in files {
			if !strings.has_suffix(file.name, ".ini") { continue }
			data, read_err := os.read_entire_file(file.fullpath, context.temp_allocator)
			if read_err != nil {
				log.errorf("Cannot read %s: %v", file.fullpath, read_err)
				continue
			}
			if wanted(input.profile_id(string(data)), id, keyboard) { load(controls, file.fullpath, string(data)) }
		}
	}
	load :: proc(controls: ^input.State, name, text: string) {
		// The aircraft may no longer have some of its controls.
		if error := input.profile_add(controls, text, skip_unknown = true); error != "" { log.errorf("%s: %s", name, error) }
	}

	input.listen_cancel(controls)
	for &profile, i in controls.profiles {
		if !wanted(profile.ids[0], id, keyboard) { continue }
		clear(&profile.bindings) // the file may have been removed
		input.profile_changed(controls, i)
	}
	if .Defaults in sources {
		if wanted({}, id, keyboard) { load(controls, "keyboard.ini", KEYBOARD) }
		if folder, ok := folders.data(); ok { load_folder(controls, fmt.tprintf("%s/devices", folder), id, keyboard = false) }
	}
	folder, ok := devices_folder(nil)
	if ok && .Saved in sources { load_folder(controls, folder, id, keyboard) }
	if plane == nil { return "" }
	if .Defaults in sources && wanted({}, id, keyboard) {
		for control in plane.controls.list {
			if control.keys == "" { continue }
			if problem := input.bind_text(controls, {}, control.name, control.keys); problem != "" {
				error = fmt.tprintf("The keys of the control %s are wrong: %s", control.name, problem)
			}
		}
	}
	folder, ok = devices_folder(plane)
	if ok && .Aircraft in sources { load_folder(controls, folder, id, keyboard) }
	return
}

// With `plane`, only for that aircraft, and with its own controls. Otherwise for all of them.
controls_save :: proc(controls: ^input.State, profile: input.Profile, plane: ^Aircraft_Model) -> (ok: bool) {
	folder := devices_folder(plane) or_return
	if err := os.make_directory_all(folder); err != nil && err != .Exist {
		log.errorf("Cannot create %s: %v", folder, err)
		return false
	}
	path := controls_file(profile, plane) or_return
	if err := os.write_entire_file(path, input.profile_text(controls, profile, context.temp_allocator, extra = plane != nil)); err != nil {
		log.errorf("Cannot write %s: %v", path, err)
		return false
	}
	log.info("Saved", path)
	return true
}

// Of these bindings, which may not have been saved yet.
controls_file :: proc(profile: input.Profile, plane: ^Aircraft_Model) -> (path: string, ok: bool) {
	folder := devices_folder(plane) or_return
	id     := profile.ids[0]
	name   := "keyboard" if id == {} else fmt.tprintf("%04x-%04x", id.maker, id.product)
	return fmt.tprintf("%s/%s.ini", folder, name), true
}

// Deletes the bindings saved for this aircraft, so that the device has those for all aircraft again.
controls_forget :: proc(controls: ^input.State, profile: input.Profile, plane: ^Aircraft_Model) {
	path, ok := controls_file(profile, plane)
	if !ok { return }
	if err := os.remove(path); err != nil {
		log.errorf("Cannot delete %s: %v", path, err)
		return
	}
	_ = controls_reload(controls, plane, id = profile.ids[0])
}

// Bindings saved by the user, for one aircraft or for all.
@(private="file")
devices_folder :: proc(plane: ^Aircraft_Model) -> (folder: string, ok: bool) {
	folder = folders.settings() or_return
	return fmt.tprintf("%s/devices", folder) if plane == nil else fmt.tprintf("%s/devices/%s", folder, plane.id), true
}

// Empty if the aircraft has no such file.
aircraft_controls_read :: proc(plane: aircraft.Aircraft, variant: aircraft.Variant, allocator: runtime.Allocator) -> (controls: aircraft.Controls, error: string) {
	file := variant.files[.Controls]
	if controls, error = aircraft.controls_read(plane.folder, file, allocator); error != "" { return }
	for control in controls.list {
		if _, taken := reflect.enum_from_name(Action, control.name); taken {
			return controls, fmt.tprintf("%s: controls.%s: all aircraft have this one, so it needs another name", file, control.name)
		}
	}
	return
}

// Puts them where they are at a start, with the engine on or off.
aircraft_controls_reset :: proc(plane: ^Aircraft_Model, running: bool) {
	for control, i in plane.controls.list {
		plane.targets[i] = control.running if running else control.start
		plane.values[i]  = plane.targets[i]
	}
	electrical.state_reset(plane.circuit, &plane.power)
}

// Moves the controls of the aircraft, and what depends on them. Call after `input.update`.
aircraft_controls_update :: proc(plane: ^Aircraft_Model, controls: ^input.State, dt: f64) {
	back := len(plane.controls.list)
	for control, i in plane.controls.list {
		target := &plane.targets[i]
		switch control.kind {
		case .Switch: if input.extra_pressed(controls, i) { target^ = 1 - target^ }
		case .Button: target^ = 1 if input.extra_down(controls, i) || plane.held == i else 0
		case .Lever:  target^ = input.extra_value(controls, i)
		case .Selector:
			if input.extra_pressed(controls, i)    { selector_step(control, target, 1) }
			if input.extra_pressed(controls, back) { selector_step(control, target, -1) }
			back += 1
			if control.returns && target^ == 1 && plane.held != i && !input.extra_down(controls, i) { selector_step(control, target, -1) }
		}
		step := dt / max(control.time, dt) if dt > 0 else 0
		plane.values[i] += clamp(target^ - plane.values[i], -step, step)
	}
	LEVER_TIME :: 0.3 // s
	for lever in BUILT_IN_LEVERS {
		n := built_in_control(plane, lever)
		plane.values[n] += clamp(plane.targets[n] - plane.values[n], -dt / LEVER_TIME, dt / LEVER_TIME)
	}
	if plane.powers.flaps >= 0 { plane.power.resting[plane.powers.flaps] = plane.motion.surfaces.flaps == plane.targets[built_in_control(plane, .Flaps)] }
	electrical.update(plane.circuit, &plane.power, plane.values, plane.motion.propeller_speed * 60 / math.TAU, dt)
	// The button of a tripped breaker pops out.
	for state, i in plane.power.switches {
		contact := plane.circuit.switches[i]
		if state.tripped && contact.control >= 0 { plane.targets[contact.control] = 1 if contact.opens else 0 }
	}
}

// To the next position, or the previous one with -1.
selector_step :: proc(control: aircraft.Control, target: ^f64, by: int) {
	last   := control.positions - 1
	target^ = f64(clamp(int(math.round(target^ * f64(last))) + by, 0, last)) / f64(last)
}

flight_controls :: proc(controls: ^input.State, last: flight.Controls, plane: ^Aircraft_Model) -> flight.Controls {
	SAME :: 0.001
	positions := plane.controls.flaps if plane != nil else aircraft.DEFAULT_FLAPS
	flaps     := last.flaps
	clicked := 0
	if plane != nil { clicked, plane.flaps_steps = plane.flaps_steps, 0 }
	if input.pressed(controls, Action.Flaps_Down) || clicked > 0 {
		for position in positions { if position > last.flaps + SAME { flaps = position; break } }
	}
	if input.pressed(controls, Action.Flaps_Up) || clicked < 0 {
		#reverse for position in positions { if position < last.flaps - SAME { flaps = position; break } }
	}

	parking := last.parking_brake
	if input.pressed(controls, Action.Parking_Brake) { parking = !parking }
	if plane != nil && plane.parking_clicked { parking, plane.parking_clicked = !parking, false }

	// Few devices have a brake for each side, so the rudder releases the opposite one. Aircraft with a caster need this to steer.
	brake := max(input.value(controls, Action.Brake), 0)
	yaw   := input.value(controls, Action.Yaw)
	now   := flight.Controls{
		pitch    = input.value(controls, Action.Pitch),
		roll     = input.value(controls, Action.Roll),
		yaw      = yaw,
		throttle = input.value(controls, Action.Throttle),
		trim     = input.value(controls, Action.Trim) * 2 - 1,
		brake_left  = max(brake * (1 - max(yaw, 0)), input.value(controls, Action.Brake_Left)),
		brake_right = max(brake * (1 - max(-yaw, 0)), input.value(controls, Action.Brake_Right)),
		parking_brake = parking,
		flaps    = flaps,
	}
	if plane != nil {
		now.flaps_stopped = plane.powers.flaps >= 0 && plane.power.loads[plane.powers.flaps].volts == 0
		now.starter       = plane.powers.starter >= 0 && plane.power.loads[plane.powers.starter].volts > 0
		for needed in plane.powers.engine {
			powered := false
			for load in needed { powered ||= plane.power.loads[load].volts > 0 }
			if !powered { now.engine_off = true }
		}
		// What moves with them in the cockpit.
		positions := [aircraft.Built_In]f64{
			.Flaps = flaps, .Parking_Brake = 1 if parking else 0, .Throttle = now.throttle, .Pitch = now.pitch, .Roll = now.roll, .Yaw = now.yaw, .Trim = now.trim,
			.Brake_Left = now.brake_left, .Brake_Right = now.brake_right,
		}
		for position, i in positions {
			n := built_in_control(plane, i)
			plane.targets[n] = position
			if i not_in BUILT_IN_LEVERS { plane.values[n] = position } // these take time, see `aircraft_controls_update`
		}
	}
	return now
}
