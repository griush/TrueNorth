package source

import "core:os"

/*
Random access to a large file of which only parts are needed, such as region tiles or pack entries. Abstracts the backing storage: a file, memory, or
in the future HTTP range requests. A disk cache can be implemented as a source that wraps another one.
*/
Source :: struct {
	size: u64,    // bytes
	data: rawptr, // implementation state

	// Fills all of `out`, or returns an error. Blocking and thread-safe. Use the procedure `read` below instead.
	read:  proc(source: Source, out: []u8, offset: u64) -> Error,
	close: proc(source: Source), // or nil
}

Source_Error :: enum {
	None,
	Outside,   // out of range
	Too_Short, // unexpected end of file
}

Error :: union #shared_nil {
	Source_Error,
	os.Error,
}

@(require_results)
open_file :: proc(path: string) -> (source: Source, err: Error) {
	file := os.open(path) or_return
	size, size_err := os.file_size(file)
	if size_err != nil {
		os.close(file)
		return {}, size_err
	}
	read_file :: proc(source: Source, out: []u8, offset: u64) -> Error {
		for done := 0; done < len(out); { // handles partial reads
			n := os.read_at((^os.File)(source.data), out[done:], i64(offset) + i64(done)) or_return
			if n == 0 { return .Too_Short }
			done += n
		}
		return nil
	}
	return {size = u64(size), data = file, read = read_file, close = proc(source: Source) { os.close((^os.File)(source.data)) }}, nil
}

// `bytes` must outlive the source.
@(require_results)
from_memory :: proc(bytes: []u8) -> Source {
	read_memory :: proc(source: Source, out: []u8, offset: u64) -> Error {
		copy(out, ([^]u8)(source.data)[offset:source.size])
		return nil
	}
	return {size = u64(len(bytes)), data = raw_data(bytes), read = read_memory}
}

@(require_results)
read :: proc(source: Source, out: []u8, offset: u64) -> Error {
	if offset > source.size || u64(len(out)) > source.size - offset { return .Outside }
	if len(out) == 0 { return nil }
	return source.read(source, out, offset)
}

// No effect on a zero value.
close :: proc(source: ^Source) {
	if source.close != nil { source.close(source^) }
	source^ = {}
}
