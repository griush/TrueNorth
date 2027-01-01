/*
glTF 2.0 reader, for asset packs (pack/import.odin) and aircraft (scene.odin). The scene description is JSON, with binary buffers, and .glb is the single-file container. Field names follow the
specification: https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html

Vertex data is addressed through accessors into views of buffers. Only the supported subset is parsed: no animations, and only base color, alpha,
normal, occlusion, roughness and metalness of materials. All textures of a material must use the same UV coordinates.
*/
package gltf

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:image"
import "core:image/jpeg"
import "core:image/png"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"

File :: struct {
	asset:              struct {
		copyright: string,
		extras:    struct { author, license, source: string }, // written by Sketchfab
	},
	scene:              int,
	scenes:             []struct { nodes: []int },
	nodes:              []Node,
	meshes:             []struct { primitives: []Primitive },
	materials:          []Material,
	textures:           []struct { source: Maybe(int) },
	images:             []struct { uri: string, bufferView: Maybe(int) },
	accessors:          []Accessor,
	bufferViews:        []struct { buffer, byteOffset, byteLength, byteStride: int },
	buffers:            []struct { uri: string, byteLength: int },
	extensionsRequired: []string,
}

Node :: struct {
	name:        string,
	mesh:        Maybe(int),
	children:    []int,
	transform:   Maybe([16]f32) `json:"matrix"`, // alternatively:
	translation: Maybe([3]f32),
	rotation:    Maybe([4]f32),
	scale:       Maybe([3]f32),
}

Primitive :: struct {
	attributes: struct {
		POSITION, NORMAL, TEXCOORD_0, TEXCOORD_1: Maybe(int),
		open: Maybe(int) `json:"_OPEN"`,
	},
	indices:    Maybe(int),
	material:   Maybe(int),
	mode:       Maybe(int),
}

// Describes why a file was rejected, or nil.
Problem :: union { string }

MAX_IMAGE :: 8192 // pixels per side

// Linear albedo of the material that is assigned to primitives without one.
DEFAULT_GREY :: 0.216
DEFAULT_ORM  :: [3]f32{1, 0.7, 0} // its occlusion, roughness and metalness

// `Source.materials` has an additional one at the end, the default.
Material :: struct {
	name:                 string,
	alphaMode:            string,
	alphaCutoff:          Maybe(f32),
	normalTexture:        Maybe(Texture),
	occlusionTexture:     Maybe(Texture),
	pbrMetallicRoughness: struct {
		baseColorFactor:  Maybe([4]f32),
		baseColorTexture: Maybe(Texture),
		metallicFactor:   Maybe(f32),
		roughnessFactor:  Maybe(f32),
		metallicRoughnessTexture: Maybe(Texture),
	},
	extensions: struct {
		// Equivalent legacy extension.
		KHR_materials_pbrSpecularGlossiness: Maybe(struct {
			diffuseFactor:  Maybe([4]f32),
			diffuseTexture: Maybe(Texture),
		}),
		KHR_materials_transmission: struct { transmissionFactor: f32 },
	},
}

Texture :: struct {
	index:      int,
	texCoord:   int,
	strength:   Maybe(f32), // of the occlusion
	extensions: struct {
		KHR_texture_transform: struct {
			offset:   [2]f32,
			rotation: f32,
			scale:    Maybe([2]f32),
			texCoord: Maybe(int),
		},
	},
}

Accessor :: struct {
	bufferView:    Maybe(int),
	byteOffset:    int,
	componentType: int,
	normalized:    bool,
	count:         int,
	type:          string,
	sparse:        Maybe(struct { count: int }),
}

// Triangles with a common material. Positions are deduplicated, even if other attributes differ.
Piece :: struct {
	material: int,
	points:   [][3]f32,
	corners:  []Corner, // 3 per triangle
}

Corner :: struct {
	point:  u32,
	normal: [3]f32,
	uv:     [2]f32,
	open:   f32, // to the sky, 0 to 1. From the custom attribute _OPEN, which is optional.
	material: int, // only set in clusters.odin, where pieces are combined
}

Model :: struct {
	name:   string,
	pieces: []Piece,
}

// Row-major, top to bottom.
Image :: struct {
	size:   [2]int,
	pixels: [][4]f32, // 0 to 1, in the encoding of the file
}

Source :: struct {
	using file: File,
	folder:     string,
	bytes:      [][]u8, // contents of each buffer
}

@(private) MAX_CORNERS :: 100_000_000

// Performs many small allocations, so an arena is recommended. `problem` is a user-facing message.
open :: proc(path: string) -> (source: Source, problem: Problem) {
	content, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil { return source, fmt.aprintf("cannot read %s: %v", path, read_err) }
	source.folder = filepath.dir(path)

	text   := content
	binary: []u8 // BIN chunk of a .glb
	if strings.has_prefix(string(content), "glTF") {
		text = nil
		for at := 12; at + 8 <= len(content); {
			size := int((^u32le)(&content[at])^)
			kind := string(content[at + 4:at + 8])
			at   += 8
			if size > len(content) - at { return source, "the .glb file is truncated" }
			switch kind {
			case "JSON":    text   = content[at:][:size]
			case "BIN\x00": binary = content[at:][:size]
			}
			at += mem.align_forward_int(size, 4)
		}
	}
	if err := json.unmarshal(text, &source.file, .JSON); err != nil { return source, fmt.aprintf("not a valid glTF 2.0 file: %v", err) }
	for extension in source.extensionsRequired {
		// Unsupported material extensions only affect the appearance.
		if extension == "KHR_texture_transform" || extension == "KHR_mesh_quantization" || strings.has_prefix(extension, "KHR_materials_") { continue }
		return source, fmt.aprintf("it requires the unsupported extension %s. Export it without this extension", extension)
	}
	for &m in source.materials {
		old := m.extensions.KHR_materials_pbrSpecularGlossiness.? or_continue
		m.pbrMetallicRoughness = {baseColorFactor = old.diffuseFactor, baseColorTexture = old.diffuseTexture}
	}
	materials := make([]Material, len(source.materials) + 1)
	copy(materials, source.materials)
	materials[len(source.materials)] = {
		name = "default",
		pbrMetallicRoughness = {baseColorFactor = [4]f32{DEFAULT_GREY, DEFAULT_GREY, DEFAULT_GREY, 1}, roughnessFactor = DEFAULT_ORM.g, metallicFactor = DEFAULT_ORM.b},
	}
	source.materials = materials

	source.bytes = make([][]u8, len(source.buffers))
	for buffer, i in source.buffers {
		bytes := binary if i == 0 && buffer.uri == "" else read_uri(source, buffer.uri) or_return
		if len(bytes) < buffer.byteLength { return source, "a buffer is truncated" }
		source.bytes[i] = bytes
	}
	return
}

// Resolves a URI: a file relative to the glTF file, or an embedded data URI.
@(private="file")
read_uri :: proc(source: Source, uri: string) -> (bytes: []u8, problem: Problem) {
	if strings.has_prefix(uri, "data:") {
		comma := strings.index_byte(uri, ',')
		if comma < 0 || !strings.has_suffix(uri[:comma], ";base64") { return nil, "a data URI is not base64-encoded" }
		decoded, err := base64.decode(uri[comma + 1:])
		if err != nil { return nil, "a data URI contains invalid base64" }
		return decoded, nil
	}
	name, ok := net.percent_decode(uri)
	// The file is untrusted, so path traversal is rejected.
	if !ok || name == "" || strings.contains(name, "..") || strings.contains_any(name, ":\\") || name[0] == '/' {
		return nil, fmt.aprintf("it references a file outside of its directory: %q", uri)
	}
	path := strings.concatenate({source.folder, "/", name})
	content, err := os.read_entire_file(path, context.allocator)
	if err != nil { return nil, fmt.aprintf("cannot read %s: %v", path, err) }
	return content, nil
}

// A vertex attribute with N components, converted from any component type. Normalized integers are scaled for colors and UVs.
@(private="file")
numbers :: proc(source: Source, index: int, type: string, $N: int) -> (values: [][N]f32, problem: Problem) {
	BROKEN :: "invalid vertex accessor"
	if index < 0 || index >= len(source.accessors) { return nil, BROKEN }
	a := source.accessors[index]
	if a.sparse != nil { return nil, "sparse accessors are not supported" }
	view_index, has_view := a.bufferView.?
	if !has_view || view_index < 0 || view_index >= len(source.bufferViews) || a.type != type { return nil, BROKEN }
	view := source.bufferViews[view_index]
	if view.buffer < 0 || view.buffer >= len(source.bytes) { return nil, BROKEN }

	size: int
	switch a.componentType {
	case 5120, 5121: size = 1
	case 5122, 5123: size = 2
	case 5125, 5126: size = 4
	case: return nil, BROKEN
	}
	bytes  := source.bytes[view.buffer]
	stride := view.byteStride if view.byteStride != 0 else size * N
	if a.count < 0 || a.count > MAX_CORNERS || a.byteOffset < 0 || view.byteOffset < 0 || view.byteLength < 0 || stride < size * N || stride > 252 {
		return nil, BROKEN
	}
	if view.byteOffset > len(bytes) || view.byteLength > len(bytes) - view.byteOffset { return nil, BROKEN }
	if a.count > 0 && a.byteOffset + (a.count - 1) * stride + size * N > view.byteLength { return nil, BROKEN }

	values = make([][N]f32, a.count)
	start := view.byteOffset + a.byteOffset
	for &value, i in values {
		for &n, c in value {
			at := raw_data(bytes[start + i * stride + c * size:])
			switch a.componentType {
			case 5120: n = f32((^i8)(at)^)    / (127   if a.normalized else 1)
			case 5121: n = f32(at[0])         / (255   if a.normalized else 1)
			case 5122: n = f32((^i16le)(at)^) / (32767 if a.normalized else 1)
			case 5123: n = f32((^u16le)(at)^) / (65535 if a.normalized else 1)
			case 5125: n = f32((^u32le)(at)^)
			case 5126: n = f32((^f32le)(at)^)
			}
			if math.is_nan(n) || math.is_inf(n) { return nil, "vertex positions are not finite" }
		}
	}
	return
}

@(private="file")
read_indices :: proc(source: Source, index, vertex_count: int) -> (indices: []u32, problem: Problem) {
	BROKEN :: "invalid index accessor"
	if index < 0 || index >= len(source.accessors) { return nil, BROKEN }
	a := source.accessors[index]
	view_index, has_view := a.bufferView.?
	if !has_view || view_index < 0 || view_index >= len(source.bufferViews) || a.type != "SCALAR" || a.sparse != nil { return nil, BROKEN }
	view := source.bufferViews[view_index]
	size := 1 if a.componentType == 5121 else 2 if a.componentType == 5123 else 4 if a.componentType == 5125 else 0
	if size == 0 || view.buffer < 0 || view.buffer >= len(source.bytes) || a.count < 0 || a.count > MAX_CORNERS || a.byteOffset < 0 || view.byteOffset < 0 { return nil, BROKEN }
	bytes := source.bytes[view.buffer]
	start := view.byteOffset + a.byteOffset
	if start > len(bytes) || a.count * size > len(bytes) - start { return nil, BROKEN }

	indices = make([]u32, a.count)
	for &i, n in indices {
		at := raw_data(bytes[start + n * size:])
		switch size {
		case 1: i = u32(at[0])
		case 2: i = u32((^u16le)(at)^)
		case 4: i = u32((^u32le)(at)^)
		}
		if int(i) >= vertex_count { return nil, BROKEN }
	}
	return
}

// Each root node becomes a model, including its children. Root transforms are discarded, as files often arrange several models side by side for
// presentation.
read_models :: proc(source: Source) -> (models: []Model, problem: Problem) {
	if source.scene < 0 || source.scene >= len(source.scenes) { return nil, "the scene is empty" }
	result := make([dynamic]Model)
	for root in source.scenes[source.scene].nodes {
		pieces := make([dynamic]Piece)
		if root < 0 || root >= len(source.nodes) { return nil, "invalid node index" }
		if problem = visit(source, root, 1, 0, &pieces); problem != nil { return }
		if len(pieces) == 0 { continue } // camera or light
		name := source.nodes[root].name
		append(&result, Model{name if name != "" else fmt.aprintf("model %d", len(result) + 1), pieces[:]})
	}
	if len(result) == 0 { return nil, "it contains no meshes" }
	return result[:], nil
}

// Relative to the parent.
node_transform :: proc(node: Node) -> (local: matrix[4, 4]f32) {
	local = (matrix[4, 4]f32)(1)
	if m, has_matrix := node.transform.?; has_matrix {
		local = transmute(matrix[4, 4]f32)m // both are column-major
	} else {
		if r, ok := node.rotation.?; ok { local = linalg.matrix4_from_quaternion(quaternion(x = r.x, y = r.y, z = r.z, w = r.w)) }
		if s, ok := node.scale.?;    ok { local = local * linalg.matrix4_scale(s) }
		if t, ok := node.translation.?; ok { local = linalg.matrix4_translate(t) * local }
	}
	return
}

@(private="file")
visit :: proc(source: Source, index: int, parent: matrix[4, 4]f32, depth: int, pieces: ^[dynamic]Piece) -> (problem: Problem) {
	if index < 0 || index >= len(source.nodes) || depth > 64 { return "invalid node hierarchy" } // or a cycle
	node  := source.nodes[index]
	local := node_transform(node)
	if depth == 0 { local[3] = {0, 0, 0, 1} }
	transform := parent * local

	if mesh, has_mesh := node.mesh.?; has_mesh {
		if mesh < 0 || mesh >= len(source.meshes) { return "invalid mesh index" }
		for primitive in source.meshes[mesh].primitives {
			if (primitive.mode.? or_else 4) != 4 { return "unsupported primitive type: only triangle lists are supported" }
			piece := read_piece(source, primitive, transform) or_return
			append(pieces, piece)
		}
	}
	for child in node.children {
		if problem = visit(source, child, transform, depth + 1, pieces); problem != nil { return }
	}
	return nil
}

read_piece :: proc(source: Source, primitive: Primitive, transform: matrix[4, 4]f32) -> (piece: Piece, problem: Problem) {
	material, has_material := primitive.material.?
	last := len(source.materials) - 1 // the default one
	if !has_material { material = last } else if material < 0 || material >= last { return piece, "invalid material index" }
	piece.material = material
	color, has_color := source.materials[material].pbrMetallicRoughness.baseColorTexture.?

	at, has_at := primitive.attributes.POSITION.?
	if !has_at { return piece, "a primitive has no vertices" }
	positions := numbers(source, at, "VEC3", 3) or_return
	normals: [][3]f32
	if n, ok := primitive.attributes.NORMAL.?; ok { normals = numbers(source, n, "VEC3", 3) or_return }
	place := color.extensions.KHR_texture_transform
	uv_at, has_uv := (primitive.attributes.TEXCOORD_1 if (place.texCoord.? or_else color.texCoord) == 1 else primitive.attributes.TEXCOORD_0).?
	if !has_uv && has_color { return piece, fmt.aprintf("the primitive with the material %q has no UV coordinates", source.materials[material].name) }
	uvs := numbers(source, uv_at, "VEC2", 2) or_return if has_uv else make([][2]f32, len(positions))
	if len(uvs) != len(positions) || (normals != nil && len(normals) != len(positions)) { return piece, "vertex attributes have different lengths" }

	opens: [][1]f32
	if o, ok := primitive.attributes.open.?; ok {
		opens = numbers(source, o, "SCALAR", 1) or_return
		if len(opens) != len(positions) { return piece, "vertex attributes have different lengths" }
	}

	indices: []u32
	if i, ok := primitive.indices.?; ok {
		indices = read_indices(source, i, len(positions)) or_return
	} else {
		indices = make([]u32, len(positions))
		for &i, n in indices { i = u32(n) }
	}
	if len(indices) % 3 != 0 { return piece, "vertex indices are out of range" }

	// Deduplicates positions. Converts the axes from glTF (y up, z backward) to z up.
	linear := (matrix[3, 3]f32)(transform)
	turned := linalg.transpose(linalg.inverse(linear)) if abs(linalg.determinant(linear)) > 1e-12 else (matrix[3, 3]f32)(1)
	mirror := linalg.determinant(linear) < 0
	points := make([dynamic][3]f32, 0, len(positions) / 2)
	known  := make(map[[3]f32]u32, len(positions))
	which  := make([]u32, len(positions))
	for p, i in positions {
		q := transform * [4]f32{p.x, p.y, p.z, 1}
		v := [3]f32{q.x, -q.z, q.y} + 0 // normalizes -0 to 0
		number, found := known[v]
		if !found {
			number = u32(len(points))
			append(&points, v)
			known[v] = number
		}
		which[i] = number
	}
	piece.points = points[:]

	sine, cosine := math.sincos(place.rotation)
	scale := place.scale.? or_else 1
	corners := make([dynamic]Corner, 0, len(indices))
	for t := 0; t < len(indices); t += 3 {
		triangle: [3]Corner
		for &c, k in triangle {
			i   := indices[t + ((3 - k) % 3 if mirror else k)]
			uv  := uvs[i] * scale
			c.point = which[i]
			c.open  = opens[i][0] if opens != nil else 1
			c.uv    = place.offset + {uv.x * cosine + uv.y * sine, -uv.x * sine + uv.y * cosine}
			if normals != nil {
				n := turned * normals[i]
				c.normal = {n.x, -n.z, n.y}
			}
		}
		if triangle[0].point == triangle[1].point || triangle[1].point == triangle[2].point || triangle[2].point == triangle[0].point { continue }
		if normals == nil {
			a, b, c := points[triangle[0].point], points[triangle[1].point], points[triangle[2].point]
			for &corner in triangle { corner.normal = linalg.cross(b - a, c - a) }
		}
		append(&corners, ..triangle[:])
	}
	piece.corners = corners[:]
	return
}

read_image :: proc(source: Source, texture: Texture) -> (result: Image, problem: Problem) {
	BROKEN :: "an image has an invalid buffer view"
	if texture.index < 0 || texture.index >= len(source.textures) { return result, BROKEN }
	image_index := source.textures[texture.index].source.? or_else -1
	if image_index < 0 || image_index >= len(source.images) { return result, "unsupported image format: only PNG and JPEG are supported" }
	from := source.images[image_index]
	bytes: []u8
	if view_index, in_buffer := from.bufferView.?; in_buffer {
		if view_index < 0 || view_index >= len(source.bufferViews) { return result, BROKEN }
		view := source.bufferViews[view_index]
		if view.buffer < 0 || view.buffer >= len(source.bytes) { return result, BROKEN }
		data := source.bytes[view.buffer]
		if view.byteOffset < 0 || view.byteLength < 0 || view.byteOffset > len(data) || view.byteLength > len(data) - view.byteOffset { return result, BROKEN }
		bytes = data[view.byteOffset:][:view.byteLength]
	} else {
		bytes = read_uri(source, from.uri) or_return
	}

	return image_decode(bytes, from.uri)
}

// `name` is for messages.
image_decode :: proc(bytes: []u8, name: string) -> (result: Image, problem: Problem) {
	loaded: ^image.Image
	err: image.Error
	switch {
	case strings.has_prefix(string(bytes), "\x89PNG"):     loaded, err = png.load_from_bytes(png_essentials(bytes))
	case strings.has_prefix(string(bytes), "\xFF\xD8\xFF"): loaded, err = jpeg.load_from_bytes(bytes)
	case: return result, "unsupported image format: only PNG and JPEG are supported"
	}
	if err != nil { return result, fmt.aprintf("cannot read the image %s: %v", name, err) }
	if loaded.width > MAX_IMAGE || loaded.height > MAX_IMAGE { return result, fmt.aprintf("the image %s exceeds %d pixels", name, MAX_IMAGE) }

	result.size   = {loaded.width, loaded.height}
	result.pixels = make([][4]f32, loaded.width * loaded.height)
	channels := loaded.channels
	for &pixel, i in result.pixels {
		value :: proc(img: ^image.Image, i: int) -> f32 {
			if img.depth == 16 { return f32(([^]u16)(raw_data(img.pixels))[i]) / 65535 }
			return f32(img.pixels[i]) / 255
		}
		// 1 channel is grayscale, and channel 2 or 4 is alpha.
		for c in 0..<3 { pixel[c] = value(loaded, i * channels + (c if channels >= 3 else 0)) }
		pixel.a = value(loaded, i * channels + channels - 1) if channels % 2 == 0 else 1
	}
	return
}

// Strips ancillary PNG chunks. Blender writes both color profile chunks, which violates the specification and is rejected by core:image/png. Only
// `tRNS` (transparency) is needed.
@(private="file")
png_essentials :: proc(file: []u8) -> []u8 {
	kept := make([dynamic]u8, 0, len(file))
	append(&kept, ..file[:min(8, len(file))])
	for at := 8; at + 12 <= len(file); {
		size := int((^u32be)(&file[at])^) + 12
		if size > len(file) - at { break }
		type := string(file[at + 4:][:4])
		if type[0] < 'a' || type == "tRNS" { append(&kept, ..file[at:][:size]) }
		at += size
	}
	return kept[:]
}
