package pack

import "base:runtime"
import "core:compress/deflate"
import "core:mem"
import "core:os"

/*
A pack is one file with many models, and the materials and textures that they use:

	Header
	the data of each entry, compressed one by one
	Entry for each of those
	the texts: their names, and who made them

All numbers are little-endian. Opening a pack only reads the last two parts, so that a large one takes no time or memory until something in it
is used. To change one, write a new file, with the data of what stays the same copied as it is, and then replace the old one.

Things in a pack refer to each other by the `id` of their entry, never by its place. So others can come and go. 0 is nothing.
To make one, see builder.odin, and import.odin for models from other programs.
*/

MAGIC   :: [4]u8{'F', 'S', 'P', 'K'}
VERSION :: 1 // increase with every change of the format

Header :: struct #packed {
	magic:        [4]u8,
	version:      u32,
	entry_count:  u32,
	texts_size:   u32, // bytes, right after the entries
	index_offset: u64, // of the entries, from the start of the file
	_:            u64,
}

Kind :: enum u8 { Model, Material, Texture }

Entry :: struct #packed {
	id:          u32,
	kind:        Kind,
	block:       u8, // how its bytes are arranged, see `_read`
	_:           u16,
	name:        Text,
	notice:      Text, // who made it, and its license. Whoever uses it must show this.
	tags:        Text, // words that say what it is, with spaces in between. Of plants, also where they grow: see package vegetation.
	stored_size: u32,  // compressed, in bytes
	size:        u32,
	offset:      u64,  // from the start of the file
}

Text :: struct #packed { offset, size: u32 } // bytes, from the start of the texts

/*
A model has versions with fewer and fewer triangles, for further away. Each is made of parts, and a part is all triangles with the same material.
Its data is:

	Model_Header
	Vertex for each corner
	three numbers of u32 for each triangle, which are vertices
	Version for each version
	Part for each part
*/
Model_Header :: struct #packed {
	version_count, part_count:  u32,
	vertex_count,  index_count: u32,
	low, size: [3]f32, // the box around it, in meters. x is right, y is forward and z is up, and it stands on z = 0.
	_:         u64,    // to make it as large as 3 vertices
}

Version :: struct #packed { first_part, part_count: u32 }

Part :: struct #packed {
	material:                 u32, // id
	first_index, index_count: u32,
	uv_low, uv_size:          [2]f32,
}

// Everything is a fraction from 0 to 65535, to keep it small.
Vertex :: struct #packed {
	position: [3]u16, // in the box of the model
	open:     u16,    // how much light gets there: less in the middle of a tree
	normal:   [2]u16, // which way it faces, see `unfold` in shaders/model.slang
	uv:       [2]u16, // between those of the part
}

// Of a model, or of the ground. The ground has no holes, so there the alpha of `color` is how high each point is, from 0 to 1.
Material :: struct #packed {
	color, normal: u32,    // ids of textures. `normal` can be 0.
	cut:           f32,    // if not 0, it has holes where the alpha of `color` is less than this. For leaves.
	average:       [3]f32, // of `color`, linear
	repeats:       f32,    // of the ground: how often it repeats in 19 m, only powers of 2. 0 for models, as those say it themselves.
	largest:       f32,    // of the ground: how many times it may become 4 times as large, for seeing it from far away
}

Texture_Header :: struct #packed {
	format:        Texture_Format,
	width, height: u32,
	mipmaps:       u32,
}

// Compressed for the graphics card, in blocks of 4 x 4 pixels.
Texture_Format :: enum u32 {
	BC1, // colors, 8 bytes for each block
	BC3, // with alpha, 16 bytes
	BC5, // x and y of normals, 16 bytes
}

MAX_TEXTURE :: 8192

Error :: union #shared_nil {
	Pack_Error,
	os.Error,
	runtime.Allocator_Error,
	deflate.Error,
}

Pack_Error :: enum {
	None,
	Not_A_Pack,
	Wrong_Version,
	Corrupt,
	Not_Found,
}

Pack :: struct {
	file:    ^os.File,
	entries: []Entry,
	texts:   []u8,
	by_id:   map[u32]int, // place in `entries`
}

@(require_results)
open :: proc(path: string, allocator := context.allocator) -> (pack: Pack, err: Error) {
	pack.file = os.open(path) or_return
	defer if err != nil { close(&pack, allocator) }
	size := u64(os.file_size(pack.file) or_return)

	header: Header
	if size < size_of(Header) { return pack, .Not_A_Pack }
	_read_at(pack.file, mem.ptr_to_bytes(&header), 0) or_return
	if header.magic != MAGIC { return pack, .Not_A_Pack }
	if header.version != VERSION { return pack, .Wrong_Version }

	index := u64(header.entry_count) * size_of(Entry)
	if header.index_offset > size || index + u64(header.texts_size) > size - header.index_offset { return pack, .Corrupt }
	pack.entries = make([]Entry, header.entry_count, allocator) or_return
	pack.texts   = make([]u8, header.texts_size, allocator) or_return
	if index > 0 { _read_at(pack.file, mem.slice_to_bytes(pack.entries), i64(header.index_offset)) or_return }
	if len(pack.texts) > 0 { _read_at(pack.file, pack.texts, i64(header.index_offset + index)) or_return }

	pack.by_id = make(map[u32]int, len(pack.entries), allocator)
	for e, i in pack.entries {
		for t in ([]Text{e.name, e.notice, e.tags}) {
			if u64(t.offset) + u64(t.size) > u64(len(pack.texts)) { return pack, .Corrupt }
		}
		if e.id == 0 || e.id in pack.by_id || e.kind > max(Kind) || e.block == 0 { return pack, .Corrupt }
		if e.offset > size || u64(e.stored_size) > size - e.offset { return pack, .Corrupt }
		pack.by_id[e.id] = i
	}
	return
}

close :: proc(pack: ^Pack, allocator := context.allocator) {
	if pack.file != nil { os.close(pack.file) }
	delete(pack.entries, allocator)
	delete(pack.texts, allocator)
	delete(pack.by_id)
	pack^ = {}
}

// Valid until the pack is closed.
text :: proc(pack: Pack, t: Text) -> string {
	return string(pack.texts[t.offset:][:t.size])
}

find :: proc(pack: Pack, kind: Kind, name: string) -> (id: u32, found: bool) {
	for e in pack.entries { if e.kind == kind && text(pack, e.name) == name { return e.id, true } }
	return
}

// What `read_model` returns. The slices are parts of `data`, which must be deleted.
Model :: struct {
	using header: Model_Header,
	data:         []u8,
	vertices:     []Vertex,
	indices:      []u32,
	versions:     []Version,
	parts:        []Part,
}

@(require_results)
read_model :: proc(pack: Pack, id: u32, allocator := context.allocator) -> (model: Model, err: Error) {
	entry := _find(pack, id, .Model) or_return
	model.data = _read(pack, entry, allocator) or_return
	defer if err != nil { delete(model.data, allocator); model = {} }

	if len(model.data) < size_of(Model_Header) { return model, .Corrupt }
	h := (^Model_Header)(raw_data(model.data))^
	vertices := size_of(Model_Header) // where each begins
	indices  := vertices + int(h.vertex_count)  * size_of(Vertex)
	versions := indices  + int(h.index_count)   * size_of(u32)
	parts    := versions + int(h.version_count) * size_of(Version)
	if parts + int(h.part_count) * size_of(Part) != len(model.data) || h.version_count == 0 { return model, .Corrupt }
	model.header   = h
	model.vertices = ([^]Vertex)(raw_data(model.data[vertices:]))[:h.vertex_count]
	model.indices  = ([^]u32)(raw_data(model.data[indices:]))[:h.index_count]
	model.versions = ([^]Version)(raw_data(model.data[versions:]))[:h.version_count]
	model.parts    = ([^]Part)(raw_data(model.data[parts:]))[:h.part_count]

	// The graphics card doesn't check any of this, so a broken file would crash the whole game.
	for v in model.versions {
		if u64(v.first_part) + u64(v.part_count) > u64(len(model.parts)) { return model, .Corrupt }
	}
	for p in model.parts {
		if u64(p.first_index) + u64(p.index_count) > u64(len(model.indices)) || p.index_count % 3 != 0 { return model, .Corrupt }
	}
	for i in model.indices {
		if i >= model.vertex_count { return model, .Corrupt }
	}
	return
}

@(require_results)
read_material :: proc(pack: Pack, id: u32) -> (material: Material, err: Error) {
	entry := _find(pack, id, .Material) or_return
	data  := _read(pack, entry, context.temp_allocator) or_return
	if len(data) != size_of(Material) { return {}, .Corrupt }
	return (^Material)(raw_data(data))^, nil
}

// `data` must be deleted, and `pixels` is a part of it: all mipmaps, from the largest.
Texture :: struct {
	using header: Texture_Header,
	data:         []u8,
	pixels:       []u8,
}

@(require_results)
read_texture :: proc(pack: Pack, id: u32, allocator := context.allocator) -> (texture: Texture, err: Error) {
	entry := _find(pack, id, .Texture) or_return
	texture.data = _read(pack, entry, allocator) or_return
	defer if err != nil { delete(texture.data, allocator); texture = {} }

	if len(texture.data) < size_of(Texture_Header) { return texture, .Corrupt }
	h := (^Texture_Header)(raw_data(texture.data))^
	if h.format > max(Texture_Format) || h.width - 1 >= MAX_TEXTURE || h.height - 1 >= MAX_TEXTURE { return texture, .Corrupt }
	if h.mipmaps == 0 || (max(h.width, h.height) >> (h.mipmaps - 1)) == 0 { return texture, .Corrupt }
	size := 0
	for mipmap in 0..<h.mipmaps {
		w, h_ := max(int(h.width >> mipmap), 1), max(int(h.height >> mipmap), 1)
		size += (w + 3) / 4 * ((h_ + 3) / 4) * (8 if h.format == .BC1 else 16)
	}
	texture.header = h
	texture.pixels = texture.data[size_of(Texture_Header):]
	if len(texture.pixels) != size { return texture, .Corrupt }
	return
}

// Everything from there, or an error.
@(private)
_read_at :: proc(file: ^os.File, bytes: []u8, offset: i64) -> Error {
	for done := 0; done < len(bytes); {
		n := os.read_at(file, bytes[done:], offset + i64(done)) or_return
		if n == 0 { return .Corrupt }
		done += n
	}
	return nil
}

@(private)
_find :: proc(pack: Pack, id: u32, kind: Kind) -> (entry: Entry, err: Error) {
	i, found := pack.by_id[id]
	if !found || pack.entries[i].kind != kind { return {}, .Not_Found }
	return pack.entries[i], nil
}

// Bytes at the same place of each block are stored together, because they look more alike than neighbors do. That makes the file smaller.
@(private)
_read :: proc(pack: Pack, entry: Entry, allocator: runtime.Allocator) -> (data: []u8, err: Error) {
	stored := make([]u8, entry.stored_size, context.temp_allocator) or_return
	if len(stored) == 0 { return nil, .Corrupt }
	_read_at(pack.file, stored, i64(entry.offset)) or_return

	size  := int(entry.size)
	split := make([dynamic]u8, 0, size, context.temp_allocator) or_return
	deflate.decompress_raw(&split, stored, size, {max_output_size = size}, context.temp_allocator) or_return
	if len(split) != size { return nil, .Corrupt }

	data   = make([]u8, size, allocator) or_return
	block := int(entry.block)
	count := size / block
	for i in 0..<count * block { data[i] = split[i % block * count + i / block] }
	copy(data[count * block:], split[count * block:])
	return
}
