package aircraft

import "core:fmt"
import "core:os"
import "core:strings"
import "../flight"

Exterior :: struct {
	model:  string, // path of the .glb, relative to the folder of the aircraft
	moving: []Moving_Part,
}

// An object of the model that moves with a control surface.
Moving_Part :: struct {
	object:  string, // its name in the model
	control: flight.Control,
	side:    f64,    // 1 is right or center, and -1 is left
	axis:    [3]f64, // in the axes of the object. Around it, trailing edge down or right is a positive angle.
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
			control, axis, side: string
			fields(&r, {{name = "control", to = &control}, {name = "axis", to = &axis}, {name = "side", to = &side, optional = true}})
			part.control = control_named(control)
			if part.control == .None { fail(&r, "control", "must be aileron, elevator, rudder or flaps") }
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
				part.side = 1
				if part.control == .Aileron { fail(&r, "side", "is missing, ailerons need left or right") }
			case: fail(&r, "side", "must be left or right")
			}
			leave(&r)
		}
		leave(&r)
	}
	return exterior, strings.clone(r.error, allocator)
}

// .None if it doesn't exist.
@(private)
control_named :: proc(name: string) -> flight.Control {
	switch name {
	case "aileron":  return .Aileron
	case "elevator": return .Elevator
	case "rudder":   return .Rudder
	case "flaps":    return .Flaps
	}
	return .None
}
