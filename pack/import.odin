package pack

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:strings"

/*
Adds the models of a glTF file to a pack, with their materials. It makes simpler versions of them for further away, and smaller images in
a format that graphics cards can read directly.

What comes out is exactly what the game draws, so there is no other kind of model in between. If that isn't possible, `problem` says why, for
whoever made the file.
*/
@(require_results)
add_gltf :: proc(b: ^Builder, path: string, tags := "", options := IMPORT_NORMAL) -> (problem: Problem) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil { return "there is not enough memory" }
	defer virtual.arena_destroy(&arena)
	result_allocator := context.temp_allocator
	{
		context.allocator = virtual.arena_allocator(&arena)
		problem = _add_gltf(b, path, tags, options)
	}
	if text, failed := problem.?; failed { return strings.clone(text, result_allocator) }
	return nil
}

// What is wrong with a file, or nil.
Problem :: union { string }

Import_Options :: struct {
	details:       [3]Detail,
	pixels:        int, // the largest width and height of images
	leaves_pixels: int, // more, as one image has many of them
	scale:         f32, // for files that are not in meters
	name:          string, // instead of the one in the file
	author:        string, // the same. Who made it, and what others may do with it.
}

// How many triangles a version of a model can have.
Detail :: struct { leaves, solid: int }

IMPORT_NORMAL :: Import_Options{
	details       = {{22_000, 6_000}, {8_000, 1_600}, {2_500, 400}},
	pixels        = 1024,
	leaves_pixels = 2048,
	scale         = 1,
}

@(private="file")
_add_gltf :: proc(b: ^Builder, path, tags: string, options: Import_Options) -> (problem: Problem) {
	source := _gltf_open(path) or_return
	models := _gltf_models(source) or_return
	extras := source.asset.extras
	notice := options.author
	if notice == "" { notice = source.asset.copyright }
	if notice == "" && extras.author != "" { notice = fmt.aprintf("%s, %s, %s", extras.author, extras.license, extras.source) }
	if notice == "" { return "it doesn't say who made it, so write that too" }

	for &model, i in models {
		if options.name != "" { model.name = options.name if len(models) == 1 else fmt.aprintf("%s %d", options.name, i + 1) }
		for piece in model.pieces { for &p in piece.points { p *= options.scale } }
	}

	// First everything that can go wrong, so that a pack never gets half of a file.
	for model in models {
		if _, exists := builder_find(b^, .Model, model.name); exists { return fmt.aprintf("there is already a model called %q", model.name) }
	}
	materials := make(map[int]u32)
	for model in models {
		for piece in model.pieces {
			if piece.material in materials { continue }
			materials[piece.material] = _add_gltf_material(b, source, piece.material, notice, options) or_return
		}
	}
	for model in models {
		data := _model_make(model, source, materials, options)
		if _, err := builder_add(b, .Model, model.name, notice, data, 16, tags); err != nil { return fmt.aprintf("cannot add the model: %v", err) }
	}
	return nil
}

@(private="file")
_has_holes :: proc(m: Gltf_Material) -> bool { return m.alphaMode == "MASK" || m.alphaMode == "BLEND" }

@(private="file")
_add_gltf_material :: proc(b: ^Builder, source: Gltf_Source, index: int, notice: string, options: Import_Options) -> (id: u32, problem: Problem) {
	from := source.materials[index]
	name := from.name if from.name != "" else fmt.aprintf("material %d", index + 1)
	// Many files have a "Material" or "Leaves", and each is another one.
	for n, first := 2, name; ; n += 1 {
		if _, taken := builder_find(b^, .Material, name); !taken { break }
		name = fmt.aprintf("%s %d", first, n)
	}

	holes := _has_holes(from)
	most  := options.leaves_pixels if holes else options.pixels
	color := Image{4, make([][4]f32, 16)} // a white one, for those that are a single color
	for &p in color.pixels { p = 1 }
	if texture, has_image := from.pbrMetallicRoughness.baseColorTexture.?; has_image { color = _gltf_image(source, texture) or_return }
	factor := from.pbrMetallicRoughness.baseColorFactor.? or_else 1
	alpha: f32
	for &p in color.pixels {
		for c in 0..<3 { p[c] = to_linear(p[c]) * factor[c] }
		p.a   *= factor.a
		alpha += p.a / f32(len(color.pixels))
	}
	if holes && alpha > 0.999 { return 0, fmt.aprintf("the material %q should be transparent, but its image has no transparency. Is it a JPEG? Use PNG.", name) }
	color = _resize(color, most)
	material := Material{cut = from.alphaCutoff.? or_else 0.5 if holes else 0}
	material.average = average_color(color.pixels)

	size  := [2]int{color.size.x, color.size.y}
	bytes := _encode_leaves(color, material.cut) if holes else _encode(color, .BC1)
	material.color = _add_texture(b, fmt.aprintf("%s color", name), notice, bytes, .BC3 if holes else .BC1, size) or_return
	// Leaves are lit as a part of the whole tree, so there each bump would only be noise.
	if bumps, has_bumps := from.normalTexture.?; has_bumps && !holes {
		normal := _gltf_image(source, bumps) or_return
		for &p in normal.pixels { p = p * 2 - 1 }
		normal = _resize(normal, options.pixels)
		material.normal = _add_texture(b, fmt.aprintf("%s normal", name), notice, _encode(normal, .BC5), .BC5, normal.size) or_return
	}
	added, err := builder_add(b, .Material, name, notice, mem.ptr_to_bytes(&material), 4)
	if err != nil { return 0, fmt.aprintf("cannot add the material: %v", err) }
	return added, nil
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

// `blocks` are all mipmaps, until the one of a single pixel.
@(require_results)
builder_add_texture :: proc(b: ^Builder, name, notice: string, blocks: []u8, format: Texture_Format, size: [2]int) -> (id: u32, err: Error) {
	header := Texture_Header{format = format, width = u32(size.x), height = u32(size.y), mipmaps = u32(mipmap_count(size))}
	data   := make([]u8, size_of(header) + len(blocks)) or_return
	defer delete(data)
	copy(data, mem.ptr_to_bytes(&header))
	copy(data[size_of(header):], blocks)
	return builder_add(b, .Texture, name, notice, data, 8 if format == .BC1 else 16)
}

mipmap_count :: proc(size: [2]int) -> (count: int) {
	for n := max(size.x, size.y); n > 0; n /= 2 { count += 1 }
	return
}

// To the largest powers of 2 that fit in `most` and in the image. Each new pixel is the average of what it covers.
@(private="file")
_resize :: proc(image: Image, most: int) -> Image {
	size := [2]int{1, 1}
	for n, i in image.size { for size[i] * 2 <= min(n, most) { size[i] *= 2 } }
	if size == image.size { return image }

	// First all rows, and then all columns.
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
	columns := along(rows, image.size.y, size.x, size.x, 1, size.y) // on its side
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

// All mipmaps, from the largest. Colors are linear, and normals from -1 to 1.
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
			}
		}
	}
}

// For images with holes, which need two more things than others.
@(private="file")
_encode_leaves :: proc(image: Image, cut: f32) -> []u8 {
	// Around a leaf the image can have any color. Smaller versions would mix it in, so first fill it with that of the nearest leaves:
	// those are what is left when it is made so small that they reach there.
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

	// Needles are thinner than a pixel from far away, and then nothing would be left of them. So keep the same part of the image solid, by
	// making everything more or less transparent.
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
_model_make :: proc(model: Source_Model, source: Gltf_Source, materials: map[int]u32, options: Import_Options) -> []u8 {
	is_leaves :: proc(source: Gltf_Source, p: Piece) -> bool { return _has_holes(source.materials[p.material]) }
	// Each part gets as many triangles as its share of the area, of what is solid or of leaves. How many it had says nothing about that.
	total: [2]f32
	areas := make([]f32, len(model.pieces))
	for p, i in model.pieces {
		for t := 0; t < len(p.corners); t += 3 { areas[i] += _area(p, t) }
		total[int(is_leaves(source, p))] += areas[i]
	}

	all: [len(options.details)][]Piece
	for detail, v in options.details {
		all[v] = make([]Piece, len(model.pieces))
		for p, i in model.pieces {
			if is_leaves(source, p) {
				all[v][i] = _simplify_leaves(p, max(int(f32(detail.leaves) * areas[i] / total[1]), 50))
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
			if v == 0 && is_leaves(source, p) { include(&crown, p) }
		}
	}
	header := Model_Header{low = everything.low, size = linalg.max(everything.high - everything.low, [3]f32{1e-3, 1e-3, 1e-3})}
	if total[1] == 0 { crown = everything }
	center := (crown.low + crown.high) / 2
	radius := linalg.max((crown.high - crown.low) / 2, [3]f32{1e-3, 1e-3, 1e-3})

	vertices := make([dynamic]Vertex)
	indices  := make([dynamic]u32)
	versions := make([dynamic]Version)
	parts    := make([dynamic]Part)
	for pieces in all {
		append(&versions, Version{first_part = u32(len(parts))})
		for piece in pieces {
			if len(piece.corners) == 0 { continue }
			// Textures repeat, so small numbers are enough.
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
			leaves := is_leaves(source, piece)
			for c, i in piece.corners {
				position    := piece.points[c.point]
				from_center := (position - center) / radius
				away        := linalg.length(from_center)
				normal      := c.normal / max(linalg.length(c.normal), 1e-9)
				if leaves {
					// Light on thousands of flat leaves is only noise. Lit like the round shape that they are a part of, they look like a tree.
					normal = from_center / max(away, 1e-6) + normal * 0.35 + {0, 0, 0.25}
				}
				if linalg.length(normal) < 1e-6 { normal = {0, 0, 1} }

				vertex: Vertex
				for n, k in (position - header.low) / header.size { vertex.position[k] = fraction(n) }
				for n, k in (uvs[i] - low) / part.uv_size { vertex.uv[k] = fraction(n) }
				// Little light gets to the middle of the crown. Things without leaves, such as rocks, have no inside.
				vertex.open   = fraction(math.pow(min(away, 1), 1.5) * 0.75 + 0.25) if total[1] > 0 else max(u16)
				vertex.normal = fold_direction(normal)

				// Corners that are the same become one.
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
	return _model_bytes(header, vertices[:], indices[:], versions[:], parts[:], context.allocator)
}

@(private="file")
fraction :: proc(n: f32) -> u16 { return u16(clamp(n, 0, 1) * 65535 + 0.5) }

// A direction as two numbers: the 8 sides of an octahedron, unfolded into a square. `unfold` in model.slang does the opposite.
fold_direction :: proc(direction: [3]f32) -> [2]u16 {
	d := direction / (abs(direction.x) + abs(direction.y) + abs(direction.z))
	p := d.xy
	if d.z < 0 { p = {(1 - abs(d.y)) * (1 if d.x >= 0 else -1), (1 - abs(d.x)) * (1 if d.y >= 0 else -1)} }
	return {fraction(p.x * 0.5 + 0.5), fraction(p.y * 0.5 + 0.5)}
}
