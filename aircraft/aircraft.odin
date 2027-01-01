/*
Aircraft definitions, read from Lua files. api.lua documents their format.

An aircraft is a directory. Its aircraft.lua lists the files that describe it, and its variants, which replace some of them. This package is
independent of rendering and of the simulation.
*/
package aircraft

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import lua "vendor:lua/5.4"

ENTRY :: "aircraft.lua"

// Version of the Lua interface. Increase it for incompatible changes.
API :: 1

Aircraft :: struct {
	id:       string, // name of its directory
	folder:   string, // absolute path
	name:     string,
	variants: []Variant, // at least one, sorted by ID
}

Variant :: struct {
	id:    string,
	name:  string,
	files: [Part]string, // relative to the folder of the aircraft, or "" if it has none
}

Part :: enum { Airframe, Mass, Engine, Controls, Systems, Exterior, Interior }

// Field names in aircraft.lua.
@(rodata)
PART_NAMES := [Part]string{
	.Airframe = "airframe",
	.Mass     = "mass",
	.Engine   = "engine",
	.Controls = "controls",
	.Systems  = "systems",
	.Exterior = "exterior",
	.Interior = "interior",
}

/*
Reads the aircraft in `folder`. `error` is for its author, and empty on success.

The results have many small allocations and no destructor, so use an arena.
*/
aircraft_read :: proc(folder: string, allocator := context.allocator) -> (aircraft: Aircraft, error: string) {
	aircraft.folder = strings.clone(folder, allocator)
	aircraft.id     = aircraft.folder[strings.last_index_byte(aircraft.folder, '/') + 1:]
	aircraft.name   = aircraft.id // until it is known

	text, err := os.read_entire_file(fmt.tprintf("%s/%s", folder, ENTRY), context.temp_allocator)
	if err != nil { return aircraft, fmt.aprintf("Cannot read %s: %v", ENTRY, err, allocator = allocator) }
	error = entry_read(&aircraft, text, allocator)
	return
}

// Problems beyond the syntax are reported with the path of the field, as its line is not known.
@(private)
entry_read :: proc(aircraft: ^Aircraft, text: []u8, allocator := context.allocator) -> (error: string) {
	script: Script
	defer script_destroy(&script)
	if !script_create(&script) { return fmt.aprint("Out of memory", allocator = allocator) }
	if error = script_run(&script, ENTRY, text, allocator); error != "" { return }

	L := script.state
	if lua.type(L, -1) != .TABLE { return fmt.aprintf("%s: must return a table with the aircraft", ENTRY, allocator = allocator) }
	// Checked first, as the other fields depend on it.
	lua.getfield(L, -1, "api")
	if !lua.isinteger(L, -1) { return fmt.aprintf("%s: api must be the version of the interface, currently %d", ENTRY, API, allocator = allocator) }
	if version := lua.tointeger(L, -1); version != API {
		return fmt.aprintf("%s: api is %d, but this version of TrueNorth only supports %d", ENTRY, version, API, allocator = allocator)
	}
	lua.pop(L, 1)

	// The files of the aircraft are shared by all variants, regardless of the order of the fields.
	shared: Variant
	if error = fields_read(L, aircraft.folder, "", &shared, allocator); error != "" { return }
	if shared.name == "" { return fmt.aprintf("%s: name is missing", ENTRY, allocator = allocator) }
	aircraft.name = shared.name

	lua.getfield(L, -1, "variants")
	if lua.type(L, -1) != .TABLE { return fmt.aprintf("%s: variants must be a table", ENTRY, allocator = allocator) }
	variants := make([dynamic]Variant, allocator)
	lua.pushnil(L)
	for lua.next(L, -2) != 0 {
		id, ok := script_string(L, -2, allocator)
		if !ok { return fmt.aprintf("%s: variants must have names, such as variants.ng", ENTRY, allocator = allocator) }
		path := fmt.tprintf("variants.%s", id)
		if lua.type(L, -1) != .TABLE { return fmt.aprintf("%s: %s must be a table", ENTRY, path, allocator = allocator) }
		variant := Variant{id = id, files = shared.files}
		if error = fields_read(L, aircraft.folder, fmt.tprintf("%s.", path), &variant, allocator); error != "" { return }
		if variant.name == "" { return fmt.aprintf("%s: %s.name is missing", ENTRY, path, allocator = allocator) }
		append(&variants, variant)
		lua.pop(L, 1)
	}
	if len(variants) == 0 { return fmt.aprintf("%s: variants is empty, at least one is required", ENTRY, allocator = allocator) }
	slice.sort_by(variants[:], proc(a, b: Variant) -> bool { return a.id < b.id })
	aircraft.variants = variants[:]
	return
}

// Reads the name and the files from the table on top of the stack. `prefix` is the path of the table in messages, and empty for the whole aircraft.
@(private="file")
fields_read :: proc(L: ^lua.State, folder, prefix: string, variant: ^Variant, allocator := context.allocator) -> (error: string) {
	lua.pushnil(L)
	fields: for lua.next(L, -2) != 0 {
		defer lua.pop(L, 1)
		key, named := script_string(L, -2, context.temp_allocator)
		if !named { return fmt.aprintf("%s: %svalues without a name are not allowed", ENTRY, prefix, allocator = allocator) }
		if prefix == "" && (key == "api" || key == "variants") { continue }

		value, ok := script_string(L, -1, allocator)
		if key == "name" {
			if !ok || strings.trim_space(value) == "" { return fmt.aprintf("%s: %sname must be a text", ENTRY, prefix, allocator = allocator) }
			variant.name = value
			continue
		}
		for part_name, part in PART_NAMES {
			if key != part_name { continue }
			if !ok { return fmt.aprintf("%s: %s%s must be the path of a file", ENTRY, prefix, key, allocator = allocator) }
			if !path_allowed(value) {
				return fmt.aprintf("%s: %s%s is %q, but must be a .lua file inside the aircraft directory, with / as the separator", ENTRY, prefix, key, value, allocator = allocator)
			}
			if !os.is_file(fmt.tprintf("%s/%s", folder, value)) { return fmt.aprintf("%s: %s%s: %s not found", ENTRY, prefix, key, value, allocator = allocator) }
			variant.files[part] = value
			continue fields
		}
		return fmt.aprintf("%s: %s%s is not a known field", ENTRY, prefix, key, allocator = allocator)
	}
	return
}

// Relative paths without "..", which also rules out drive letters and backslashes, as they only work on Windows.
@(private)
path_allowed :: proc(path: string) -> bool {
	if !strings.has_suffix(path, ".lua") || strings.contains_any(path, "\\:\x00") { return false }
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == "" || part == "." || part == ".." { return false }
	}
	return true
}
