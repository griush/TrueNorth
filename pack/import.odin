package pack

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "../gltf"

/*
Imports the models of a glTF file into a pack, with their materials. Generates mesh LODs and block-compressed textures with mipmaps.

The output is the runtime format, without an intermediate representation. On failure, `problem` is a user-facing description.
*/
@(require_results)
add_gltf :: proc(b: ^Builder, path: string, tags := "", options := IMPORT_NORMAL) -> (problem: Problem) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil { return "out of memory" }
	defer virtual.arena_destroy(&arena)
	result_allocator := context.temp_allocator
	{
		context.allocator = virtual.arena_allocator(&arena)
		problem = _add_gltf(b, path, tags, options)
	}
	if text, failed := problem.?; failed { return strings.clone(text, result_allocator) }
	return nil
}

Problem :: gltf.Problem

@(private) Piece        :: gltf.Piece
@(private) Corner       :: gltf.Corner
@(private) Image        :: gltf.Image
@(private) Source_Model :: gltf.Model

#assert(MAX_TEXTURE == gltf.MAX_IMAGE)

Import_Options :: struct {
	details:       [3]Detail,
	pixels:        int, // maximum texture dimension
	leaves_pixels: int, // likewise for foliage, which uses texture atlases
	scale:         f32, // for files with units other than meters
	name:          string, // overrides the name in the file
	author:        string, // overrides the author and license in the file
	nodes:         []string, // names of the root nodes to import, or empty for all
	foliage:       bool, // materials with alpha are foliage. Otherwise they are cutouts or glass, according to their alpha mode.
	low:           bool, // foliage that starts at the ground, as opposed to the crown of a tree. Affects the shading.
	assemblies:    []Assembly, // builds these models out of nodes of the file, in place of its own
	packed_occlusion: bool, // the red channel of the roughness texture is the occlusion, even if the file doesn't reference it
	opaque:        bool, // omits parts with transparent materials, such as grilles
	finest:        f32, // m, omits smaller details of solid models. After scaling.
	opacity:       string, // path of a separate opacity map for the materials with alpha, for files with JPEG textures
}

Assembly :: struct {
	name:  string,
	parts: []Placed_Node,
}

// A copy of a node of the file. Both apply before the scale.
Placed_Node :: struct {
	node:   string,
	at:     [3]f32,
	turned: matrix[3, 3]f32,
}

// Triangle budget per LOD, for foliage. Solid models have continuous LOD, see clusters.odin.
Detail :: struct { leaves, solid: int }

IMPORT_NORMAL :: Import_Options{
	details       = {{22_000, 6_000}, {8_000, 1_600}, {2_500, 400}},
	pixels        = 1024,
	leaves_pixels = 2048,
	scale         = 1,
}

@(private="file")
_add_gltf :: proc(b: ^Builder, path, tags: string, options: Import_Options) -> (problem: Problem) {
	source := gltf.open(path) or_return
	models := gltf.read_models(source) or_return
	if len(options.nodes) > 0 {
		kept := make([]Source_Model, len(options.nodes))
		search: for name, i in options.nodes {
			for model in models {
				if model.name != name { continue }
				kept[i] = model
				continue search
			}
			return fmt.aprintf("it contains no root node with the name %q", name)
		}
		models = kept
	}
	if len(options.assemblies) > 0 { models = _assemble(models, options) or_return }
	if options.opaque {
		for &model in models {
			kept := make([dynamic]Piece)
			for piece in model.pieces { if _surface_of(source.materials[piece.material], options) == .Opaque { append(&kept, piece) } }
			model.pieces = kept[:]
		}
	}
	extras := source.asset.extras
	notice := options.author
	if notice == "" { notice = source.asset.copyright }
	if notice == "" && extras.author != "" { notice = fmt.aprintf("%s, %s, %s", extras.author, extras.license, extras.source) }
	if notice == "" { return "the file has no author or license metadata, so it must be entered manually" }

	for &model, i in models {
		if options.name != "" { model.name = options.name if len(models) == 1 else fmt.aprintf("%s %d", options.name, i + 1) }
		for piece in model.pieces { for &p in piece.points { p *= options.scale } }
	}

	// Validation precedes all modifications, so that a failed import leaves the pack unchanged.
	for model in models {
		if _, exists := builder_find(b^, .Model, model.name); exists { return fmt.aprintf("a model with the name %q already exists", model.name) }
	}
	materials := make(map[int]u32)
	for model in models {
		for piece in model.pieces {
			if piece.material in materials { continue }
			materials[piece.material] = _add_gltf_material(b, source, piece.material, notice, options) or_return
		}
	}
	for model in models {
		is_solid := true
		for piece in model.pieces { is_solid &&= _surface_of(source.materials[piece.material], options) == .Opaque }
		data := _solid_model_make(model, materials, options) if is_solid else _model_make(model, source, materials, options)
		if _, err := builder_add(b, .Model, model.name, notice, data, 16, tags); err != nil { return fmt.aprintf("cannot add the model: %v", err) }
	}
	return nil
}

@(private="file")
_assemble :: proc(models: []Source_Model, options: Import_Options) -> (result: []Source_Model, problem: Problem) {
	result = make([]Source_Model, len(options.assemblies))
	for assembly, a in options.assemblies {
		pieces := make([dynamic]Piece)
		search: for part in assembly.parts {
			for model in models {
				if model.name != part.node { continue }
				for from in model.pieces {
					piece := Piece{from.material, make([][3]f32, len(from.points)), make([]Corner, len(from.corners))}
					for &p, i in piece.points  { p = part.turned * from.points[i] + part.at }
					for &c, i in piece.corners { c = from.corners[i]; c.normal = part.turned * c.normal }
					append(&pieces, piece)
				}
				continue search
			}
			return nil, fmt.aprintf("it contains no root node with the name %q", part.node)
		}
		result[a] = {assembly.name, pieces[:]}
	}
	return result, nil
}

@(private="file")
_surface_of :: proc(m: gltf.Material, options: Import_Options) -> Surface {
	has_alpha := m.alphaMode == "MASK" || m.alphaMode == "BLEND"
	switch {
	case has_alpha && options.foliage:                          return .Foliage
	case m.extensions.KHR_materials_transmission.transmissionFactor > 0: return .Glass
	case m.alphaMode == "MASK":                                 return .Cutout
	case m.alphaMode == "BLEND":                                return .Glass
	}
	return .Opaque
}

@(private="file")
_add_gltf_material :: proc(b: ^Builder, source: gltf.Source, index: int, notice: string, options: Import_Options) -> (id: u32, problem: Problem) {
	from := source.materials[index]
	name := from.name if from.name != "" else fmt.aprintf("material %d", index + 1)
	// Generic material names such as "Material" or "Leaves" are common, so collisions are renamed.
	for n, first := 2, name; ; n += 1 {
		if _, taken := builder_find(b^, .Material, name); !taken { break }
		name = fmt.aprintf("%s %d", first, n)
	}

	surface   := _surface_of(from, options)
	has_alpha := surface != .Opaque
	is_tested := surface == .Foliage || surface == .Cutout
	most      := options.leaves_pixels if surface == .Foliage else options.pixels
	color := Image{4, make([][4]f32, 16)} // white, for untextured materials
	for &p in color.pixels { p = 1 }
	if texture, has_image := from.pbrMetallicRoughness.baseColorTexture.?; has_image { color = gltf.read_image(source, texture) or_return }
	if has_alpha && options.opacity != "" {
		bytes, read_err := os.read_entire_file(options.opacity, context.allocator)
		if read_err != nil { return 0, fmt.aprintf("cannot read %s: %v", options.opacity, read_err) }
		opacity := gltf.image_decode(bytes, options.opacity) or_return
		if opacity.size != color.size { return 0, fmt.aprintf("the size of the opacity map %s differs from the texture", options.opacity) }
		for &p, i in color.pixels { p.a = opacity.pixels[i].r }
	}
	factor   := from.pbrMetallicRoughness.baseColorFactor.? or_else 1
	factor.a *= 1 - from.extensions.KHR_materials_transmission.transmissionFactor if surface == .Glass else 1
	alpha: f32
	for &p in color.pixels {
		for c in 0..<3 { p[c] = to_linear(p[c]) * factor[c] }
		p.a   *= factor.a
		alpha += p.a / f32(len(color.pixels))
	}
	if has_alpha && alpha > 0.999 { return 0, fmt.aprintf("the material %q is transparent, but its texture has no alpha channel. Use PNG instead of JPEG", name) }
	color = resize(color, most)
	material := Material{surface = surface, cut = from.alphaCutoff.? or_else 0.5 if is_tested else 0}
	material.average = average_color(color.pixels)

	size   := [2]int{color.size.x, color.size.y}
	format := Texture_Format.BC3 if has_alpha else .BC1
	bytes  := _encode_tested(color, material.cut) if is_tested else _encode(color, format)
	material.color = _add_texture(b, fmt.aprintf("%s color", name), notice, bytes, format, size) or_return
	// Leaves are shaded with the smoothed normals of the crown, where normal maps would only add noise.
	normal: Image
	if bumps, has_bumps := from.normalTexture.?; has_bumps && surface != .Foliage {
		normal = gltf.read_image(source, bumps) or_return
		for &p in normal.pixels { p = p * 2 - 1 }
		normal = resize(normal, options.pixels)
		material.normal = _add_texture(b, fmt.aprintf("%s normal", name), notice, _encode(normal, .BC5), .BC5, normal.size) or_return
	}
	_add_orm(b, source, from, surface, normal, name, notice, options, &material) or_return
	added, err := builder_add(b, .Material, name, notice, mem.ptr_to_bytes(&material), 4)
	if err != nil { return 0, fmt.aprintf("cannot add the material: %v", err) }
	return added, nil
}

/*
Occlusion, roughness and metalness. Constant values are stored in the material instead of a texture. Foliage has no specular reflection, and therefore no
texture either.
*/
@(private="file")
_add_orm :: proc(b: ^Builder, source: gltf.Source, from: gltf.Material, surface: Surface, normal: Image, name, notice: string, options: Import_Options, material: ^Material) -> (problem: Problem) {
	pbr := from.pbrMetallicRoughness
	if _, is_legacy := from.extensions.KHR_materials_pbrSpecularGlossiness.?; is_legacy {
		material.average_orm = DEFAULT_ORM
		return nil
	}
	factor := [3]f32{1, clamp(pbr.roughnessFactor.? or_else 1, 0, 1), clamp(pbr.metallicFactor.? or_else 1, 0, 1)}
	material.average_orm = factor
	if surface == .Foliage { return nil }

	orm, has_maps := read_orm(source, from, options.pixels, options.packed_occlusion) or_return
	if !has_maps { return nil }
	material.average_orm = average_orm(orm.pixels)

	blocks := make([dynamic]u8)
	append_orm_mipmaps(&blocks, orm.pixels, normal.pixels if normal.size == orm.size else nil, orm.size)
	material.orm = _add_texture(b, fmt.aprintf("%s orm", name), notice, blocks[:], .BC1_Linear, orm.size) or_return
	return nil
}

/*
Occlusion, roughness and metalness of a material, including its factors. Images larger than `most` are reduced. With `packed_occlusion`, the red channel of
the roughness map is always occlusion, otherwise only if the material says so.
*/
read_orm :: proc(source: gltf.Source, from: gltf.Material, most: int, packed_occlusion := false) -> (orm: Image, has_maps: bool, problem: Problem) {
	pbr    := from.pbrMetallicRoughness
	factor := [3]f32{1, clamp(pbr.roughnessFactor.? or_else 1, 0, 1), clamp(pbr.metallicFactor.? or_else 1, 0, 1)}
	rough, has_rough := pbr.metallicRoughnessTexture.?
	open, has_open   := from.occlusionTexture.?
	if !has_rough && !has_open { return }
	if has_rough {
		orm = gltf.read_image(source, rough) or_return
		if !has_open && !packed_occlusion { for &p in orm.pixels { p.r = 1 } } // the red channel is undefined
		orm = resize(orm, most)
	}
	if has_open && (!has_rough || open.index != rough.index) {
		occlusion := resize(gltf.read_image(source, open.texture) or_return, most)
		if !has_rough {
			orm = occlusion
			for &p in orm.pixels { p.g, p.b = 1, 1 }
		} else {
			for &p, i in orm.pixels { // nearest, as the sizes usually match
				at := [2]int{i % orm.size.x, i / orm.size.x} * occlusion.size / orm.size
				p.r = occlusion.pixels[at.y * occlusion.size.x + at.x].r
			}
		}
	}
	strength := clamp(open.strength.? or_else 1, 0, 1) if has_open else 1
	for &p in orm.pixels { p = {1 + (p.r - 1) * strength, p.g * factor.g, p.b * factor.b, 0} }
	return orm, true, nil
}

average_color :: proc(pixels: [][4]f32) -> [3]f32 {
	sum: [4]f64
	for p in pixels { sum += {f64(p.r * p.a), f64(p.g * p.a), f64(p.b * p.a), f64(p.a)} }
	sum /= max(sum.a, 1e-9)
	return {f32(sum.r), f32(sum.g), f32(sum.b)}
}

@(private="file")
_add_texture :: proc(b: ^Builder, name, notice: string, blocks: []u8, format: Texture_Format, size: [2]int) -> (id: u32, problem: Problem) {
	added, err := builder_add_texture(b, name, notice, blocks, format, size)
	if err != nil { return 0, fmt.aprintf("cannot add an image: %v", err) }
	return added, nil
}

// `blocks` contains the full mip chain, down to 1 x 1.
@(require_results)
builder_add_texture :: proc(b: ^Builder, name, notice: string, blocks: []u8, format: Texture_Format, size: [2]int) -> (id: u32, err: Error) {
	header := Texture_Header{format = format, width = u32(size.x), height = u32(size.y), mipmaps = u32(mipmap_count(size))}
	data   := make([]u8, size_of(header) + len(blocks)) or_return
	defer delete(data)
	copy(data, mem.ptr_to_bytes(&header))
	copy(data[size_of(header):], blocks)
	return builder_add(b, .Texture, name, notice, data, block_size(format))
}

mipmap_count :: proc(size: [2]int) -> (count: int) {
	for n := max(size.x, size.y); n > 0; n /= 2 { count += 1 }
	return
}

// Downscales to the largest powers of 2 within `most` and the image size, with an area-weighted box filter.
resize :: proc(image: Image, most: int) -> Image {
	size := [2]int{1, 1}
	for n, i in image.size { for size[i] * 2 <= min(n, most) { size[i] *= 2 } }
	if size == image.size { return image }

	// Separable: rows first, then columns.
	along :: proc(from: [][4]f32, count, next, lines, line_next: int, to: int) -> [][4]f32 {
		out := make([][4]f32, lines * to)
		scale := f32(count) / f32(to)
		for line in 0..<lines {
			for i in 0..<to {
				low, high := f32(i) * scale, f32(i + 1) * scale
				sum: [4]f32
				for n := int(low); n < count && f32(n) < high; n += 1 {
					sum += from[line * line_next + n * next] * (min(high, f32(n + 1)) - max(low, f32(n)))
				}
				out[line * to + i] = sum / scale
			}
		}
		return out
	}
	rows    := along(image.pixels, image.size.x, 1, image.size.y, image.size.x, size.x)
	columns := along(rows, image.size.y, size.x, size.x, 1, size.y) // transposed
	result  := Image{size, make([][4]f32, size.x * size.y)}
	for x in 0..<size.x { for y in 0..<size.y { result.pixels[y * size.x + x] = columns[x * size.y + y] } }
	return result
}

@(private="file")
_encode :: proc(image: Image, format: Texture_Format) -> []u8 {
	out := make([dynamic]u8)
	append_mipmaps(&out, image.pixels, image.size, format)
	return out[:]
}

// Full mip chain, largest first. Colors are linear, and normals are -1 to 1.
append_mipmaps :: proc(out: ^[dynamic]u8, pixels: [][4]f32, full: [2]int, format: Texture_Format) {
	level := make([][4]f32, len(pixels))
	defer delete(level)
	copy(level, pixels)
	size  := full
	count := mipmap_count(size)
	for mipmap in 0..<count {
		if mipmap > 0 {
			half := [2]int{max(size.x / 2, 1), max(size.y / 2, 1)}
			halve(level, size, half)
			size = half
		}
		append_blocks(out, level[:size.x * size.y], size, format)
	}
}

/*
The same for occlusion, roughness and metalness, in BC1_Linear.

The mipmaps of a normal map are smoother than the surface that they represent. The lost variance of the slopes is therefore added to the roughness, as in
"Specular Lobe-Aware Filtering" by Tokuyoshi and Kaplanyan: in terms of the GGX parameter a, the square of the roughness, a² increases by twice the
variance per axis. `normals` have the same size, are -1 to 1, and optional.
*/
append_orm_mipmaps :: proc(out: ^[dynamic]u8, orm, normals: [][4]f32, full: [2]int) {
	assert(normals == nil || len(normals) == len(orm))
	level   := make([][4]f32, len(orm)) // with a² in place of the roughness
	slopes  := make([][4]f32, len(orm)) // x, y, and the sum of their squares
	encoded := make([][4]f32, len(orm))
	defer { delete(level); delete(slopes); delete(encoded) }
	for p, i in orm {
		a := p.g * p.g
		level[i] = {p.r, a * a, p.b, 0}
		if normals != nil {
			slope    := normals[i].xy / max(normals[i].z, 0.35) // limited as in ground_material.slang
			slopes[i] = {slope.x, slope.y, linalg.dot(slope, slope), 0}
		}
	}
	size := full
	for mipmap in 0..<mipmap_count(full) {
		if mipmap > 0 {
			half := [2]int{max(size.x / 2, 1), max(size.y / 2, 1)}
			halve(level,  size, half)
			halve(slopes, size, half)
			size = half
		}
		count := size.x * size.y
		for p, i in level[:count] {
			s    := slopes[i]
			lost := max(s.z - s.x * s.x - s.y * s.y, 0) // sum of both axes
			encoded[i] = {p.r, math.pow(min(p.g + lost, 1), 0.25), p.b, 0}
		}
		append_blocks(out, encoded[:count], size, .BC1_Linear)
	}
}

average_orm :: proc(pixels: [][4]f32) -> [3]f32 {
	sum: [3]f64
	for p in pixels { sum += {f64(p.r), f64(p.g), f64(p.b)} }
	sum /= f64(max(len(pixels), 1))
	return {f32(sum.r), f32(sum.g), f32(sum.b)}
}

append_blocks :: proc(out: ^[dynamic]u8, pixels: [][4]f32, size: [2]int, format: Texture_Format) {
	for top := 0; top < size.y; top += 4 {
		for left := 0; left < size.x; left += 4 {
			switch format {
			case .BC1:
				append_bc1_block(out, pixels, size, {left, top})
			case .BC3:
				append_bc4_block(out, pixels, size, {left, top}, 3, 1, 0)
				append_bc1_block(out, pixels, size, {left, top})
			case .BC5:
				append_bc4_block(out, pixels, size, {left, top}, 0, 0.5, 0.5)
				append_bc4_block(out, pixels, size, {left, top}, 1, 0.5, 0.5)
			case .BC1_Linear:
				append_bc1_block(out, pixels, size, {left, top}, linear = true)
			}
		}
	}
}

// Additional processing for alpha-tested textures.
@(private="file")
_encode_tested :: proc(image: Image, cut: f32) -> []u8 {
	// Texels outside of the leaves have arbitrary colors, which would bleed into the mipmaps. They are filled with the color of the nearest leaves, taken
	// from the coarser mip levels.
	levels := make([dynamic]Image)
	first  := Image{image.size, make([][4]f32, len(image.pixels))}
	solid  := 0
	for p, i in image.pixels {
		first.pixels[i] = {p.r * p.a, p.g * p.a, p.b * p.a, p.a}
		if p.a > cut { solid += 1 }
	}
	append(&levels, first)
	for len(levels[len(levels) - 1].pixels) > 1 {
		last  := levels[len(levels) - 1]
		half  := [2]int{max(last.size.x / 2, 1), max(last.size.y / 2, 1)}
		level := make([][4]f32, len(last.pixels))
		copy(level, last.pixels)
		halve(level, last.size, half)
		append(&levels, Image{half, level[:half.x * half.y]})
	}
	#reverse for level, l in levels {
		for &p, i in level.pixels {
			behind := [3]f32{}
			if l + 1 < len(levels) {
				larger := levels[l + 1]
				at     := [2]int{i % level.size.x, i / level.size.x} / 2
				at      = {min(at.x, larger.size.x - 1), min(at.y, larger.size.y - 1)}
				behind  = larger.pixels[at.y * larger.size.x + at.x].rgb
			} else if p.a > 0 {
				behind = p.rgb / p.a
			}
			p.rgb += behind * (1 - p.a)
		}
	}

	// Coverage preservation: thin features such as needles would fail the alpha test at coarse mip levels. Alpha is scaled per level to keep the
	// fraction of opaque texels constant.
	out := make([dynamic]u8)
	for level in levels {
		if level.size.x >= 8 && level.size.y >= 8 {
			STEPS :: 256
			count: [STEPS]int
			for p in level.pixels { count[clamp(int(p.a * STEPS), 0, STEPS - 1)] += 1 }
			wanted := f32(solid) / f32(len(image.pixels)) * f32(len(level.pixels))
			step, sum := STEPS - 1, 0
			for ; step > 0; step -= 1 {
				sum += count[step]
				if f32(sum) >= wanted { break }
			}
			scale := cut / max((f32(step) + 0.5) / STEPS, 0.02)
			for &p in level.pixels { p.a = min(p.a * scale, 1) }
		}
		append_blocks(&out, level.pixels, level.size, .BC3)
	}
	return out[:]
}

@(private="file")
_model_make :: proc(model: Source_Model, source: gltf.Source, materials: map[int]u32, options: Import_Options) -> []u8 {
	is_leaves :: proc(source: gltf.Source, options: Import_Options, p: Piece) -> bool { return _surface_of(source.materials[p.material], options) == .Foliage }
	// The triangle budget is distributed by surface area, separately for solid and foliage parts. The original triangle count is not a useful
	// weight.
	total: [2]f32
	areas := make([]f32, len(model.pieces))
	for p, i in model.pieces {
		for t := 0; t < len(p.corners); t += 3 { areas[i] += _area(p, t) }
		total[int(is_leaves(source, options, p))] += areas[i]
	}

	all: [len(options.details)][]Piece
	for detail, v in options.details {
		all[v] = make([]Piece, len(model.pieces))
		for p, i in model.pieces {
			if is_leaves(source, options, p) {
				all[v][i] = _simplify_leaves(p, max(int(f32(detail.leaves) * areas[i] / total[1]), 50))
			} else if total[1] == 0 {
				all[v][i] = _simplify_solid(p, max(len(p.corners) / 3 >> uint(2 * v), 120)) // the budgets are for trunks and branches
			} else {
				all[v][i] = _simplify_solid(p, max(int(f32(detail.solid) * areas[i] / total[0]), 120))
			}
		}
	}

	Box :: struct { low, high: [3]f32 }
	include :: proc(box: ^Box, p: Piece) {
		for c in p.corners {
			box.low  = linalg.min(box.low,  p.points[c.point])
			box.high = linalg.max(box.high, p.points[c.point])
		}
	}
	everything := Box{math.INF_F32, -math.INF_F32}
	crown      := everything
	for pieces, v in all {
		for p in pieces {
			include(&everything, p)
			if v == 0 && is_leaves(source, options, p) { include(&crown, p) }
		}
	}
	header := Model_Header{low = everything.low, size = linalg.max(everything.high - everything.low, [3]f32{1e-3, 1e-3, 1e-3})}
	if total[1] == 0 { crown = everything }
	center := (crown.low + crown.high) / 2
	if options.low { center.z = crown.low.z }
	radius := linalg.max((crown.high - crown.low) / 2, [3]f32{1e-3, 1e-3, 1e-3})
	if options.low { radius.z *= 2 }

	vertices := make([dynamic]Vertex)
	indices  := make([dynamic]u32)
	versions := make([dynamic]Version)
	parts    := make([dynamic]Part)
	for pieces in all {
		append(&versions, Version{first_part = u32(len(parts))})
		for piece in pieces {
			if len(piece.corners) == 0 { continue }
			// Textures wrap, so UVs are reduced to a small range.
			uvs := make([][2]f32, len(piece.corners))
			low, high := [2]f32{math.INF_F32, math.INF_F32}, [2]f32{-math.INF_F32, -math.INF_F32}
			for t := 0; t < len(uvs); t += 3 {
				c := piece.corners[t:][:3]
				start := [2]f32{math.floor(min(c[0].uv.x, c[1].uv.x, c[2].uv.x)), math.floor(min(c[0].uv.y, c[1].uv.y, c[2].uv.y))}
				for k in 0..<3 {
					uvs[t + k] = c[k].uv - start
					low, high  = linalg.min(low, uvs[t + k]), linalg.max(high, uvs[t + k])
				}
			}
			part := Part{
				material    = materials[piece.material],
				first_index = u32(len(indices)),
				index_count = u32(len(piece.corners)),
				uv_low      = low,
				uv_size     = linalg.max(high - low, [2]f32{1e-6, 1e-6}),
			}
			known  := make(map[Vertex]u32)
			leaves := is_leaves(source, options, piece)
			for c, i in piece.corners {
				position    := piece.points[c.point]
				from_center := (position - center) / radius
				away        := linalg.length(from_center)
				normal      := c.normal / max(linalg.length(c.normal), 1e-9)
				if leaves {
					// Per-leaf normals cause noisy shading. They are replaced by the normals of the crown's enclosing shape.
					// Low plants have few leaves, which remain distinguishable, so more of their own orientation is preserved, for the visible side from above.
					own   := normal * (0.35 if !options.low else 0.9 if normal.z >= 0 else -0.9)
					normal = from_center / max(away, 1e-6) + own + {0, 0, 0.25}
				}
				if linalg.length(normal) < 1e-6 { normal = {0, 0, 1} }

				vertex: Vertex
				for n, k in (position - header.low) / header.size { vertex.position[k] = fraction(n) }
				for n, k in (uvs[i] - low) / part.uv_size { vertex.uv[k] = fraction(n) }
				// Precomputed ambient occlusion inside the crown. Not applied to models without foliage, such as rocks.
				vertex.open   = fraction(math.pow(min(away, 1), 1.5) * 0.75 + 0.25) if total[1] > 0 else max(u16)
				vertex.normal = fold_direction(normal)

				// Deduplicates identical vertices.
				number, found := known[vertex]
				if !found {
					number = u32(len(vertices))
					append(&vertices, vertex)
					known[vertex] = number
				}
				append(&indices, number)
			}
			append(&parts, part)
			versions[len(versions) - 1].part_count += 1
		}
	}
	return _model_bytes(header, vertices[:], indices[:], versions[:], parts[:], nil, nil, context.allocator)
}

// To 16-bit unorm.
fraction :: proc(n: f32) -> u16 { return u16(clamp(n, 0, 1) * 65535 + 0.5) }

// Octahedral normal encoding. Decoded by `unfold` in model.slang.
fold_direction :: proc(direction: [3]f32) -> [2]u16 {
	d := direction / (abs(direction.x) + abs(direction.y) + abs(direction.z))
	p := d.xy
	if d.z < 0 { p = {(1 - abs(d.y)) * (1 if d.x >= 0 else -1), (1 - abs(d.x)) * (1 if d.y >= 0 else -1)} }
	return {fraction(p.x * 0.5 + 0.5), fraction(p.y * 0.5 + 0.5)}
}
