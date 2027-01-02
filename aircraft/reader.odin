package aircraft

import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import lua "vendor:lua/5.4"

/*
Reads nested tables of numbers. The current table is on top of the Lua stack.

After the first error, all procedures do nothing, so it only has to be checked once at the end. Messages contain the path of the field.
*/
@(private)
Reader :: struct {
	script:    Script,
	file:      string,
	path:      [dynamic]string, // names of the tables that were entered
	error:     string,
}

@(private)
Field :: struct {
	name:      string,
	to:        Target,
	low, high: f64,  // allowed range of numbers
	optional:  bool, // keeps the previous value
}

@(private)
Target :: union {
	^f64,
	^[3]f64,
	^bool,
	^string, // allocated with the temporary allocator
	Angle,
	Table,
}

@(private) Angle :: distinct ^f64  // degrees in Lua, and radians here
@(private) Table :: struct {} // only marks the name as known. Read it with `enter`.

// `r` must not move afterwards. Free it with `reader_destroy`, even if this fails.
@(private)
reader_open :: proc(r: ^Reader, folder, file: string) {
	r.file = file
	r.path = make([dynamic]string, context.temp_allocator)
	text, err := os.read_entire_file(fmt.tprintf("%s/%s", folder, file), context.temp_allocator)
	if err != nil {
		r.error = fmt.tprintf("Cannot read %s: %v", file, err)
		return
	}
	r.error = script_open(&r.script, file, text, context.temp_allocator)
}

@(private)
reader_destroy :: proc(r: ^Reader) { script_destroy(&r.script) }

// `name` is a field of the current table, or empty for the table itself.
@(private)
fail :: proc(r: ^Reader, name, format: string, args: ..any) {
	if r.error != "" { return }
	path := strings.join(r.path[:], ".", context.temp_allocator)
	dot  := "." if path != "" && name != "" else ""
	gap  := " " if path != "" || name != "" else ""
	r.error = fmt.tprintf("%s: %s%s%s%s%s", r.file, path, dot, name, gap, fmt.tprintf(format, ..args))
}

// Makes a field the current table, until `leave`. Returns false if it is absent, which is an error unless it is `optional`.
@(private)
enter :: proc(r: ^Reader, name: string, optional := false) -> (ok: bool) {
	if r.error != "" { return false }
	L := r.script.state
	lua.getfield(L, -1, strings.clone_to_cstring(name, context.temp_allocator))
	#partial switch lua.type(L, -1) {
	case .TABLE:
		append(&r.path, name)
		return true
	case .NIL: if !optional { fail(r, name, "is missing") }
	case:      fail(r, name, "must be a table")
	}
	lua.pop(L, 1)
	return false
}

// The same for an element of a list, from 1.
@(private)
enter_element :: proc(r: ^Reader, i: int) -> (ok: bool) {
	if r.error != "" { return false }
	L := r.script.state
	lua.rawgeti(L, -1, lua.Integer(i))
	if lua.type(L, -1) != .TABLE {
		lua.pop(L, 1)
		fail(r, fmt.tprint(i), "must be a table")
		return false
	}
	append(&r.path, fmt.tprint(i))
	return true
}

@(private)
leave :: proc(r: ^Reader) {
	lua.pop(r.script.state, 1)
	pop(&r.path)
}

// Reads the fields of the current table. Others are errors, as they are usually typos.
@(private)
fields :: proc(r: ^Reader, all: []Field) {
	if r.error != "" { return }
	L := r.script.state
	lua.pushnil(L)
	known: for lua.next(L, -2) != 0 {
		lua.pop(L, 1)
		key, named := script_string(L, -1, context.temp_allocator)
		if !named {
			fail(r, "", "must only have values with a name")
			return
		}
		for field in all { if field.name == key { continue known } }
		fail(r, key, "is not a known field")
		return
	}

	for field in all {
		if _, is_table := field.to.(Table); is_table { continue }
		lua.getfield(L, -1, strings.clone_to_cstring(field.name, context.temp_allocator))
		defer lua.pop(L, 1)
		if lua.type(L, -1) == .NIL {
			if field.optional { continue }
			fail(r, field.name, "is missing")
			return
		}
		switch to in field.to {
		case ^f64:
			value, ok := number(L, -1, field)
			if !ok { fail(r, field.name, "must be a number from %v to %v", field.low, field.high); return }
			to^ = value
		case Angle:
			value, ok := number(L, -1, field)
			if !ok { fail(r, field.name, "must be an angle from %v to %v degrees", field.low, field.high); return }
			(^f64)(to)^ = math.to_radians(value)
		case ^bool:
			if lua.type(L, -1) != .BOOLEAN { fail(r, field.name, "must be true or false"); return }
			to^ = bool(lua.toboolean(L, -1))
		case ^string:
			value, ok := script_string(L, -1, context.temp_allocator)
			if !ok || value == "" { fail(r, field.name, "must be a text"); return }
			to^ = value
		case ^[3]f64:
			ok := lua.type(L, -1) == .TABLE && lua.rawlen(L, -1) == 3
			for axis in 0..<3 {
				if !ok { break }
				lua.rawgeti(L, -1, lua.Integer(axis + 1))
				to[axis], ok = number(L, -1, field)
				lua.pop(L, 1)
			}
			if !ok { fail(r, field.name, "must be {{ x, y, z }}, each from %v to %v", field.low, field.high); return }
		case Table:
		}
	}
}

// Names in the current table, whose values must all be tables. Sorted, as the order in Lua is random.
@(private)
names :: proc(r: ^Reader, most: int) -> []string {
	if r.error != "" { return nil }
	L    := r.script.state
	list := make([dynamic]string, context.temp_allocator)
	lua.pushnil(L)
	for lua.next(L, -2) != 0 {
		is_table := lua.type(L, -1) == .TABLE
		lua.pop(L, 1)
		name, named := script_string(L, -1, context.temp_allocator)
		if !named || !is_table {
			fail(r, name, "must only have tables with a name" if !named else "must be a table")
			return nil
		}
		append(&list, name)
	}
	if len(list) > most { fail(r, "", "has %d entries, but at most %d are supported", len(list), most) }
	slice.sort(list[:])
	return list[:]
}

// Length of the list in the current table.
@(private)
count :: proc(r: ^Reader) -> int { return int(lua.rawlen(r.script.state, -1)) if r.error == "" else 0 }

// A text in the list that is the current table, from 1. Allocated with the temporary allocator.
@(private)
text_element :: proc(r: ^Reader, i: int) -> (text: string) {
	if r.error != "" { return "" }
	L := r.script.state
	lua.rawgeti(L, -1, lua.Integer(i))
	defer lua.pop(L, 1)
	ok: bool
	if text, ok = script_string(L, -1, context.temp_allocator); !ok || text == "" { fail(r, fmt.tprint(i), "must be a text") }
	return
}

// A number in the list that is the current table, from 1.
@(private)
element :: proc(r: ^Reader, i: int, low, high: f64) -> (value: f64) {
	if r.error != "" { return 0 }
	L := r.script.state
	lua.rawgeti(L, -1, lua.Integer(i))
	defer lua.pop(L, 1)
	ok: bool
	if value, ok = number(L, -1, {low = low, high = high}); !ok { fail(r, fmt.tprint(i), "must be a number from %v to %v", low, high) }
	return
}

@(private="file")
number :: proc(L: ^lua.State, index: c.int, field: Field) -> (value: f64, ok: bool) {
	if lua.type(L, index) != .NUMBER { return 0, false } // also excludes texts that look like numbers
	value = f64(lua.tonumber(L, index))
	return value, value >= field.low && value <= field.high // false for NaN
}
