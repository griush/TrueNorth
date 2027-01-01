package aircraft

import "core:fmt"
import "core:os"
import lua "vendor:lua/5.4"

Exterior :: struct {
	model: string, // path of the .glb, relative to the folder of the aircraft
}

// `folder` is that of the aircraft, and `file` a path in it.
exterior_read :: proc(folder, file: string, allocator := context.allocator) -> (exterior: Exterior, error: string) {
	text, err := os.read_entire_file(fmt.tprintf("%s/%s", folder, file), context.temp_allocator)
	if err != nil { return exterior, fmt.aprintf("Cannot read %s: %v", file, err, allocator = allocator) }
	script: Script
	defer script_destroy(&script)
	if error = script_open(&script, file, text, allocator); error != "" { return }

	L := script.state
	lua.pushnil(L)
	for lua.next(L, -2) != 0 {
		defer lua.pop(L, 1)
		key, named := script_string(L, -2, context.temp_allocator)
		if !named { return exterior, fmt.aprintf("%s: values without a name are not allowed", file, allocator = allocator) }
		switch key {
		case "model":
			ok: bool
			exterior.model, ok = script_string(L, -1, allocator)
			if !ok || !path_allowed(exterior.model, ".glb") {
				return exterior, fmt.aprintf("%s: model must be a .glb file inside the aircraft directory, with / as the separator", file, allocator = allocator)
			}
			if !os.is_file(fmt.tprintf("%s/%s", folder, exterior.model)) {
				return exterior, fmt.aprintf("%s: model: %s not found", file, exterior.model, allocator = allocator)
			}
		case: return exterior, fmt.aprintf("%s: %s is not a known field", file, key, allocator = allocator)
		}
	}
	if exterior.model == "" { error = fmt.aprintf("%s: model is missing", file, allocator = allocator) }
	return
}
