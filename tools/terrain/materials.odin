package terrain_tool

import "../../terrain"
import "core:fmt"
import "core:image/jpeg"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:os"
import "core:sync"
import "core:time"

/*
Pieces of real ground, photographed by Poly Haven, who gave them away without any conditions (CC0). Except the forest, which nobody
has from above, so we make that one up.
*/
MATERIALS_FILE   :: "assets/earth/materials.bin"
MATERIALS_CACHE  :: "materials"
MATERIALS_SERVER :: "https://dl.polyhaven.org/file/ph-assets/Textures/jpg/1k"

@(rodata)
MATERIAL_SOURCES := [terrain.Material]string{
	.Canopy  = "",
	.Grass   = "grass_ground",
	.Shrubs  = "forrest_ground_01",
	.Rock    = "aerial_rocks_02",
	.Soil    = "brown_mud_03",
	.Stones  = "rocks_ground_05",
	.Sand    = "coast_sand_01",
	.Snow    = "snow_02",
	.Asphalt = "aerial_asphalt_01",
}

// How much of the differences between hues to remove, and how much of those in brightness to keep.
@(rodata)
MATERIAL_GREY := #partial [terrain.Material]f32{.Grass = 0.3, .Shrubs = 0.4, .Rock = 0.85, .Soil = 0.6, .Stones = 0.5, .Sand = 0.5, .Snow = 1, .Asphalt = 0.8}
@(rodata)
MATERIAL_CONTRAST := [terrain.Material]f32{.Canopy = 1, .Grass = 0.8, .Shrubs = 0.8, .Rock = 0.9, .Soil = 0.45, .Stones = 0.8, .Sand = 0.8, .Snow = 1, .Asphalt = 0.4}

@(private="file") N :: terrain.MATERIAL_PIXELS

// All rows from top to bottom.
@(private="file")
Images :: struct {
	color:  [][3]f32, // linear
	height: []f32,    // 0 to 1
	normal: [][3]f32, // x to the right, y up in the image, z out of it
}

generate_materials :: proc() -> (ok: bool) {
	start := time.tick_now()
	Job :: struct {
		materials: ^terrain.Materials,
		failed:    bool,
	}
	job := Job{materials = new(terrain.Materials)}
	defer free(job.materials)
	parallel(len(terrain.Material), 4, &job, proc(job: ^Job, index: int) {
		material := terrain.Material(index)
		images   := Images{make([][3]f32, N * N), make([]f32, N * N), make([][3]f32, N * N)}
		defer { delete(images.color); delete(images.height); delete(images.normal) }
		if material == .Canopy {
			make_canopy(&images)
		} else if !load_material(MATERIAL_SOURCES[material], &images) {
			sync.atomic_store(&job.failed, true)
			return
		}
		// Mostly keep how bright it is: the game decides the color, and moss on a rock would become bright yellow.
		sum: [3]f64
		for c in images.color { sum += {f64(c.r), f64(c.g), f64(c.b)} }
		sum /= N * N
		average := [3]f32{f32(sum.r), f32(sum.g), f32(sum.b)}
		for &c in images.color {
			ratio := c / average
			grey  := linalg.dot(ratio, [3]f32{0.3, 0.6, 0.1})
			ratio  = linalg.lerp(ratio, [3]f32{grey, grey, grey}, MATERIAL_GREY[material])
			ratio  = linalg.lerp([3]f32{1, 1, 1}, ratio, MATERIAL_CONTRAST[material])
			c = linalg.clamp(ratio * average, 0, 1)
		}
		job.materials.averages[material] = {f32(sum.r), f32(sum.g), f32(sum.b)}
		encode_material(images, &job.materials.images[material])
	})
	if job.failed { return }

	compressed, err := terrain.materials_compress(job.materials)
	defer delete(compressed)
	if err != nil { return }
	if write_err := os.write_entire_file(MATERIALS_FILE, compressed); write_err != nil {
		fmt.eprintfln("cannot write %s: %v", MATERIALS_FILE, write_err)
		return
	}
	fmt.printfln("%s: %.1f MB, in %.0f s", MATERIALS_FILE, f64(len(compressed)) / 1e6, time.duration_seconds(time.tick_since(start)))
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
			case "diff":   for channel, c in pixel { images.color[i][c] = to_linear(channel) }
			case "disp":   images.height[i] = pixel.r
			case "nor_gl": images.normal[i] = pixel * 2 - 1
			}
		}
	}

	even_out(images.color)

	// Use the whole range of heights.
	low, high := images.height[0], images.height[0]
	for h in images.height { low, high = min(low, h), max(high, h) }
	for &h in images.height { h = (h - low) / max(high - low, 0.001) }
	return true
}

/*
Makes large areas equally bright. Otherwise a darker corner becomes a grid from far away, as the image repeats. So divide by a very blurry version
of itself: an average of a square around each pixel, twice, first along rows and then along columns.
*/
@(private="file")
even_out :: proc(colors: [][3]f32) {
	RADIUS :: N / 10
	blurry, line := make([][3]f32, N * N), make([][3]f32, N)
	defer { delete(blurry); delete(line) }
	copy(blurry, colors)
	middle: [3]f32
	for c in colors { middle += c / (N * N) }
	for pass in 0..<4 {
		step, next := 1, N
		if pass % 2 == 1 { step, next = N, 1 }
		for row in 0..<N {
			for &c, i in line { c = blurry[row * next + i * step] }
			sum: [3]f32
			for i in -RADIUS..=RADIUS { sum += line[(i + N) % N] }
			for i in 0..<N {
				blurry[row * next + i * step] = sum / (2 * RADIUS + 1)
				sum += line[(i + RADIUS + 1) % N] - line[(i - RADIUS + N) % N]
			}
		}
	}
	for &c, i in colors { c *= middle / linalg.max(blurry[i], [3]f32{0.001, 0.001, 0.001}) }
}

/*
A forest seen from above: round trees of different sizes and colors, close together. What goes off one side comes back on the other, so that it
repeats without edges.
*/
@(private="file")
make_canopy :: proc(images: ^Images) {
	SIZE  :: 76.0 // m, see MATERIAL_REPEATS in ground.odin
	PIXEL :: SIZE / N
	state := rand.create(7) // always the same forest
	context.random_generator = rand.default_random_generator(&state)

	Tree :: struct { at: [2]f64, radius, top: f64, color: [3]f64 }
	trees: [360]Tree
	for &tree in trees {
		light := rand.float64_range(0.65, 1.4)
		tree = {
			at     = {rand.float64_range(0, SIZE), rand.float64_range(0, SIZE)},
			radius = rand.float64_range(2, 4.2),
			top    = rand.float64_range(6, 10),
			color  = [3]f64{0.022 * rand.float64_range(0.8, 1.35), 0.036, 0.013} * light,
		}
	}
	waves: [40][4]f64 // small bumps: how many go across the image both ways, where they start, and how high
	for &wave in waves {
		wave = {f64(rand.int_range(-90, 91)), f64(rand.int_range(-90, 91)), rand.float64_range(0, math.TAU), 0}
		wave.w = 2.2 / (12 + math.hypot(wave.x, wave.y))
	}

	heights := make([]f64, N * N)
	defer delete(heights)
	for i in 0..<N * N {
		at     := [2]f64{f64(i % N), f64(i / N)} * PIXEL
		bumps  := 0.0
		for wave in waves { bumps += math.sin((at.x * wave.x + at.y * wave.y) / SIZE * math.TAU + wave.z) * wave.w }
		height := 1.0
		color  := [3]f64{0.012, 0.014, 0.007} // the ground below them, in the dark
		for tree in trees {
			from := at - tree.at
			from -= {math.round(from.x / SIZE), math.round(from.y / SIZE)} * SIZE // the nearest of its copies
			d := math.hypot(from.x, from.y) / tree.radius + bumps * 0.25
			if d >= 1 { continue }
			h := tree.top - tree.radius * 0.8 + tree.radius * 0.8 * math.sqrt(1 - d * d) + bumps * 0.5
			if h > height { height, color = h, tree.color * (0.75 + 0.35 * (1 - d) + bumps * 0.3) }
		}
		heights[i] = height
		// Less light gets to lower places.
		dark := clamp((height - 1) / 8, 0, 1) * 0.65 + 0.4
		images.color[i]  = {f32(color.r * dark), f32(color.g * dark), f32(color.b * dark)}
		images.height[i] = f32(clamp(height / 11, 0, 1))
	}
	even_out(images.color)
	for &normal, i in images.normal {
		x, y  := i % N, i / N
		slope := [2]f64{
			heights[y * N + (x + 1) % N] - heights[y * N + (x + N - 1) % N],
			heights[(y + N - 1) % N * N + x] - heights[(y + 1) % N * N + x],
		} / (2 * PIXEL)
		slope /= max(1, linalg.length(slope) / 1.5) // the edge of a tree is a wall, but full of holes
		n := linalg.normalize([3]f64{-slope.x, -slope.y, 1})
		normal = {f32(n.x), f32(n.y), f32(n.z)}
	}
}

@(private="file")
encode_material :: proc(images: Images, out: ^[2][terrain.MATERIAL_BYTES]u8) {
	color  := make([][3]f32, N * N, context.temp_allocator)
	height := make([][3]f32, N * N, context.temp_allocator)
	normal := make([][3]f32, N * N, context.temp_allocator)
	copy(color, images.color)
	for h, i in images.height { height[i] = h }
	copy(normal, images.normal)

	colors, normals: [dynamic]u8
	defer { delete(colors); delete(normals) }
	size := [2]int{N, N}
	for mip in 0..<terrain.MATERIAL_MIPS {
		if mip > 0 {
			half := size / 2
			halve(color,  size, half)
			halve(height, size, half)
			halve(normal, size, half) // gets shorter where they differ, which the shader never sees: it only makes bumps weaker
			size = half
		}
		for top := 0; top < size.y; top += 4 {
			for left := 0; left < size.x; left += 4 {
				append_bc4_block(&colors, height, size, {left, top}, 0, 1, 0)
				append_bc1_block(&colors, color,  size, {left, top})
				append_bc4_block(&normals, normal, size, {left, top}, 0, 0.5, 0.5)
				append_bc4_block(&normals, normal, size, {left, top}, 1, 0.5, 0.5)
			}
		}
	}
	copy(out[0][:], colors[:])
	copy(out[1][:], normals[:])
}

// BC4: like BC1 for a single channel, which becomes `value * scale + offset`. Two numbers of 8 bits, and 3 bits for each pixel that
// choose one of those, or one of 6 steps between them.
@(private="file")
append_bc4_block :: proc(output: ^[dynamic]u8, image: [][3]f32, size, corner: [2]int, channel: int, scale, offset: f32) {
	block: [16]f32
	low, high := f32(1), f32(0)
	for &value, i in block {
		x, y := min(corner.x + i % 4, size.x - 1), min(corner.y + i / 4, size.y - 1)
		value = clamp(image[y * size.x + x][channel] * scale + offset, 0, 1)
		low, high = min(low, value), max(high, value)
	}
	a, b := u8(high * 255 + 0.5), u8(low * 255 + 0.5)
	choices: u64
	if a != b { // the first one is larger, which means that there are 6 steps
		for value, i in block {
			step := int(math.round((f32(a) - value * 255) / f32(int(a) - int(b)) * 7))
			step  = clamp(step, 0, 7)
			choices |= u64(0 if step == 0 else 1 if step == 7 else step + 1) << uint(i * 3)
		}
	}
	append(output, a, b)
	for i in 0..<6 { append(output, u8(choices >> uint(i * 8))) }
}
