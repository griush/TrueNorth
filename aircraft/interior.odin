package aircraft

import "core:fmt"
import "core:os"
import "core:strings"

Interior :: struct {
	model:    string,   // path of the .glb, relative to the folder of the aircraft. Empty if there is none yet.
	eyes:     [3]f64,   // of the pilot
	replaces: []string, // objects of the exterior
	moving:   []Moving_Part,
}

// `folder` is that of the aircraft, and `file` a path in it.
interior_read :: proc(folder, file: string, allocator := context.allocator) -> (interior: Interior, error: string) {
	r: Reader
	defer reader_destroy(&r)
	reader_open(&r, folder, file)
	fields(&r, {
		{name = "model", to = &interior.model, optional = true},
		{name = "eyes", to = &interior.eyes, low = -100, high = 100},
		{name = "replaces", to = Table{}},
		{name = "moving", to = Table{}},
	})
	if interior.model != "" { model_check(&r, folder, interior.model) }
	interior.model = strings.clone(interior.model, allocator)
	if enter(&r, "replaces", optional = true) {
		interior.replaces = make([]string, count(&r), allocator)
		for &name, i in interior.replaces { name = strings.clone(text_element(&r, i + 1), allocator) }
		leave(&r)
	}
	interior.moving = moving_read(&r, allocator)
	if r.error == "" && interior.model == "" && len(interior.moving) > 0 { fail(&r, "moving", "needs a model") }
	return interior, strings.clone(r.error, allocator)
}

@(private)
model_check :: proc(r: ^Reader, folder, model: string) {
	if r.error != "" { return }
	if !path_allowed(model, ".glb") {
		fail(r, "model", "must be a .glb file inside the aircraft directory, with / as the separator")
	} else if !os.is_file(fmt.tprintf("%s/%s", folder, model)) {
		fail(r, "model", "is %s, which was not found", model)
	}
}
