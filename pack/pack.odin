package pack

import "base:runtime"
import "core:compress/deflate"
import "core:mem"
import "core:os"
import "../gltf"
import "../source"

/*
A pack is an archive of models with their materials and textures:

	Header
	the data of each entry, compressed individually
	Entry for each of them
	string table: names, attribution and tags

Little-endian. Opening a pack only reads the entries and the string table, so cost is independent of its size. Packs are immutable: a modification writes
a new file, copying the compressed data of unchanged entries, and then replaces the old one.

Entries reference each other by `id`, never by index, so entries can be added and removed. ID 0 is null. For creating packs, see builder.odin, and
for importing models, import.odin.
*/

MAGIC   :: [4]u8{'F', 'S', 'P', 'K'}
VERSION :: 4 // must be incremented with every format change

// Version 2 added clusters, version 3 `Material.surface`, and version 4 `Material.orm` and BC1_Linear. Older versions are otherwise compatible.
OLDEST_VERSION :: 1

Header :: struct #packed {
	magic:        [4]u8,
	version:      u32,
	entry_count:  u32,
	texts_size:   u32, // bytes, directly after the entries
	index_offset: u64, // of the entries, in bytes from the start of the file
	_:            u64,
}

Kind :: enum u8 { Model, Material, Texture }

Entry :: struct #packed {
	id:          u32,
	kind:        Kind,
	block:       u8, // element size of the byte shuffle, see `_read`
	_:           u16,
	name:        Text,
	notice:      Text, // attribution and license, which must be displayed to the user
	tags:        Text, // space-separated keywords. For plants they include the habitat, see package vegetation.
	stored_size: u32,  // compressed size in bytes
	size:        u32,
	offset:      u64,  // bytes from the start of the file
}

Text :: struct #packed { offset, size: u32 } // bytes, relative to the string table

/*
Solid models consist of clusters with continuous LOD, see clusters.odin. Models with foliage instead have several LODs with decreasing triangle counts.
Each of those consists of parts, one per material. Layout:

	Model_Header
	vertices: Vertex
	indices: 3 x u32 per triangle
	LODs: Version
	parts: Part
	clusters: Cluster
	triangles of the clusters: 3 x u8 as a u32, relative to the first vertex of the cluster
*/
Model_Header :: struct #packed {
	version_count, part_count:  u32,
	vertex_count,  index_count: u32,
	low, size: [3]f32, // bounding box in meters. x is right, y is forward and z is up, with the base at z = 0.
	cluster_count, triangle_count: u32,
}

#assert(size_of(Model_Header) == 3 * size_of(Vertex))

Version :: struct #packed { first_part, part_count: u32 }

Part :: struct #packed {
	material:                 u32, // entry ID
	first_index, index_count: u32,
	uv_low, uv_size:          [2]f32,
}

// Quantized to 16-bit unorm.
Vertex :: struct #packed {
	position: [3]u16, // relative to the bounding box of the model
	open:     u16,    // ambient visibility, reduced inside of tree crowns
	normal:   [2]u16, // octahedral encoding, see `unfold` in shaders/model.slang
	uv:       [2]u16, // relative to the UV range of the part
}

// Material of a model or of the ground. Ground materials are opaque, so the alpha channel of `color` stores a height map from 0 to 1.
Material :: struct #packed {
	color, normal: u32,    // entry IDs of textures. `normal` can be 0.
	cut:           f32,    // alpha test threshold for foliage and cutouts, otherwise 0
	average:       [3]f32, // mean linear albedo
	repeats:       f32,    // ground only: repetitions per 19 m, a power of 2. 0 for models, which have UVs.
	largest:       f32,    // ground only: maximum number of times the tiling scale is multiplied by 4 with distance
	surface:       Surface,
	orm:           u32,    // entry ID of a texture with occlusion, roughness and metalness in r, g and b, as in glTF. 0 if they are constant.
	average_orm:   [3]f32, // mean values, or the constant ones without a texture
}

// Of materials without roughness data, such as those of older versions.
DEFAULT_ORM   :: gltf.DEFAULT_ORM
DEFAULT_GLASS :: [3]f32{1, 0.05, 0}

// How the alpha channel and the light are handled.
Surface :: enum u32 {
	Opaque,
	Foliage, // alpha-tested and translucent, with the normals of the crown
	Cutout,  // alpha-tested, otherwise like Opaque: grilles, fences
	Glass,   // blended, with reflections
}

Texture_Header :: struct #packed {
	format:        Texture_Format,
	width, height: u32,
	mipmaps:       u32,
}

// Block-compressed, 4 x 4 texels.
Texture_Format :: enum u32 {
	BC1, // color, 8 bytes per block
	BC3, // color with alpha, 16 bytes per block
	BC5, // normal x and y, 16 bytes per block
	BC1_Linear, // three values without a transfer function, 8 bytes per block
}

// In bytes.
block_size :: proc(format: Texture_Format) -> int { return 8 if format == .BC1 || format == .BC1_Linear else 16 }

MAX_TEXTURE :: 8192

Error :: union #shared_nil {
	Pack_Error,
	source.Error,
	os.Error, // on write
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
	source:  source.Source, // backing data
	entries: []Entry,
	texts:   []u8,
	by_id:   map[u32]int, // index into `entries`
}

@(require_results)
open :: proc(path: string, allocator := context.allocator) -> (pack: Pack, err: Error) {
	pack.source = source.open_file(path) or_return
	defer if err != nil { close(&pack, allocator) }
	size := pack.source.size

	header: Header
	if size < size_of(Header) { return pack, .Not_A_Pack }
	source.read(pack.source, mem.ptr_to_bytes(&header), 0) or_return
	if header.magic != MAGIC { return pack, .Not_A_Pack }
	if header.version < OLDEST_VERSION || header.version > VERSION { return pack, .Wrong_Version }

	index := u64(header.entry_count) * size_of(Entry)
	if header.index_offset > size || index + u64(header.texts_size) > size - header.index_offset { return pack, .Corrupt }
	pack.entries = make([]Entry, header.entry_count, allocator) or_return
	pack.texts   = make([]u8, header.texts_size, allocator) or_return
	source.read(pack.source, mem.slice_to_bytes(pack.entries), header.index_offset) or_return
	source.read(pack.source, pack.texts, header.index_offset + index) or_return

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
	source.close(&pack.source)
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

// Result of `read_model`. The slices are views into `data`, which the caller must free.
Model :: struct {
	using header: Model_Header,
	data:         []u8,
	vertices:     []Vertex,
	indices:      []u32,
	versions:     []Version,
	parts:        []Part,
	clusters:     []Cluster,
	triangles:    []u32,
}

@(require_results)
read_model :: proc(pack: Pack, id: u32, allocator := context.allocator) -> (model: Model, err: Error) {
	entry := _find(pack, id, .Model) or_return
	model.data = _read(pack, entry, allocator) or_return
	defer if err != nil { delete(model.data, allocator); model = {} }

	if len(model.data) < size_of(Model_Header) { return model, .Corrupt }
	h := (^Model_Header)(raw_data(model.data))^
	vertices := size_of(Model_Header) // offsets of the sections
	indices  := vertices + int(h.vertex_count)  * size_of(Vertex)
	versions := indices  + int(h.index_count)   * size_of(u32)
	parts    := versions + int(h.version_count) * size_of(Version)
	clusters  := parts    + int(h.part_count)    * size_of(Part)
	triangles := clusters + int(h.cluster_count) * size_of(Cluster)
	if triangles + int(h.triangle_count) * size_of(u32) != len(model.data) || (h.version_count == 0) == (h.cluster_count == 0) { return model, .Corrupt }
	model.header   = h
	model.vertices = ([^]Vertex)(raw_data(model.data[vertices:]))[:h.vertex_count]
	model.indices  = ([^]u32)(raw_data(model.data[indices:]))[:h.index_count]
	model.versions = ([^]Version)(raw_data(model.data[versions:]))[:h.version_count]
	model.parts    = ([^]Part)(raw_data(model.data[parts:]))[:h.part_count]
	model.clusters  = ([^]Cluster)(raw_data(model.data[clusters:]))[:h.cluster_count]
	model.triangles = ([^]u32)(raw_data(model.data[triangles:]))[:h.triangle_count]

	// The GPU performs no bounds checks, so indices must be validated to prevent device loss.
	for v in model.versions {
		if u64(v.first_part) + u64(v.part_count) > u64(len(model.parts)) { return model, .Corrupt }
	}
	for p in model.parts {
		if u64(p.first_index) + u64(p.index_count) > u64(len(model.indices)) || p.index_count % 3 != 0 { return model, .Corrupt }
	}
	for i in model.indices {
		if i >= model.vertex_count { return model, .Corrupt }
	}
	for c in model.clusters {
		vertex_count, count := c.counts & 0xFFFF, c.counts >> 16
		if c.part >= model.part_count || vertex_count > MOST_VERTICES || count > MOST_TRIANGLES { return model, .Corrupt }
		if u64(c.first_vertex) + u64(vertex_count) > u64(model.vertex_count) || u64(c.first_triangle) + u64(count) > u64(model.triangle_count) { return model, .Corrupt }
		for t in model.triangles[c.first_triangle:][:count] {
			if max(t & 255, t >> 8 & 255, t >> 16 & 255) >= vertex_count { return model, .Corrupt }
		}
	}
	return
}

@(require_results)
read_material :: proc(pack: Pack, id: u32) -> (material: Material, err: Error) {
	entry := _find(pack, id, .Material) or_return
	data  := _read(pack, entry, context.temp_allocator) or_return
	switch len(data) {
	case int(offset_of(Material, surface)): // before version 3, when all transparent materials were foliage
		mem.copy(&material, raw_data(data), len(data))
		material.surface     = .Foliage if material.cut > 0 else .Opaque
		material.average_orm = DEFAULT_ORM
	case int(offset_of(Material, orm)): // before version 4
		mem.copy(&material, raw_data(data), len(data))
		material.average_orm = DEFAULT_GLASS if material.surface == .Glass else DEFAULT_ORM
	case size_of(Material): mem.copy(&material, raw_data(data), len(data))
	case: return {}, .Corrupt
	}
	if material.surface > max(Surface) { return {}, .Corrupt }
	return
}

// The caller must free `data`. `pixels` is a view into it with the full mip chain, largest first.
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
		size += (w + 3) / 4 * ((h_ + 3) / 4) * block_size(h.format)
	}
	texture.header = h
	texture.pixels = texture.data[size_of(Texture_Header):]
	if len(texture.pixels) != size { return texture, .Corrupt }
	return
}

@(private)
_find :: proc(pack: Pack, id: u32, kind: Kind) -> (entry: Entry, err: Error) {
	i, found := pack.by_id[id]
	if !found || pack.entries[i].kind != kind { return {}, .Not_Found }
	return pack.entries[i], nil
}

// Inverse of the byte shuffle, which groups corresponding bytes of all elements to improve compression.
@(private)
_read :: proc(pack: Pack, entry: Entry, allocator: runtime.Allocator) -> (data: []u8, err: Error) {
	stored := make([]u8, entry.stored_size, context.temp_allocator) or_return
	if len(stored) == 0 { return nil, .Corrupt }
	source.read(pack.source, stored, entry.offset) or_return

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
