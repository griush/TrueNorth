package truenorth

import "aircraft"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "folders"
import "forge:gpu"
import "forge:input"

/*
Installed aircraft: each is a directory in data/aircraft with an aircraft.lua, which is its entry point. They are independent of this repository.
*/
Installed_Aircraft :: struct {
	folder: string, // data/aircraft, which may not exist. Empty if there is no location for a data directory.
	list:   []Installed_Entry, // sorted by directory
	listed: bool,
	error:  string, // of the last selection
	arena:  virtual.Arena, // of all the above

	wanted: struct { aircraft, variant: int, ok: bool }, // selected in the panel, as indices
	model:  ^Aircraft_Model, // of the selected aircraft, or nil
}

Installed_Entry :: struct {
	using aircraft: aircraft.Aircraft,
	error:          string, // empty if it is valid
}

// Loaded at the start, if installed.
@(private="file") DEFAULT_AIRCRAFT :: [2]string{"diamond-da40", "ng"}

// Selects the default aircraft, which the next update loads. Without it, there is none until one is selected in the panel.
installed_aircraft_select_default :: proc(installed: ^Installed_Aircraft) {
	installed_aircraft_read(installed)
	for entry, i in installed.list {
		if entry.error != "" || entry.id != DEFAULT_AIRCRAFT[0] { continue }
		for variant, v in entry.variants { if variant.id == DEFAULT_AIRCRAFT[1] { installed.wanted = {i, v, true} } }
	}
}

/*
Call once per frame, not during command recording. The files are read each time the panel is opened. If the selected one can't be loaded,
the previous one remains.
*/
installed_aircraft_update :: proc(installed: ^Installed_Aircraft, visible: bool, device: ^gpu.Device, loader: ^Loader, sim: ^Simulation, controls: ^input.State) {
	if visible && !installed.listed { installed_aircraft_read(installed) }
	installed.listed = visible
	if !installed.wanted.ok { return }

	wanted := installed.wanted
	installed.wanted = {}
	entry := installed.list[wanted.aircraft]
	model, error := aircraft_model_load(device, loader, entry.aircraft, entry.variants[wanted.variant])
	installed.error = strings.clone(error, virtual.arena_allocator(&installed.arena))
	if error != "" {
		log.errorf("Cannot load the aircraft %s: %s", entry.id, error)
		return
	}
	// Before the previous one is freed, as the simulation refers to its names.
	if model.has_design { simulation_set_aircraft(sim, model.design, model.powers.starter >= 0) } else { simulation_remove_aircraft(sim) }
	gpu.device_wait_idle(device)
	aircraft_model_destroy(device, installed.model)
	installed.model = model
	installed.error = strings.clone(controls_open(controls, model), virtual.arena_allocator(&installed.arena))
}

// The GPU must be idle.
installed_aircraft_destroy :: proc(installed: ^Installed_Aircraft, device: ^gpu.Device) {
	aircraft_model_destroy(device, installed.model)
	virtual.arena_destroy(&installed.arena)
	installed^ = {}
}

@(private="file")
installed_aircraft_read :: proc(installed: ^Installed_Aircraft) {
	virtual.arena_destroy(&installed.arena)
	installed^ = {model = installed.model}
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
