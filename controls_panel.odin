package fsim

import "core:fmt"
import "forge:debug_ui"
import "forge:input"
import mu "vendor:microui"

// Shows what every device is doing, and changes what it controls.
controls_panel :: proc(ui: ^debug_ui.State, controls: ^input.State) {
	// The window ends together with this block, so everything in it must be inside.
	if mu.window(&ui.ctx, "Controls", {380, 20, 460, 670}, {.NO_CLOSE}) {
		actions_section(ui, controls)
		for slot in 0..<len(controls.slots) { device_section(ui, controls, slot) }
	}
}

@(private="file")
actions_section :: proc(ui: ^debug_ui.State, controls: ^input.State) {
	ctx := &ui.ctx
	if .ACTIVE in mu.header(ctx, "Actions", {.EXPANDED}) {
		for action, a in controls.actions {
			mu.layout_row(ctx, {110, 100, 130, -1})
			mu.label(ctx, action.name)
			debug_ui.bar(ui, action.value, -1 if action.kind == .Axis else 0, 1)

			// Who has it now.
			owner_text := ""
			if owner, owned := action.owner.?; owned {
				profile := controls.profiles[controls.slots[owner.slot].profile]
				owner_text = input.binding_sources(profile, profile.bindings[owner.binding])
			}
			listening := controls.listening
			if listening.stage != .No && listening.action == a {
				owner_text = "now the opposite" if listening.stage == .Negative else "move or press it"
			}
			mu.label(ctx, owner_text)

			mu.push_id(ctx, uintptr(a + 1))
			if listening.stage != .No && listening.action == a {
				if .SUBMIT in mu.button(ctx, "Cancel") { input.listen_cancel(controls) }
			} else if .SUBMIT in mu.button(ctx, "Bind") {
				input.listen(controls, a)
			}
			mu.pop_id(ctx)
		}
		mu.layout_row(ctx, {-1})
	}
}

@(private="file")
device_section :: proc(ui: ^debug_ui.State, controls: ^input.State, s: int) {
	ctx  := &ui.ctx
	slot := controls.slots[s]
	if slot.profile < 0 { return }
	mu.push_id(ctx, uintptr(1000 + s))
	defer mu.pop_id(ctx)

	profile := &controls.profiles[slot.profile]
	mu.layout_row(ctx, {-1})
	if .ACTIVE not_in mu.header(ctx, profile.name, {.EXPANDED} if s != input.KEYBOARD else {}) { return }
	if s != input.KEYBOARD {
		debug_ui.value(ui, "Device", "%04x:%04x", slot.device.maker, slot.device.product)
		device_state(ui, profile^, slot)
	}

	removed := -1
	for &binding, b in profile.bindings {
		mu.push_id(ctx, uintptr(b + 1))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {110, -70, -1})
		mu.label(ctx, controls.actions[binding.action].name)
		mu.label(ctx, input.binding_sources(profile^, binding))
		if .SUBMIT in mu.button(ctx, "Remove") { removed = b }
		if controls.actions[binding.action].kind != .Button {
			debug_ui.slider(ui, "    dead zone", &binding.deadzone, 0, 0.5)
			debug_ui.slider(ui, "    curve", &binding.curve, 0.5, 4, "%.2f")
		}
	}
	if removed >= 0 { input.unbind(controls, slot.profile, profile.bindings[removed].action) }

	mu.layout_row(ctx, {110, 110})
	if .SUBMIT in mu.button(ctx, "Save") { controls_save(controls, profile^) }
	if .SUBMIT in mu.button(ctx, "Defaults") { controls_reset(controls, profile^) }
}

// Every part of a device, whether something uses it or not. To find out which number is what.
@(private="file")
device_state :: proc(ui: ^debug_ui.State, profile: input.Profile, slot: input.Slot) {
	device := slot.device
	mu.layout_row(&ui.ctx, {110, 100, 110, -1})
	for axis in 0..<device.axis_count {
		mu.label(&ui.ctx, fmt.tprintf("%d %s", axis, input.part_name(profile, {kind = .Axis, index = axis})))
		debug_ui.bar(ui, f64(device.axes[axis]), -1, 1)
	}
	mu.layout_row(&ui.ctx, {-1})

	buttons := ""
	for button in device.buttons {
		name := input.part_name(profile, {kind = .Button, index = button})
		buttons = fmt.tprintf("%s %d (%s)", buttons, button, name)
	}
	debug_ui.value(ui, "Buttons", "%s", buttons)
	for hat in 0..<device.hat_count { debug_ui.value(ui, fmt.tprintf("Hat %d", hat), "%d %d", device.hats[hat].x, device.hats[hat].y) }
}
