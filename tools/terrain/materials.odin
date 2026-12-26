package terrain_tool

import "../../pack"
import "core:fmt"
import "core:image/jpeg"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:time"

/*
Pieces of real ground, photographed by Poly Haven, who gave them away without any conditions (CC0). Each is a square that repeats without visible
edges, in two images:

- its color, with its height in the fourth channel (BC3)
- which way each point faces, from the left and from above (BC5): the "normal map", which makes light show bumps that aren't in the triangles
*/
MATERIALS_FILE   :: "assets/packs/default.pack"
MATERIALS_CACHE  :: "materials"
MATERIALS_SERVER :: "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k"

Material :: struct {
	name:     string, // where the game finds it, see materials.odin there
	source:   string,
	grey:     f32,    // how much of the differences between hues to remove
	contrast: f32,    // how much of those in brightness to keep
	repeats:  f32,    // see pack.Material
	largest:  f32,
	bumps:    f32,    // how steep they are on average, or 0 for as they are in the photo
}

@(rodata)
MATERIALS := []Material{
	{"Grass",   "grass_ground",      0.3,  0.8,  8,   3, 0}, // 2.4 m
	{"Shrubs",  "forrest_ground_01", 0.4,  0.8,  8,   3, 0},
	{"Rock",    "aerial_rocks_02",   0.85, 0.9,  0.5, 2, 0}, // 38 m
	{"Soil",    "brown_mud_03",      0.6,  0.45, 8,   3, 0},
	{"Stones",  "rocks_ground_05",   0.5,  0.8,  8,   4, 0},
	{"Sand",    "coast_sand_01",     0.5,  0.8,  1,   2, 0}, // 19 m
	{"Snow",    "snow_02",           1,    1,    8,   4, 0},
	// The first one is for stains and cracks, and the others for the grain. Those have to look alike, so that nobody sees where one becomes the next.
	{"Asphalt",      "aerial_asphalt_01", 1, 0.5,  1, 0, 0}, // 19 m
	{"Asphalt new",  "asphalt_track",     1, 0.7,  8, 0, 0.2},
	{"Asphalt worn", "asphalt_pit_lane",  1, 0.7,  8, 0, 0.2},
	{"Asphalt old",  "asphalt_04",        1, 0.7,  4, 0, 0.2}, // 4.8 m
}

@(private="file") N :: 1024 // pixels, both ways

// All rows from top to bottom.
@(private="file")
Images :: struct {
	color:  [][4]f32, // linear, with the height from 0 to 1
	normal: [][4]f32, // x to the right, y up in the image, z out of it
}

generate_materials :: proc() -> (ok: bool) {
	start := time.tick_now()
	Encoded :: struct { average: [3]f32, color, normal: [dynamic]u8 }
	encoded := make([]Encoded, len(MATERIALS))
	defer {
		for e in encoded { delete(e.color); delete(e.normal) }
		delete(encoded)
	}
	parallel(len(MATERIALS), 4, &encoded, proc(encoded: ^[]Encoded, index: int) {
		material := MATERIALS[index]
		images   := Images{make([][4]f32, N * N), make([][4]f32, N * N)}
		defer { delete(images.color); delete(images.normal) }
		if !load_material(material.source, &images) { return }

		// Mostly keep how bright it is: the game decides the color, and moss on a rock would become bright yellow.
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
		e := &encoded[index]
		e.average = average
		// Where bumps differ, their average is shorter. The shader never sees that: it only makes them weaker.
		pack.append_mipmaps(&e.color,  images.color,  N, .BC3)
		pack.append_mipmaps(&e.normal, images.normal, N, .BC5)
	})

	b := pack.builder_create()
	defer pack.builder_destroy(&b)
	// The models of the game are in there too, and they stay.
	if os.exists(MATERIALS_FILE) {
		old, err := pack.open(MATERIALS_FILE)
		if err == nil { err = pack.builder_add_pack(&b, old) }
		if err != nil {
			fmt.eprintfln("cannot read %s: %v", MATERIALS_FILE, err)
			return
		}
		defer pack.close(&old)
		for m in MATERIALS {
			id := pack.find(old, .Material, m.name) or_continue
			if problem, failed := pack.builder_remove(&b, old, id).?; failed {
				fmt.eprintfln("cannot replace %s: %s", m.name, problem)
				return
			}
		}
	}
	add :: proc(b: ^pack.Builder, m: Material, e: Encoded) -> (err: pack.Error) {
		notice   := fmt.tprintf("%s by Poly Haven (polyhaven.com/a/%s), CC0", m.source, m.source)
		material := pack.Material{average = e.average, repeats = m.repeats, largest = m.largest}
		material.color  = pack.builder_add_texture(b, fmt.tprintf("%s color",  m.name), notice, e.color[:],  .BC3, N) or_return
		material.normal = pack.builder_add_texture(b, fmt.tprintf("%s normal", m.name), notice, e.normal[:], .BC5, N) or_return
		_ = pack.builder_add(b, .Material, m.name, notice, mem.ptr_to_bytes(&material), 4) or_return
		return nil
	}
	for m, i in MATERIALS {
		if len(encoded[i].normal) == 0 { return } // it already said why
		if err := add(&b, m, encoded[i]); err != nil {
			fmt.eprintfln("cannot add %s: %v", m.name, err)
			return
		}
	}
	if err := pack.builder_write(&b, MATERIALS_FILE); err != nil {
		fmt.eprintfln("cannot write %s: %v", MATERIALS_FILE, err)
		return
	}
	size: i64
	if info, err := os.stat(MATERIALS_FILE, context.temp_allocator); err == nil { size = info.size }
	fmt.printfln("%s: %.1f MB, in %.0f s", MATERIALS_FILE, f64(size) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}

@(private="file")
load_material :: proc(name: string, images: ^Images) -> (ok: bool) {
	for kind in ([]string{"diff", "disp", "nor_gl"}) {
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
			}
		}
	}

	even_out(images.color)

	// Use the whole range of heights.
	low, high := f32(1), f32(0)
	for c in images.color { low, high = min(low, c.a), max(high, c.a) }
	for &c in images.color { c.a = (c.a - low) / max(high - low, 0.001) }
	return true
}

// Makes large areas equally bright. Otherwise a darker corner becomes a grid from far away, as the image repeats.
@(private="file")
even_out :: proc(colors: [][4]f32) {
	blurry := blur(colors, N / 10)
	defer delete(blurry)
	middle: [3]f32
	for c in colors { middle += c.rgb / (N * N) }
	for &c, i in colors { c.rgb *= middle / linalg.max(blurry[i], [3]f32{0.001, 0.001, 0.001}) }
}

// The same for the grain of asphalt: slopes that are larger than its stones would be stripes towards a low Sun. Then makes all as steep as `bumps`.
@(private="file")
even_out_bumps :: proc(normals: [][4]f32, bumps: f32) {
	for &n in normals { n.xyz /= max(n.z, 0.1) } // now x and y are slopes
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

// The average of a square around each pixel, twice, first along rows and then along columns.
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
