package truenorth

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "folders"

/*
Installed aircraft: each is a directory in data/aircraft with an aircraft.lua, which is its entry point. They are independent of this repository.
*/
Installed_Aircraft :: struct {
	folder: string, // data/aircraft, which may not exist. Empty if there is no location for a data directory.
	names:  [dynamic]string, // of the directories, sorted
	listed: bool,
}

AIRCRAFT_ENTRY :: "aircraft.lua"

// Call once per frame. The directory is read each time the panel is opened.
installed_aircraft_update :: proc(installed: ^Installed_Aircraft, visible: bool) {
	if visible && !installed.listed { installed_aircraft_read(installed) }
	installed.listed = visible
}

installed_aircraft_destroy :: proc(installed: ^Installed_Aircraft) {
	for name in installed.names { delete(name) }
	delete(installed.names)
	delete(installed.folder)
	installed^ = {}
}

@(private="file")
installed_aircraft_read :: proc(installed: ^Installed_Aircraft) {
	installed_aircraft_destroy(installed)
	data, ok := folders.data_new()
	if !ok { return }
	installed.folder = fmt.aprintf("%s/aircraft", data)
	files, err := os.read_all_directory_by_path(installed.folder, context.temp_allocator)
	if err != nil { return } // the directory is optional
	for file in files {
		// Also follows symbolic links to directories.
		if os.is_file(fmt.tprintf("%s/%s/%s", installed.folder, file.name, AIRCRAFT_ENTRY)) { append(&installed.names, strings.clone(file.name)) }
	}
	slice.sort(installed.names[:])
}
