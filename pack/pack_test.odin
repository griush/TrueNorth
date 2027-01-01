package pack

import "core:encoding/base64"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "../gltf"

@(private="file") PATH :: #directory + "../data/packs/default.pack"

// Assets are in a separate repository and optional.
@(private="file")
are_here :: proc(paths: ..string) -> bool {
	for path in paths {
		if !os.is_file(path) {
			log.warnf("Skipped, file not found: %s", path)
			return false
		}
	}
	return true
}

// All entries of default.pack are readable, and all references are valid.
@(test)
test_trees :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if !are_here(PATH) { return }
	pack, err := open(PATH)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&pack)

	models := 0
	for e in pack.entries {
		testing.expect(t, len(text(pack, e.name)) > 0)
		testing.expect(t, len(text(pack, e.notice)) > 0)
		if e.kind != .Model { continue }
		models += 1

		model, model_err := read_model(pack, e.id)
		if !testing.expect_value(t, model_err, nil) { continue }
		defer delete(model.data)
		testing.expect(t, model.low.z > -5 && model.low.z < 0.3) // base near z = 0, with a tolerance for roots
		testing.expect(t, model.size.z > 0.02 && model.size.z < 120) // from herbs to trees
		testing.expect(t, len(model.versions) == 3 || len(model.clusters) > 0)

		last := max(u32)
		for v in model.versions {
			count: u32
			for p in model.parts[v.first_part:][:v.part_count] {
				count += p.index_count
				material, material_err := read_material(pack, p.material)
				testing.expect_value(t, material_err, nil)
				testing.expect_value(t, pack.entries[pack.by_id[material.color]].kind,  Kind.Texture)
				if material.normal != 0 { testing.expect_value(t, pack.entries[pack.by_id[material.normal]].kind, Kind.Texture) }
				if material.orm != 0 { testing.expect_value(t, pack.entries[pack.by_id[material.orm]].kind, Kind.Texture) }
			}
			testing.expect(t, count <= last && count > 0) // equal if the source is within the budget of several LODs
			last = count
		}
		free_all(context.temp_allocator)
	}
	testing.expect(t, models > 0)
}

@(test)
test_textures :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if !are_here(PATH) { return }
	pack, err := open(PATH)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&pack)
	for e in pack.entries {
		if e.kind != .Texture { continue }
		texture, texture_err := read_texture(pack, e.id)
		testing.expect_value(t, texture_err, nil)
		delete(texture.data)
		free_all(context.temp_allocator)
	}
}

@(private="file")
temporary_path :: proc(t: ^testing.T, pattern: string) -> string {
	file, err := os.create_temp_file("", pattern)
	testing.expect_value(t, err, nil)
	path := strings.clone(os.name(file), context.temp_allocator)
	os.close(file)
	return path
}

// A round trip preserves all entries exactly, and allows adding more.
@(test)
test_copy :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if !are_here(PATH) { return }
	old, err := open(PATH)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&old)

	b := builder_create()
	defer builder_destroy(&b)
	testing.expect_value(t, builder_add_pack(&b, old), nil)
	material := Material{average = {1, 2, 3}, repeats = 4}
	added, add_err := builder_add(&b, .Material, "new", "nobody", mem.ptr_to_bytes(&material), 4)
	testing.expect_value(t, add_err, nil)
	testing.expect(t, added not_in old.by_id)

	path := temporary_path(t, "truenorth-*.pack")
	defer os.remove(path)
	testing.expect_value(t, builder_write(&b, path), nil)
	copied, copy_err := open(path)
	if !testing.expect_value(t, copy_err, nil) { return }
	defer close(&copied)
	testing.expect_value(t, len(copied.entries), len(old.entries) + 1)
	for e in old.entries {
		c := copied.entries[copied.by_id[e.id]]
		testing.expect_value(t, text(copied, c.name), text(old, e.name))
		testing.expect_value(t, text(copied, c.notice), text(old, e.notice))
		testing.expect_value(t, text(copied, c.tags), text(old, e.tags))
		before, before_err := _read(old, e, context.temp_allocator)
		after, after_err   := _read(copied, c, context.temp_allocator)
		testing.expect(t, before_err == nil && after_err == nil && string(before) == string(after))
	}
	id, found := find(copied, .Material, "new")
	testing.expect(t, found && id == added)
	read, read_err := read_material(copied, id)
	testing.expect_value(t, read_err, nil)
	testing.expect_value(t, read, material)
}

// Invalid files must be rejected with a message, without crashing.
@(test)
test_broken_gltf :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	try :: proc(t: ^testing.T, content, expected: string, loc := #caller_location) {
		path := temporary_path(t, "truenorth-*.gltf")
		defer os.remove(path)
		_ = os.write_entire_file(path, content)
		b := builder_create()
		defer builder_destroy(&b)
		problem, _ := add_gltf(&b, path).?
		testing.expectf(t, strings.contains(problem, expected), "got %q, expected %q", problem, expected, loc = loc)
		testing.expect_value(t, len(b.entries), 0, loc)
	}
	START :: `{"asset": {"copyright": "me"}, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}], `
	try(t, "", "not a valid glTF")
	try(t, "hello", "not a valid glTF")
	try(t, "glTF", "not a valid glTF")
	try(t, "glTF\x02\x00\x00\x00\xff\xff\xff\xff\xff\xff\xff\xffJSON", "truncated")
	try(t, "{}", "scene is empty")
	try(t, `{"extensionsRequired": ["KHR_draco_mesh_compression"]}`, "KHR_draco_mesh_compression")
	try(t, `{"buffers": [{"uri": "../secret", "byteLength": 1}]}`, "outside of its directory")
	try(t, `{"buffers": [{"uri": "%2e%2e/secret", "byteLength": 1}]}`, "outside of its directory")
	try(t, `{"buffers": [{"uri": "/etc/hostname", "byteLength": 1}]}`, "outside of its directory")
	try(t, `{"buffers": [{"uri": "data:;base64,AAAA", "byteLength": 4}]}`, "truncated")
	try(t, `{"scenes": [{"nodes": [7]}]}`, "invalid node index")
	try(t, `{"scenes": [{"nodes": [0]}], "nodes": [{"children": [0]}]}`, "invalid node hierarchy")
	try(t, START + `"meshes": [{"primitives": [{"mode": 1}]}]}`, "only triangle lists")
	try(t, START + `"meshes": [{"primitives": [{}]}]}`, "no vertices")
	try(t, START + `"meshes": [{"primitives": [{"material": 0}]}]}`, "invalid material index")
	MATERIAL :: START + `"materials": [{"name": "m", "pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}], "meshes": [{"primitives": [` +
		`{"material": 0, "attributes": {"POSITION": 0, "TEXCOORD_0": 0}}]}], `
	try(t, MATERIAL + `"accessors": []}`, "invalid vertex accessor")
	try(t, MATERIAL + `"buffers": [{"uri": "data:;base64,AAAA", "byteLength": 3}], "bufferViews": [{"buffer": 0, "byteLength": 3}],` +
		`"accessors": [{"bufferView": 0, "componentType": 5126, "count": 1000, "type": "VEC3"}]}`, "invalid vertex accessor")
}

// A minimal pyramid with a uniform color, as a third-party exporter would write it.
@(test)
test_add_and_remove :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	POINTS := [?][3]f32{{0, 2, 0}, {-1, 0, 1}, {1, 0, 1}, {0, 2, 0}, {1, 0, 1}, {0, 0, -1}, {0, 2, 0}, {0, 0, -1}, {-1, 0, 1}} // y is up
	gltf :: proc(t: ^testing.T, points: [][3]f32, green: string, asset: string) -> string {
		path := temporary_path(t, "truenorth-*.gltf")
		data, _ := base64.encode(slice.to_bytes(points), allocator = context.temp_allocator)
		content := strings.concatenate({`{"asset": `, asset, `, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": "Pyramid"}],`,
			`"materials": [{"name": "Material", "pbrMetallicRoughness": {"baseColorFactor": [0.1, `, green, `, 0.1, 1]}}],`,
			`"meshes": [{"primitives": [{"material": 0, "attributes": {"POSITION": 0}}]}],`,
			`"buffers": [{"uri": "data:;base64,`, data, `", "byteLength": 108}], "bufferViews": [{"buffer": 0, "byteLength": 108}],`,
			`"accessors": [{"bufferView": 0, "componentType": 5126, "count": 9, "type": "VEC3"}]}`}, context.temp_allocator)
		testing.expect_value(t, os.write_entire_file(path, content), nil)
		return path
	}
	SKETCHFAB :: `{"extras": {"author": "Someone", "license": "CC0", "source": "there"}}`
	green, red, nobody := gltf(t, POINTS[:], "0.8", SKETCHFAB), gltf(t, POINTS[:], "0.1", SKETCHFAB), gltf(t, POINTS[:], "0.8", "{}")
	defer { os.remove(green); os.remove(red); os.remove(nobody) }

	b := builder_create()
	defer builder_destroy(&b)
	options := IMPORT_NORMAL
	testing.expect_value(t, add_gltf(&b, green, "tree"), nil)
	testing.expect(t, add_gltf(&b, green) != nil, "duplicate name")
	options.name, options.scale = "large", 10
	testing.expect_value(t, add_gltf(&b, green, "", options), nil) // reuses its material
	testing.expect_value(t, len(b.entries), 4)
	options.name, options.scale = "red", 1
	testing.expect_value(t, add_gltf(&b, red, "", options), nil) // has a different material with the same name
	testing.expect_value(t, len(b.entries), 7)
	testing.expect(t, add_gltf(&b, nobody, "", options) != nil, "no author")

	path := temporary_path(t, "truenorth-*.pack")
	defer os.remove(path)
	testing.expect_value(t, builder_write(&b, path), nil)
	pack, err := open(path)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&pack)
	_, has_second := find(pack, .Material, "Material 2")
	testing.expect(t, has_second)
	small, _    := find(pack, .Model, "Pyramid")
	large, _    := find(pack, .Model, "large")
	material, _ := find(pack, .Material, "Material")
	testing.expect_value(t, text(pack, pack.entries[pack.by_id[small]].notice), "Someone, CC0, there")
	model, model_err := read_model(pack, large)
	testing.expect_value(t, model_err, nil)
	testing.expect(t, linalg.distance(model.size, [3]f32{20, 20, 20}) < 0.01)
	delete(model.data)

	c := builder_create()
	defer builder_destroy(&c)
	testing.expect_value(t, builder_add_pack(&c, pack), nil)
	testing.expect(t, builder_remove(&c, pack, material) != nil, "material with two references")
	testing.expect(t, builder_change(&c, small, "large", "") != nil, "name in use")
	testing.expect_value(t, builder_change(&c, small, "small", "rock"), nil)
	testing.expect_value(t, builder_remove(&c, pack, large), nil)
	testing.expect_value(t, len(c.entries), 6) // the material is still referenced by the other model
	red_id, _ := find(pack, .Model, "red")
	testing.expect_value(t, builder_remove(&c, pack, red_id), nil)
	testing.expect_value(t, len(c.entries), 3)
	id, found := builder_find(c, .Model, "small")
	testing.expect(t, found && id == small)
}

// Alpha alone doesn't imply foliage.
@(test)
test_surfaces :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	POINTS := [?][3]f32{{0, 2, 0}, {-1, 0, 0}, {1, 0, 0}}
	data, _ := base64.encode(slice.to_bytes(POINTS[:]), allocator = context.temp_allocator)
	Case :: struct { material: string, foliage: bool, surface: Surface, cut: f32 }
	for c in ([]Case{
		{`"alphaMode": "BLEND"`, false, .Glass, 0},
		{`"alphaMode": "MASK", "alphaCutoff": 0.25`, false, .Cutout, 0.25},
		{`"alphaMode": "BLEND"`, true, .Foliage, 0.5},
		{`"alphaMode": "MASK"`, true, .Foliage, 0.5},
		{`"alphaMode": "OPAQUE"`, true, .Opaque, 0},
		{`"extensions": {"KHR_materials_transmission": {"transmissionFactor": 0.9}}`, false, .Glass, 0},
	}) {
		file := temporary_path(t, "truenorth-*.gltf")
		defer os.remove(file)
		testing.expect_value(t, os.write_entire_file(file, strings.concatenate({`{"asset": {"copyright": "Someone"}, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": "Pane"}],`,
			`"materials": [{"name": "m", `, c.material, `, "pbrMetallicRoughness": {"baseColorFactor": [0.1, 0.2, 0.3, 0.6]}}], "meshes": [{"primitives": [{"material": 0, "attributes": {"POSITION": 0}}]}],`,
			`"buffers": [{"uri": "data:;base64,`, data, `", "byteLength": 36}], "bufferViews": [{"buffer": 0, "byteLength": 36}],`,
			`"accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}]}`}, context.temp_allocator)), nil)
		b := builder_create()
		defer builder_destroy(&b)
		options := IMPORT_NORMAL
		options.foliage = c.foliage
		testing.expect_value(t, add_gltf(&b, file, "", options), nil)
		path := temporary_path(t, "truenorth-*.pack")
		defer os.remove(path)
		testing.expect_value(t, builder_write(&b, path), nil)
		pack, err := open(path)
		if !testing.expect_value(t, err, nil) { return }
		defer close(&pack)
		id, _ := find(pack, .Material, "m")
		material, material_err := read_material(pack, id)
		testing.expect_value(t, material_err, nil)
		testing.expect_value(t, material.surface, c.surface)
		testing.expect_value(t, material.cut, c.cut)
		model_id, _ := find(pack, .Model, "Pane")
		model, model_err := read_model(pack, model_id)
		testing.expect_value(t, model_err, nil)
		testing.expect_value(t, len(model.clusters) == 0, c.surface != .Opaque) // clusters are always rendered as opaque
		delete(model.data)
	}
}

// An undulating square: simplification must preserve shape and boundary.
@(test)
test_simplify :: proc(t: ^testing.T) {
	N :: 40
	points: [(N + 1) * (N + 1)][3]f32
	for &p, i in points {
		x, y := f32(i % (N + 1)) / N, f32(i / (N + 1)) / N
		p = {x, y, 0.05 * math.sin(x * 6)}
	}
	corners := make([dynamic]Corner)
	defer delete(corners)
	for i in 0..<N * N {
		a := u32(i / N * (N + 1) + i % N)
		for point in ([]u32{a, a + 1, a + N + 2, a, a + N + 2, a + N + 1}) { append(&corners, Corner{point, {0, 0, 1}, points[point].xy, 1, 0}) }
	}
	simple := _simplify({0, points[:], corners[:]}, 200)
	defer delete(simple.corners)
	testing.expect(t, len(simple.corners) / 3 <= 200 && len(simple.corners) / 3 > 100)

	area: f32
	for c, i in simple.corners {
		testing.expect(t, linalg.length(c.uv - points[c.point].xy) < 1e-6) // UVs are preserved
		if i % 3 == 0 {
			a, b, d := points[c.point], points[simple.corners[i + 1].point], points[simple.corners[i + 2].point]
			up := linalg.cross(b - a, d - a).z / 2
			testing.expect(t, up > 0) // no flipped triangles
			area += up
		}
	}
	testing.expectf(t, abs(area - 1) < 0.002, "projected area: %v", area)
}

// Fuzzing: corrupt input must produce an error, never a crash.
@(test)
test_broken :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if !are_here(PATH) { return }
	bytes, read_err := os.read_entire_file(PATH, context.allocator)
	if !testing.expect_value(t, read_err, nil) { return }
	defer delete(bytes)

	try :: proc(t: ^testing.T, bytes: []u8, loc := #caller_location) -> Error {
		path := temporary_path(t, "truenorth-*.pack")
		defer os.remove(path)
		testing.expect_value(t, os.write_entire_file(path, bytes), nil, loc)
		pack, err := open(path)
		if err == nil { close(&pack) }
		return err
	}
	testing.expect_value(t, try(t, bytes[:10]), Pack_Error.Not_A_Pack)
	testing.expect_value(t, try(t, bytes[:len(bytes) - 100]), Pack_Error.Corrupt)

	header := (^Header)(raw_data(bytes))
	good   := header^
	header.magic = "nope"
	testing.expect_value(t, try(t, bytes), Pack_Error.Not_A_Pack)
	header^ = good
	header.version = VERSION + 1
	testing.expect_value(t, try(t, bytes), Pack_Error.Wrong_Version)
	header^ = good
	header.index_offset = max(u64)
	testing.expect_value(t, try(t, bytes), Pack_Error.Corrupt)
	header^ = good
	header.entry_count = max(u32)
	testing.expect_value(t, try(t, bytes), Pack_Error.Corrupt)
	header^ = good

	entries := mem.slice_data_cast([]Entry, bytes[header.index_offset:][:int(header.entry_count) * size_of(Entry)])
	entry := entries[1]
	entries[1].id = entries[0].id
	testing.expect_value(t, try(t, bytes), Pack_Error.Corrupt)
	entries[1] = entry
	entries[1].name.size = max(u32)
	testing.expect_value(t, try(t, bytes), Pack_Error.Corrupt)
	entries[1] = entry
	entries[1].offset = max(u64)
	testing.expect_value(t, try(t, bytes), Pack_Error.Corrupt)
}

// Occlusion, roughness and metalness of glTF materials, with their factors and defaults.
@(test)
test_orm :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	POINTS := [?][3]f32{{0, 2, 0}, {-1, 0, 0}, {1, 0, 0}}
	UVS    := [?][2]f32{{0, 0}, {1, 0}, {0, 1}}
	points, _ := base64.encode(slice.to_bytes(POINTS[:]), allocator = context.temp_allocator)
	uvs, _    := base64.encode(slice.to_bytes(UVS[:]),    allocator = context.temp_allocator)
	// 1 x 1 pixel with the values 51, 102 and 204: 0.2, 0.4 and 0.8.
	PIXEL :: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGMwTjsDAAI1AWaKkkQyAAAAAElFTkSuQmCC"
	Case :: struct { material: string, packed, has_texture: bool, orm: [3]f32 }
	for c in ([]Case{
		{`"pbrMetallicRoughness": {}`, false, false, {1, 1, 1}}, // defaults of the specification
		{`"pbrMetallicRoughness": {"roughnessFactor": 0.3, "metallicFactor": 0}`, false, false, {1, 0.3, 0}},
		{`"pbrMetallicRoughness": {"roughnessFactor": 0.5, "metallicRoughnessTexture": {"index": 0}}`, false, true, {1, 0.2, 0.8}},
		{`"pbrMetallicRoughness": {"metallicRoughnessTexture": {"index": 0}}`, true, true, {0.2, 0.4, 0.8}},
		{`"pbrMetallicRoughness": {"metallicRoughnessTexture": {"index": 0}}, "occlusionTexture": {"index": 0, "strength": 0.5}`, false, true, {0.6, 0.4, 0.8}},
		{`"pbrMetallicRoughness": {"metallicFactor": 0}, "occlusionTexture": {"index": 0}`, false, true, {0.2, 1, 0}},
	}) {
		file := temporary_path(t, "truenorth-*.gltf")
		defer os.remove(file)
		testing.expect_value(t, os.write_entire_file(file, strings.concatenate({`{"asset": {"copyright": "Someone"}, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": "Pane"}],`,
			`"materials": [{"name": "m", `, c.material, `}], "textures": [{"source": 0}], "images": [{"uri": "data:image/png;base64,`, PIXEL, `"}],`,
			`"meshes": [{"primitives": [{"material": 0, "attributes": {"POSITION": 0, "TEXCOORD_0": 1}}]}],`,
			`"buffers": [{"uri": "data:;base64,`, points, `", "byteLength": 36}, {"uri": "data:;base64,`, uvs, `", "byteLength": 24}],`,
			`"bufferViews": [{"buffer": 0, "byteLength": 36}, {"buffer": 1, "byteLength": 24}],`,
			`"accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}, {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"}]}`},
			context.temp_allocator)), nil)
		b := builder_create()
		defer builder_destroy(&b)
		options := IMPORT_NORMAL
		options.packed_occlusion = c.packed
		if !testing.expect_value(t, add_gltf(&b, file, "", options), nil) { continue }
		path := temporary_path(t, "truenorth-*.pack")
		defer os.remove(path)
		testing.expect_value(t, builder_write(&b, path), nil)
		pack, err := open(path)
		if !testing.expect_value(t, err, nil) { return }
		defer close(&pack)
		id, _ := find(pack, .Material, "m")
		material, material_err := read_material(pack, id)
		testing.expect_value(t, material_err, nil)
		testing.expect_value(t, material.orm != 0, c.has_texture)
		testing.expectf(t, linalg.distance(material.average_orm, c.orm) < 0.01, "%s: got %v", c.material, material.average_orm)
	}
}

// The variance of the normals that the mipmaps lose is added to the roughness, and only that.
@(test)
test_roughness_mipmaps :: proc(t: ^testing.T) {
	SIZE :: 8
	last_roughness :: proc(slope: f32) -> f32 {
		orm, normals: [SIZE * SIZE][4]f32
		for &p, i in orm {
			p = {1, 0.4, 0, 0}
			normals[i].xyz = linalg.normalize([3]f32{slope if i % 2 == 0 else -slope, 0, 1})
		}
		out: [dynamic]u8
		defer delete(out)
		append_orm_mipmaps(&out, orm[:], normals[:], SIZE)
		block := out[len(out) - 8:] // the last mip level is a single texel
		return from_565(u16(block[0]) | u16(block[1]) << 8).g
	}
	testing.expect(t, abs(last_roughness(0) - 0.4) < 0.02)
	expected := math.pow(math.pow(f32(0.4), 4) + 0.3 * 0.3, 0.25)
	testing.expectf(t, abs(last_roughness(0.3) - expected) < 0.02, "got %v, expected %v", last_roughness(0.3), expected)
}

// Materials of older versions are shorter.
@(test)
test_old_material :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	b := builder_create()
	defer builder_destroy(&b)
	material := Material{average = {1, 2, 3}, cut = 0.5, surface = .Cutout, average_orm = {0.1, 0.2, 0.3}}
	bytes := mem.ptr_to_bytes(&material)
	_, err_1 := builder_add(&b, .Material, "1", "nobody", bytes[:offset_of(Material, surface)], 4)
	_, err_3 := builder_add(&b, .Material, "3", "nobody", bytes[:offset_of(Material, orm)], 4)
	testing.expect(t, err_1 == nil && err_3 == nil)
	path := temporary_path(t, "truenorth-*.pack")
	defer os.remove(path)
	testing.expect_value(t, builder_write(&b, path), nil)
	pack, err := open(path)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&pack)
	for surface in ([]Surface{.Foliage, .Cutout}) {
		id, _ := find(pack, .Material, "1" if surface == .Foliage else "3")
		read, read_err := read_material(pack, id)
		testing.expect_value(t, read_err, nil)
		testing.expect_value(t, read.surface, surface)
		testing.expect_value(t, read.orm, 0)
		testing.expect_value(t, read.average_orm, DEFAULT_ORM)
	}
}

// Primitives without a material get a gray one, which is shared by all models.
@(test)
test_default_material :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	POINTS := [?][3]f32{{0, 2, 0}, {-1, 0, 0}, {1, 0, 0}}
	points, _ := base64.encode(slice.to_bytes(POINTS[:]), allocator = context.temp_allocator)
	b := builder_create()
	defer builder_destroy(&b)
	for name in ([]string{"a", "b"}) {
		file := temporary_path(t, "truenorth-*.gltf")
		defer os.remove(file)
		testing.expect_value(t, os.write_entire_file(file, strings.concatenate({`{"asset": {"copyright": "Someone"}, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0, "name": "`, name, `"}],`,
			`"meshes": [{"primitives": [{"attributes": {"POSITION": 0}}]}], "buffers": [{"uri": "data:;base64,`, points, `", "byteLength": 36}],`,
			`"bufferViews": [{"buffer": 0, "byteLength": 36}], "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}]}`}, context.temp_allocator)), nil)
		testing.expect_value(t, add_gltf(&b, file), nil)
	}
	testing.expect_value(t, len(b.entries), 4) // two models, a material and its color
	path := temporary_path(t, "truenorth-*.pack")
	defer os.remove(path)
	testing.expect_value(t, builder_write(&b, path), nil)
	pack, err := open(path)
	if !testing.expect_value(t, err, nil) { return }
	defer close(&pack)
	id, found := find(pack, .Material, "default")
	testing.expect(t, found)
	material, material_err := read_material(pack, id)
	testing.expect_value(t, material_err, nil)
	testing.expect_value(t, material.surface, Surface.Opaque)
	testing.expect_value(t, material.average_orm, DEFAULT_ORM)
	testing.expect(t, linalg.distance(material.average, [3]f32{gltf.DEFAULT_GREY, gltf.DEFAULT_GREY, gltf.DEFAULT_GREY}) < 1e-4)
}
