package pack

import "base:runtime"
import "core:compress/deflate"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "../source"

/*
Makes packs, new ones or from another. Add everything, and then write it:

	b := builder_create()
	defer builder_destroy(&b)
	builder_add_pack(&b, old_pack) or_return
	add_gltf(&b, "tree.gltf") ...
	builder_write(&b, "trees.pack") or_return
*/
Builder :: struct {
	entries:   [dynamic]New_Entry,
	last_id:   u32,
	allocator: runtime.Allocator,
}

New_Entry :: struct {
	entry:              Entry, // without its texts and `offset`, which are decided when writing
	name, notice, tags: string,
	stored:             []u8,
}

@(require_results)
builder_create :: proc(allocator := context.allocator) -> Builder {
	return {entries = make([dynamic]New_Entry, allocator), allocator = allocator}
}

builder_destroy :: proc(b: ^Builder) {
	context.allocator = b.allocator
	for e in b.entries {
		delete(e.name)
		delete(e.notice)
		delete(e.tags)
		delete(e.stored)
	}
	delete(b.entries)
	b^ = {}
}

// `data` is what the reading side gets back. `block` is how many bytes belong together in it, see `_read`.
@(require_results)
builder_add :: proc(b: ^Builder, kind: Kind, name, notice: string, data: []u8, block: int, tags := "") -> (id: u32, err: Error) {
	context.allocator = b.allocator
	stored := _compress(data, block) or_return
	b.last_id += 1
	append(&b.entries, New_Entry{
		entry  = {id = b.last_id, kind = kind, block = u8(block), stored_size = u32(len(stored)), size = u32(len(data))},
		name   = strings.clone(name),
		notice = strings.clone(notice),
		tags   = strings.clone(tags),
		stored = stored,
	})
	return b.last_id, nil
}

// Everything in a pack, as it is. Only at the start, as things keep their ids.
@(require_results)
builder_add_pack :: proc(b: ^Builder, pack: Pack) -> Error {
	context.allocator = b.allocator
	assert(len(b.entries) == 0, "the ids of this pack could be in use")
	for e in pack.entries {
		stored := make([]u8, e.stored_size) or_return
		if err := source.read(pack.source, stored, e.offset); err != nil {
			delete(stored)
			return err
		}
		append(&b.entries, New_Entry{entry = e, name = strings.clone(text(pack, e.name)), notice = strings.clone(text(pack, e.notice)), tags = strings.clone(text(pack, e.tags)), stored = stored})
		b.last_id = max(b.last_id, e.id)
	}
	return nil
}

@(require_results)
builder_find :: proc(b: Builder, kind: Kind, name: string) -> (id: u32, found: bool) {
	for e in b.entries { if e.entry.kind == kind && e.name == name { return e.entry.id, true } }
	return
}

// Nothing is at `path` until it's complete. So this can also replace the pack that everything came from.
@(require_results)
builder_write :: proc(b: ^Builder, path: string) -> Error {
	texts := make([dynamic]u8, context.temp_allocator)
	known := make(map[string]Text, context.temp_allocator)
	add_text :: proc(texts: ^[dynamic]u8, known: ^map[string]Text, s: string) -> Text {
		if t, found := known[s]; found { return t }
		t := Text{u32(len(texts)), u32(len(s))}
		append(texts, s)
		known[s] = t
		return t
	}
	index  := make([]Entry, len(b.entries), context.temp_allocator) or_return
	offset := u64(size_of(Header))
	for e, i in b.entries {
		index[i]        = e.entry
		index[i].name   = add_text(&texts, &known, e.name)
		index[i].notice = add_text(&texts, &known, e.notice)
		index[i].tags   = add_text(&texts, &known, e.tags)
		index[i].offset = offset
		offset += u64(len(e.stored))
	}
	header := Header{magic = MAGIC, version = VERSION, entry_count = u32(len(index)), texts_size = u32(len(texts)), index_offset = offset}

	unfinished := strings.concatenate({path, ".unfinished"}, context.temp_allocator)
	file := os.create(unfinished) or_return
	write_all :: proc(file: ^os.File, b: ^Builder, header: ^Header, index: []Entry, texts: []u8) -> Error {
		write :: proc(file: ^os.File, bytes: []u8) -> Error {
			for done := 0; done < len(bytes); { done += os.write(file, bytes[done:]) or_return }
			return nil
		}
		write(file, mem.ptr_to_bytes(header)) or_return
		for e in b.entries { write(file, e.stored) or_return }
		write(file, slice.to_bytes(index)) or_return
		return write(file, texts)
	}
	write_err := write_all(file, b, &header, index, texts[:])
	close_err := os.close(file)
	if write_err != nil || close_err != nil {
		os.remove(unfinished)
		return write_err if write_err != nil else close_err
	}
	os.rename(unfinished, path) or_return
	return nil
}

// All first bytes of the blocks, then all second ones... The opposite of what `_read` does.
@(private)
_compress :: proc(data: []u8, block: int, allocator := context.allocator) -> (stored: []u8, err: Error) {
	split := make([]u8, len(data)) or_return
	defer delete(split)
	count := len(data) / block
	for i in 0..<count * block { split[i % block * count + i / block] = data[i] }
	copy(split[count * block:], data[count * block:])

	out := make([dynamic]u8, allocator) or_return
	if deflate_err := deflate.compress_raw_to_dynamic(&out, split, .Best); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

// A model with parts of all versions one after another, as in Model_Header. `header` gets its counts from the slices.
@(private)
_model_bytes :: proc(header: Model_Header, vertices: []Vertex, indices: []u32, versions: []Version, parts: []Part, allocator: runtime.Allocator) -> []u8 {
	header := header
	header.vertex_count,  header.index_count = u32(len(vertices)), u32(len(indices))
	header.version_count, header.part_count  = u32(len(versions)), u32(len(parts))
	data := make([dynamic]u8, allocator)
	append(&data, ..mem.ptr_to_bytes(&header))
	append(&data, ..slice.to_bytes(vertices))
	append(&data, ..slice.to_bytes(indices))
	append(&data, ..slice.to_bytes(versions))
	append(&data, ..slice.to_bytes(parts))
	return data[:]
}
