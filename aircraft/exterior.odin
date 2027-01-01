package aircraft

import "core:fmt"
import "core:os"
import "core:strings"

Exterior :: struct {
	model:  string, // path of the .glb, relative to the folder of the aircraft
	moving: []Moving_Part,
}

// An object of the model that turns with something else.
Moving_Part :: struct {
	object:  string, // its name in the model
	with:    Moves_With,
	name:    string, // of the surface or wheel in the airframe, or the control
	side:    f64,    // 1 is right, -1 is left, and 0 if it is not specified
	axis:    [3]f64, // in the axes of the object, see `Moving` in api.lua for its direction
	blurred: bool,   // when it turns fast
	angle:   f64,    // radians, when the control is at 1
}

Moves_With :: enum {
	Nothing,
	Surface,
	Wheel,    // rolls with it
	Steering, // the same wheel, but around the strut
	Propeller,
	Control,  // of the controls file
}

// `folder` is that of the aircraft, and `file` a path in it.
exterior_read :: proc(folder, file: string, allocator := context.allocator) -> (exterior: Exterior, error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {{name = "model", to = &exterior.model}, {name = "moving", to = Table{}}})
	if r.error == "" {
		if !path_allowed(exterior.model, ".glb") {
			fail(&r, "model", "must be a .glb file inside the aircraft directory, with / as the separator")
		} else if !os.is_file(fmt.tprintf("%s/%s", folder, exterior.model)) {
			fail(&r, "model", "is %s, which was not found", exterior.model)
		}
	}
	exterior.model = strings.clone(exterior.model, allocator)

	if enter(&r, "moving", optional = true) {
		objects := names(&r, 256)
		exterior.moving = make([]Moving_Part, len(objects), allocator)
		for object, i in objects {
			if !enter(&r, object) { break }
			part := &exterior.moving[i]
			part.object = strings.clone(object, allocator)
			surface, wheel, steering, control, axis, side: string
			propeller: bool
			fields(&r, {
				{name = "surface", to = &surface, optional = true},
				{name = "wheel", to = &wheel, optional = true},
				{name = "steering", to = &steering, optional = true},
				{name = "propeller", to = &propeller, optional = true},
				{name = "control", to = &control, optional = true},
				{name = "angle", to = Angle(&part.angle), low = -360, high = 360, optional = true},
				{name = "axis", to = &axis},
				{name = "side", to = &side, optional = true},
				{name = "blurred", to = &part.blurred, optional = true},
			})
			choices := 0
			for name, kind in ([?]string{surface, wheel, steering}) {
				if name == "" { continue }
				choices  += 1
				part.with = Moves_With(int(Moves_With.Surface) + kind)
				part.name = strings.clone(name, allocator)
			}
			if propeller { choices, part.with = choices + 1, .Propeller }
			if control != "" {
				choices, part.with = choices + 1, .Control
				part.name = strings.clone(control, allocator)
			}
			if choices != 1 { fail(&r, "", "must have one of surface, wheel, steering, propeller and control") }
			if part.with == .Control && part.angle == 0 { fail(&r, "angle", "is missing. It is how far the control turns it.") }
			if part.with != .Control && part.angle != 0 { fail(&r, "angle", "is only for controls") }
			if part.blurred && !propeller { fail(&r, "blurred", "is only for propellers") }
			switch axis {
			case "x":  part.axis = {1, 0, 0}
			case "y":  part.axis = {0, 1, 0}
			case "z":  part.axis = {0, 0, 1}
			case "-x": part.axis = {-1, 0, 0}
			case "-y": part.axis = {0, -1, 0}
			case "-z": part.axis = {0, 0, -1}
			case: fail(&r, "axis", "must be x, y or z, or -x, -y or -z for the opposite direction")
			}
			switch side {
			case "right": part.side = 1
			case "left":  part.side = -1
			case "":
			case: fail(&r, "side", "must be left or right")
			}
			leave(&r)
		}
		leave(&r)
	}
	return exterior, strings.clone(r.error, allocator)
}
