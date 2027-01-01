package truenorth

import "aircraft"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "folders"

/*
Installed aircraft: each is a directory in data/aircraft with an aircraft.lua, which is its entry point. They are independent of this repository.
*/
Installed_Aircraft :: struct {
	folder: string, // data/aircraft, which may not exist. Empty if there is no location for a data directory.
	list:   []Installed_Entry, // sorted by directory
	listed: bool,
	arena:  virtual.Arena, // of all the above
}

Installed_Entry :: struct {
	using aircraft: aircraft.Aircraft,
	error:          string, // empty if it is valid
}

// Call once per frame. The files are read each time the panel is opened.
installed_aircraft_update :: proc(installed: ^Installed_Aircraft, visible: bool) {
	if visible && !installed.listed { installed_aircraft_read(installed) }
	installed.listed = visible
}

installed_aircraft_destroy :: proc(installed: ^Installed_Aircraft) {
	virtual.arena_destroy(&installed.arena)
	installed^ = {}
}

@(private="file")
installed_aircraft_read :: proc(installed: ^Installed_Aircraft) {
	installed_aircraft_destroy(installed)
	data, ok := folders.data_new()
	if !ok { return }
	allocator := virtual.arena_allocator(&installed.arena)
	installed.folder = fmt.aprintf("%s/aircraft", data, allocator = allocator)
	files, err := os.read_all_directory_by_path(installed.folder, context.temp_allocator)
	if err != nil { return } // the directory is optional
	list := make([dynamic]Installed_Entry, allocator)
	for file in files {
		folder := fmt.tprintf("%s/%s", installed.folder, file.name)
		if !os.is_file(fmt.tprintf("%s/%s", folder, aircraft.ENTRY)) { continue } // also follows symbolic links to directories
		entry: Installed_Entry
		entry.aircraft, entry.error = aircraft.aircraft_read(folder, allocator)
		append(&list, entry)
	}
	slice.sort_by(list[:], proc(a, b: Installed_Entry) -> bool { return a.id < b.id })
	installed.list = list[:]
}
