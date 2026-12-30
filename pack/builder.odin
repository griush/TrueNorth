package pack

import "base:runtime"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "../source"

/*
Creates packs, empty or based on an existing one. Add all entries, then write the file:

	b := builder_create()
	defer builder_destroy(&b)
	builder_add_pack(&b, old_pack) or_return
	add_gltf(&b, "tree.gltf") ...
	builder_write(&b, "my.pack") or_return
*/
Builder :: struct {
	entries:   [dynamic]New_Entry,
	last_id:   u32,
	allocator: runtime.Allocator,
}

New_Entry :: struct {
	entry:              Entry, // without strings and `offset`, which are assigned on write
	name, notice, tags: string,
	stored:             []u8,
}

@(require_results)
builder_create :: proc(allocator := context.allocator) -> Builder {
	return {entries = make([dynamic]New_Entry, allocator), allocator = allocator}
}

builder_destroy :: proc(b: ^Builder) {
	for e in b.entries { _entry_delete(e, b.allocator) }
	delete(b.entries)
	b^ = {}
}

// `data` is the uncompressed content. `block` is the element size for byte shuffling, see `_read`.
@(require_results)
builder_add :: proc(b: ^Builder, kind: Kind, name, notice: string, data: []u8, block: int, tags := "") -> (id: u32, err: Error) {
	context.allocator = b.allocator
	stored := _compress(data, block) or_return
	// Deduplicated, as models by the same author often share materials and textures.
	if kind != .Model {
		for e in b.entries {
			if e.entry.kind == kind && int(e.entry.size) == len(data) && int(e.entry.block) == block && e.notice == notice && string(e.stored) == string(stored) {
				delete(stored)
				return e.entry.id, nil
			}
		}
	}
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

// Copies all entries of a pack unmodified. Must be called first, as entry IDs are preserved.
@(require_results)
builder_add_pack :: proc(b: ^Builder, pack: Pack) -> Error {
	context.allocator = b.allocator
	assert(len(b.entries) == 0, "entry IDs of this pack may collide")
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

// Changes the name and tags of an entry. Names are unique per entry kind.
@(require_results)
builder_change :: proc(b: ^Builder, id: u32, name, tags: string) -> Problem {
	if name == "" { return "the name is empty" }
	for &e in b.entries {
		if e.entry.id != id { continue }
		if other, exists := builder_find(b^, e.entry.kind, name); exists && other != id { return fmt.tprintf("the name %q is already in use", name) }
		delete(e.name, b.allocator)
		delete(e.tags, b.allocator)
		e.name = strings.clone(name, b.allocator)
		e.tags = strings.clone(tags, b.allocator)
		return nil
	}
	return "entry not found"
}

// Also removes dependencies without other references, such as the textures of a tree. `pack` is the source of all entries in `b`. Entries with a common
// dependency must be removed in one call.
@(require_results)
builder_remove :: proc(b: ^Builder, pack: Pack, ids: ..u32) -> Problem {
	for id in ids { if _, exists := pack.by_id[id]; !exists { return "entry not found" } }
	needs := make(map[u32][]u32, context.temp_allocator)
	users := make(map[u32]int, context.temp_allocator)
	for e in pack.entries {
		list, err := _needs(pack, e)
		if err != nil { return fmt.tprintf("cannot read %q: %v", text(pack, e.name), err) }
		needs[e.id] = list
		for n in list { users[n] += 1 }
	}
	for id in ids { if users[id] > 0 { return "it is referenced by another entry" } }

	gone := make([dynamic]u32, context.temp_allocator)
	append(&gone, ..ids)
	for i := 0; i < len(gone); i += 1 {
		for n in needs[gone[i]] {
			users[n] -= 1
			if users[n] == 0 { append(&gone, n) }
		}
	}
	#reverse for e, i in b.entries {
		if !slice.contains(gone[:], e.entry.id) { continue }
		_entry_delete(e, b.allocator)
		ordered_remove(&b.entries, i)
	}
	return nil
}

// Dependencies of an entry, without duplicates: the materials of a model, or the textures of a material.
@(private="file")
_needs :: proc(pack: Pack, e: Entry) -> (ids: []u32, err: Error) {
	list := make([dynamic]u32, context.temp_allocator)
	switch e.kind {
	case .Model:
		model := read_model(pack, e.id) or_return
		defer delete(model.data)
		for part in model.parts { if !slice.contains(list[:], part.material) { append(&list, part.material) } }
	case .Material:
		material := read_material(pack, e.id) or_return
		append(&list, material.color)
		if material.normal != 0 { append(&list, material.normal) }
		if material.orm != 0 { append(&list, material.orm) }
	case .Texture:
	}
	return list[:], nil
}

@(private="file")
_entry_delete :: proc(e: New_Entry, allocator: runtime.Allocator) {
	delete(e.name, allocator)
	delete(e.notice, allocator)
	delete(e.tags, allocator)
	delete(e.stored, allocator)
}

// The file is written to a temporary path and renamed on completion, so it can replace the source pack.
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

// Byte shuffle: groups the n-th bytes of all elements. Inverse of the unshuffle in `_read`.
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

// A model with the parts of all LODs in sequence, see Model_Header. The counts in `header` are derived from the slices.
@(private)
_model_bytes :: proc(header: Model_Header, vertices: []Vertex, indices: []u32, versions: []Version, parts: []Part, clusters: []Cluster, triangles: []u32, allocator: runtime.Allocator) -> []u8 {
	header := header
	header.vertex_count,  header.index_count = u32(len(vertices)), u32(len(indices))
	header.version_count, header.part_count  = u32(len(versions)), u32(len(parts))
	header.cluster_count, header.triangle_count = u32(len(clusters)), u32(len(triangles))
	data := make([dynamic]u8, allocator)
	append(&data, ..mem.ptr_to_bytes(&header))
	append(&data, ..slice.to_bytes(vertices))
	append(&data, ..slice.to_bytes(indices))
	append(&data, ..slice.to_bytes(versions))
	append(&data, ..slice.to_bytes(parts))
	append(&data, ..slice.to_bytes(clusters))
	append(&data, ..slice.to_bytes(triangles))
	return data[:]
}
