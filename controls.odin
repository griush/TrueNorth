package truenorth

import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strings"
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
	.Flaps_Down    = .Button,
	.Flaps_Up      = .Button,
	.Look_X        = .Axis,
	.Look_Y        = .Axis,
	.Look_Reset    = .Button,
	.Switch_Camera = .Button,
	.Restart       = .Button,
}

FLIGHT_ACTIONS :: bit_set[Action]{.Pitch, .Roll, .Yaw, .Throttle, .Trim, .Brake, .Brake_Left, .Brake_Right, .Flaps_Down, .Flaps_Up}

controls_create :: proc() -> ^input.State {
	controls := input.create(ACTION_KINDS)

	// Default profiles are loaded first, so that user profiles override them.
	controls_load(controls, "keyboard.ini", KEYBOARD)
	if folder, ok := folders.data(); ok { controls_load_folder(controls, fmt.tprintf("%s/devices", folder), keyboard = false) }
	if folder, ok := devices_folder(); ok { controls_load_folder(controls, folder, keyboard = true) }
	return controls
}

// Applies changes of data/devices. Unsaved changes to the bindings of joysticks and gamepads are discarded, but not those of the keyboard.
controls_reload_devices :: proc(controls: ^input.State) {
	input.listen_cancel(controls)
	for &profile, i in controls.profiles {
		if profile.ids[0] == {} { continue }
		clear(&profile.bindings) // the file may have been removed
		input.profile_changed(controls, i)
	}
	if folder, ok := folders.data(); ok { controls_load_folder(controls, fmt.tprintf("%s/devices", folder), keyboard = false) }
	if folder, ok := devices_folder(); ok { controls_load_folder(controls, folder, keyboard = false) }
}

// The directory is optional. Without `keyboard`, profiles of the keyboard are skipped.
@(private="file")
controls_load_folder :: proc(controls: ^input.State, folder: string, keyboard: bool) {
	files, err := os.read_all_directory_by_path(folder, context.temp_allocator)
	if err != nil { return }
	for file in files {
		if !strings.has_suffix(file.name, ".ini") { continue }
		data, read_err := os.read_entire_file(file.fullpath, context.temp_allocator)
		if read_err != nil {
			log.errorf("Cannot read %s: %v", file.fullpath, read_err)
			continue
		}
		if !keyboard && input.profile_id(string(data)) == {} { continue }
		controls_load(controls, file.fullpath, string(data))
	}
}

@(private="file")
controls_load :: proc(controls: ^input.State, name, text: string) {
	if error := input.profile_add(controls, text); error != "" { log.errorf("%s: %s", name, error) }
}

// Restores the default bindings, without saving. No effect for devices without a default profile.
controls_reset :: proc(controls: ^input.State, profile: input.Profile) {
	id := profile.ids[0]
	if id == {} {
		controls_load(controls, "keyboard.ini", KEYBOARD)
		return
	}
	folder, found := folders.data()
	if !found { return }
	files, _ := os.read_all_directory_by_path(fmt.tprintf("%s/devices", folder), context.temp_allocator)
	for file in files {
		if !strings.has_suffix(file.name, ".ini") { continue }
		data, err := os.read_entire_file(file.fullpath, context.temp_allocator)
		if err == nil && input.profile_id(string(data)) == id { controls_load(controls, file.name, string(data)) }
	}
}

controls_save :: proc(controls: ^input.State, profile: input.Profile) -> (ok: bool) {
	folder := devices_folder() or_return
	if err := os.make_directory_all(folder); err != nil && err != .Exist {
		log.errorf("Cannot create %s: %v", folder, err)
		return false
	}
	id   := profile.ids[0]
	name := "keyboard" if id == {} else fmt.tprintf("%04x-%04x", id.maker, id.product)
	path := fmt.tprintf("%s/%s.ini", folder, name)
	if err := os.write_entire_file(path, input.profile_text(controls, profile, context.temp_allocator)); err != nil {
		log.errorf("Cannot write %s: %v", path, err)
		return false
	}
	log.info("Saved", path)
	return true
}

// User profiles.
@(private="file")
devices_folder :: proc() -> (folder: string, ok: bool) {
	folder = folders.settings() or_return
	return fmt.tprintf("%s/devices", folder), true
}

flight_controls :: proc(controls: ^input.State, last: flight.Controls) -> flight.Controls {
	FLAPS_STEPS :: 3
	flaps := math.round(last.flaps * FLAPS_STEPS)
	if input.pressed(controls, Action.Flaps_Down) { flaps += 1 }
	if input.pressed(controls, Action.Flaps_Up)   { flaps -= 1 }

	// Few devices have a brake for each side, so the rudder releases the opposite one. Aircraft with a caster need this to steer.
	brake := max(input.value(controls, Action.Brake), 0)
	yaw   := input.value(controls, Action.Yaw)
	return {
		pitch    = input.value(controls, Action.Pitch),
		roll     = input.value(controls, Action.Roll),
		yaw      = yaw,
		throttle = input.value(controls, Action.Throttle),
		trim     = input.value(controls, Action.Trim) * 2 - 1,
		brake_left  = max(brake * (1 - max(yaw, 0)), input.value(controls, Action.Brake_Left)),
		brake_right = max(brake * (1 - max(-yaw, 0)), input.value(controls, Action.Brake_Right)),
		flaps    = clamp(flaps / FLAPS_STEPS, 0, 1),
	}
}
