package source

import "core:os"

/*
Where the bytes of a large file come from, when we only need some parts of it: the tiles of a region, or the models of a pack. Whoever reads
them doesn't know if that's a file, memory, or later the internet: servers can also send just a part of a file ("range requests"), so that
only needs another `read` here. And something that keeps what it got from there on the disk is again a source, which reads from another one.
*/
Source :: struct {
	size: u64,    // bytes
	data: rawptr, // whatever `read` needs

	// Fills all of `out`, or returns an error. It may take long, and several threads can call it at the same time. Call `read` below instead.
	read:  proc(source: Source, out: []u8, offset: u64) -> Error,
	close: proc(source: Source), // or nil
}

Source_Error :: enum {
	None,
	Outside,   // there is nothing at that place
	Too_Short, // it ended before it should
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
		for done := 0; done < len(out); { // it may stop halfway, and must then be continued
			n := os.read_at((^os.File)(source.data), out[done:], i64(offset) + i64(done)) or_return
			if n == 0 { return .Too_Short }
			done += n
		}
		return nil
	}
	return {size = u64(size), data = file, read = read_file, close = proc(source: Source) { os.close((^os.File)(source.data)) }}, nil
}

// `bytes` must stay there.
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

// Also fine if it was never opened.
close :: proc(source: ^Source) {
	if source.close != nil { source.close(source^) }
	source^ = {}
}
