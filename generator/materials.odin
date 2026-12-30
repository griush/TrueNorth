package generator

import "../pack"
import "core:fmt"
import "core:image/jpeg"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:time"

/*
Generates the tileable ground materials in default.pack. Each consists of three textures:

- albedo, with a height map in the alpha channel (BC3)
- tangent-space normal map (BC5)
- occlusion, roughness and metalness (BC1_Linear)
*/
MATERIALS_CACHE  :: "materials"
MATERIALS_SERVER :: "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k"

Material :: struct {
	name:     string, // entry name in the pack
	tags:     string, // purpose, followed by the variant. See `materials_find` in materials.odin of the game.
	source:   string,
	grey:     f32,    // chroma variation to remove, 0 to 1
	contrast: f32,    // luminance variation to preserve
	repeats:  f32,    // see pack.Material
	largest:  f32,
	bumps:    f32,    // RMS slope of the normal map, or 0 to preserve the source
	rough:    f32,    // mean roughness, or 0 to preserve the source
}

@(rodata)
MATERIALS := []Material{
	{"Grass",   "grass",   "grass_ground",      0.3,  0.8,  8,   3, 0, 0}, // 2.4 m
	{"Shrubs",  "shrubs",  "forrest_ground_01", 0.4,  0.8,  8,   3, 0, 0},
	{"Rock",    "rock",    "aerial_rocks_02",   0.85, 0.9,  0.5, 2, 0, 0}, // 38 m
	{"Rock volcanic", "rock volcanic", "dark_rock_02", 0.6, 1, 8, 3, 0, 0},
	{"Soil",    "soil",    "brown_mud_03",      0.6,  0.45, 8,   3, 0, 0.85}, // the source is wet
	{"Stones",  "stones",  "rocks_ground_05",   0.5,  0.8,  8,   4, 0, 0},
	{"Sand",    "sand",    "coast_sand_01",     0.5,  0.8,  1,   2, 0, 0}, // 19 m
	{"Sand desert", "sand desert", "sand_03",  0.6,  0.8,  8,   2, 0, 0},
	{"Snow",    "snow",    "snow_02",           1,    1,    8,   4, 0, 0},
	// The first one provides low-frequency detail such as stains and cracks, and the others the aggregate. The latter must have similar statistics, to
	// hide the transitions. Their normals are flattened, to prevent exaggerated cracks at low sun elevations.
	{"Asphalt",      "asphalt",      "aerial_asphalt_01", 1, 0.5,  1, 0, 0, 0}, // 19 m
	{"Asphalt new",  "asphalt new",  "asphalt_track",     1, 0.7,  8, 0, 0.1, 0},
	{"Asphalt worn", "asphalt worn", "asphalt_pit_lane",  1, 0.7,  8, 0, 0.1, 0},
	{"Asphalt old",  "asphalt old",  "asphalt_04",        1, 0.7,  4, 0, 0.1, 0}, // 4.8 m
	// Buildings. The colors are from their style, so only a part of the chroma variation is preserved.
	{"Roof tiles",    "roof tiles",    "clay_roof_tiles_02",      0.4, 1,   8, 0, 0, 0},
	{"Roof slate",    "roof slate",    "roof_slates_02",          0.8, 1,   8, 0, 0, 0},
	{"Roof bitumen",  "roof bitumen",  "bitumen",                 0.9, 0.8, 4, 0, 0, 0},
	{"Wall brick",    "wall brick",    "red_bricks_02",           0.4, 1,   8, 0, 0, 0},
	{"Wall plaster",  "wall plaster",  "white_plaster_rough_01",  0.8, 1,   8, 0, 0, 0},
	{"Wall concrete", "wall concrete", "precast_concrete_wall",   0.8, 1,   4, 0, 0, 0},
	{"Wall metal",    "wall metal",    "box_profile_metal_sheet", 0.8, 1,   8, 0, 0, 0},
}

@(private="file") N :: 1024 // px, width and height

// Row-major, top to bottom.
@(private="file")
Images :: struct {
	color:  [][4]f32, // linear, with the height in alpha
	normal: [][4]f32, // x is right, y is up in the image, and z is the surface normal
	orm:    [][4]f32, // occlusion, roughness and metalness
}

generate_materials :: proc() -> (ok: bool) {
	start := time.tick_now()
	Encoded :: struct { average, average_orm: [3]f32, color, normal, orm: [dynamic]u8 }
	encoded := make([]Encoded, len(MATERIALS))
	defer {
		for e in encoded { delete(e.color); delete(e.normal); delete(e.orm) }
		delete(encoded)
	}
	parallel(len(MATERIALS), 4, &encoded, proc(encoded: ^[]Encoded, index: int) {
		material := MATERIALS[index]
		images   := Images{make([][4]f32, N * N), make([][4]f32, N * N), make([][4]f32, N * N)}
		defer { delete(images.color); delete(images.normal); delete(images.orm) }
		if !load_material(material.source, &images) { return }

		// Preserves mostly luminance, as the terrain color is applied at runtime and would amplify chroma variation.
		sum: [3]f64
		for c in images.color { sum += {f64(c.r), f64(c.g), f64(c.b)} }
		sum /= N * N
		average := [3]f32{f32(sum.r), f32(sum.g), f32(sum.b)}
		for &c in images.color {
			ratio := c.rgb / average
			grey  := linalg.dot(ratio, [3]f32{0.3, 0.6, 0.1})
			ratio  = linalg.lerp(ratio, [3]f32{grey, grey, grey}, material.grey)
			ratio  = linalg.lerp([3]f32{1, 1, 1}, ratio, material.contrast)
			c.rgb  = linalg.clamp(ratio * average, 0, 1)
		}
		if material.bumps > 0 { even_out_bumps(images.normal, material.bumps) }
		if material.rough > 0 {
			scale := material.rough / pack.average_orm(images.orm).g
			for &p in images.orm { p.g = min(p.g * scale, 1) }
		}
		e := &encoded[index]
		e.average     = average
		e.average_orm = pack.average_orm(images.orm)
		// Averaged normals become shorter. The BC5 encoding discards the length, so this only attenuates the slopes.
		// Their variance is added to the roughness.
		pack.append_mipmaps(&e.color,  images.color,  N, .BC3)
		pack.append_mipmaps(&e.normal, images.normal, N, .BC5)
		pack.append_orm_mipmaps(&e.orm, images.orm, images.normal, N)
	})

	names: [dynamic]string
	defer delete(names)
	for m in MATERIALS { append(&names, m.name) }
	b := default_pack_without(.Material, names[:]) or_return
	defer pack.builder_destroy(&b)
	add :: proc(b: ^pack.Builder, m: Material, e: Encoded) -> (err: pack.Error) {
		notice   := fmt.tprintf("%s by Poly Haven (polyhaven.com/a/%s), CC0", m.source, m.source)
		material := pack.Material{average = e.average, average_orm = e.average_orm, repeats = m.repeats, largest = m.largest}
		material.color  = pack.builder_add_texture(b, fmt.tprintf("%s color",  m.name), notice, e.color[:],  .BC3, N) or_return
		material.normal = pack.builder_add_texture(b, fmt.tprintf("%s normal", m.name), notice, e.normal[:], .BC5, N) or_return
		material.orm    = pack.builder_add_texture(b, fmt.tprintf("%s orm", m.name), notice, e.orm[:], .BC1_Linear, N) or_return
		_ = pack.builder_add(b, .Material, m.name, notice, mem.ptr_to_bytes(&material), 4, m.tags) or_return
		return nil
	}
	for m, i in MATERIALS {
		if len(encoded[i].orm) == 0 { return } // the error has already been reported
		if err := add(&b, m, encoded[i]); err != nil {
			fmt.eprintfln("cannot add %s: %v", m.name, err)
			return
		}
	}
	return default_pack_write(&b, start)
}

@(private="file")
load_material :: proc(name: string, images: ^Images) -> (ok: bool) {
	for kind in ([]string{"diff", "disp", "nor_gl", "arm"}) {
		path := cached(fmt.tprintf(MATERIALS_CACHE + "/%s_%s.jpg", name, kind))
		download(fmt.tprintf("%s/%s/%s_%s_1k.jpg", MATERIALS_SERVER, name, name, kind), path) or_return
		file, err := os.read_entire_file(path, context.temp_allocator)
		if err != nil { return }
		image, image_err := jpeg.load_from_bytes(file)
		if image_err != nil || image.width != N || image.height != N || image.depth != 8 {
			print_broken(path)
			return
		}
		defer jpeg.destroy(image)
		for i in 0..<N * N {
			pixel: [3]f32
			for &channel, c in pixel { channel = f32(image.pixels[i * image.channels + min(c, image.channels - 1)]) / 255 }
			switch kind {
			case "diff":   for channel, c in pixel { images.color[i][c] = pack.to_linear(channel) }
			case "disp":   images.color[i].a = pixel.r
			case "nor_gl": images.normal[i].xyz = pixel * 2 - 1
			case "arm":    images.orm[i].xyz    = pixel
			}
		}
	}

	even_out(images.color)
	even_out(images.orm)
	for &p in images.orm { p = linalg.clamp(p, 0, 1) }

	// Normalizes the height range.
	low, high := f32(1), f32(0)
	for c in images.color { low, high = min(low, c.a), max(high, c.a) }
	for &c in images.color { c.a = (c.a - low) / max(high - low, 0.001) }
	return true
}

// Removes low-frequency luminance variation, which would make the tiling visible at a distance.
@(private="file")
even_out :: proc(colors: [][4]f32) {
	blurry := blur(colors, N / 10)
	defer delete(blurry)
	middle: [3]f32
	for c in colors { middle += c.rgb / (N * N) }
	for &c, i in colors { c.rgb *= middle / linalg.max(blurry[i], [3]f32{0.001, 0.001, 0.001}) }
}

// Likewise for asphalt normals: slopes at a scale above the aggregate size cause visible stripes at low sun elevations. Then normalizes the RMS
// slope to `bumps`.
@(private="file")
even_out_bumps :: proc(normals: [][4]f32, bumps: f32) {
	for &n in normals { n.xyz /= max(n.z, 0.1) } // x and y are now slopes
	blurry := blur(normals, N / 50)
	defer delete(blurry)
	sum: f64
	for &n, i in normals {
		n.xy -= blurry[i].xy
		sum  += f64(linalg.dot(n.xy, n.xy)) / 2
	}
	stronger := bumps / f32(math.sqrt(sum / (N * N)))
	for &n in normals { n.xyz = linalg.normalize([3]f32{n.x * stronger, n.y * stronger, 1}) }
}

// Box filter, applied twice per axis.
@(private="file")
blur :: proc(image: [][4]f32, radius: int) -> (blurry: [][3]f32) {
	blurry = make([][3]f32, N * N)
	line  := make([][3]f32, N)
	defer delete(line)
	for c, i in image { blurry[i] = c.xyz }
	for pass in 0..<4 {
		step, next := 1, N
		if pass % 2 == 1 { step, next = N, 1 }
		for row in 0..<N {
			for &c, i in line { c = blurry[row * next + i * step] }
			sum: [3]f32
			for i in -radius..=radius { sum += line[(i + N) % N] }
			for i in 0..<N {
				blurry[row * next + i * step] = sum / f32(2 * radius + 1)
				sum += line[(i + radius + 1) % N] - line[(i - radius + N) % N]
			}
		}
	}
	return
}
