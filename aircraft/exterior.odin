package aircraft

import "core:fmt"
import "core:os"
import "core:strings"

Exterior :: struct {
	model:  string, // path of the .glb, relative to the folder of the aircraft
	moving: []Moving_Part,
}

// An object of the model that moves with a control surface.
Moving_Part :: struct {
	object:  string, // its name in the model
	surface: string, // that of the airframe
	side:    f64,    // 1 is right, -1 is left, and 0 if it is not specified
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
			surface, axis, side: string
			fields(&r, {{name = "surface", to = &surface}, {name = "axis", to = &axis}, {name = "side", to = &side, optional = true}})
			part.surface = strings.clone(surface, allocator)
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
