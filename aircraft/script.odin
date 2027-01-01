package aircraft

import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:strings"
import lua "vendor:lua/5.4"

/*
Sandbox for Lua files of third parties. They have no access to files, processes or other aircraft, and limited memory and time.

Lua reports errors with longjmp, which skips deferred statements. Therefore only `script_run` executes Lua code, in protected mode, and tables are
only read with functions that don't call metamethods.
*/
Script :: struct {
	state: ^lua.State,
	used:  int, // bytes
	limit: int, // bytes
}

@(private="file") MEMORY_LIMIT :: 64 * mem.Megabyte
@(private="file") INSTRUCTION_LIMIT :: 20_000_000 // about 0.1 s

// `setmetatable` is not available, as finalizers (__gc) run without the instruction limit. `load` and others could bypass the sandbox.
@(private="file", rodata)
REMOVED := [?]cstring{"collectgarbage", "dofile", "getmetatable", "load", "loadfile", "setmetatable", "warn"}

// `script` must not move afterwards. Free it with `script_destroy`, even if this fails.
script_create :: proc(script: ^Script) -> (ok: bool) {
	script^ = {limit = MEMORY_LIMIT}
	L := lua.newstate(allocate, script)
	if L == nil { return false }
	script.state = L

	lua.L_requiref(L, "_G",     lua.open_base,   1)
	lua.L_requiref(L, "math",   lua.open_math,   1)
	lua.L_requiref(L, "table",  lua.open_table,  1)
	lua.L_requiref(L, "utf8",   lua.open_utf8,   1)
	lua.L_requiref(L, "string", lua.open_string, 1)
	lua.pushnil(L)
	lua.setfield(L, -2, "dump")
	for name in REMOVED {
		lua.pushnil(L)
		lua.setglobal(L, name)
	}
	lua.settop(L, 0)
	return true
}

script_destroy :: proc(script: ^Script) {
	if script.state != nil { lua.close(script.state) }
	script^ = {}
}

// Creates the script, runs it, and leaves the table that it returns on the stack. Free it with `script_destroy`, even if this fails.
script_open :: proc(script: ^Script, name: string, text: []u8, allocator := context.allocator) -> (error: string) {
	if !script_create(script) { return fmt.aprint("Out of memory", allocator = allocator) }
	if error = script_run(script, name, text, allocator); error != "" { return }
	if lua.type(script.state, -1) != .TABLE { return fmt.aprintf("%s: must return a table", name, allocator = allocator) }
	return ""
}

/*
Runs a file, and leaves its result on the stack. `name` is the one in error messages. Afterwards the memory is no longer limited, as reading the result
happens outside of protected mode, where a failed allocation would abort the process.
*/
script_run :: proc(script: ^Script, name: string, text: []u8, allocator := context.allocator) -> (error: string) {
	L := script.state
	// "@" marks a file name. Mode "t" rejects bytecode, which isn't verified.
	chunk := strings.clone_to_cstring(fmt.tprintf("@%s", name), context.temp_allocator)
	status := lua.L_loadbuffer(L, raw_data(text), len(text), chunk, "t")
	if status == .OK {
		lua.sethook(L, out_of_time, {.COUNT}, INSTRUCTION_LIMIT)
		status = lua.Status(lua.pcall(L, 0, 1, 0))
		lua.sethook(L, nil, {}, 0)
	}
	script.limit = max(int)
	if status == .OK { return "" }
	if message, ok := script_string(L, -1, allocator); ok { return message }
	return fmt.aprintf("%s: error without a message", name, allocator = allocator)
}

// Only for actual strings, without conversion of numbers.
script_string :: proc(L: ^lua.State, index: c.int, allocator := context.allocator) -> (text: string, ok: bool) {
	if lua.type(L, index) != .STRING { return "", false }
	size: c.size_t
	bytes := lua.tolstring(L, index, &size)
	return strings.clone(string((cast([^]u8)bytes)[:size]), allocator), true
}

@(private="file")
allocate :: proc "c" (data: rawptr, old: rawptr, old_size, size: c.size_t) -> rawptr {
	script := cast(^Script)data
	before := int(old_size) if old != nil else 0 // for new blocks, `old_size` is the type of the object
	if size == 0 {
		libc.free(old)
		script.used -= before
		return nil
	}
	if int(size) > before && int(size) - before > script.limit - script.used { return nil }
	block := libc.realloc(old, size)
	if block != nil { script.used += int(size) - before }
	return block
}

@(private="file")
out_of_time :: proc "c" (L: ^lua.State, _: ^lua.Debug) {
	// From now on after every instruction, so that the script can't continue by catching the error.
	lua.sethook(L, out_of_time, {.COUNT}, 1)
	lua.L_where(L, 0)
	lua.pushstring(L, "the script takes too long")
	lua.concat(L, 2)
	lua.error(L)
}
