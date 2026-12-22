package terrain_tool

import "../../terrain"
import "core:fmt"
import "core:image/jpeg"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"

/*
The colors of the land, from NASA's Blue Marble: photos by the Terra satellite, put together without clouds, one
image for each month of 2004. The game draws its own snow and sea, so we take those out.
*/
COLORS_FILE   :: "assets/world_colors.bin"
COLORS_CACHE  :: "data/cache/blue-marble"
COLORS_SERVER :: "https://assets.science.nasa.gov/content/dam/science/esd/eo/images/bmng/bmng-base"
MONTHS        := [12]string{
	"january", "february", "march", "april", "may", "june",
	"july", "august", "september", "october", "november", "december",
}

COLORS_WIDTH  :: terrain.WORLD_COLORS_SIZE.x
COLORS_HEIGHT :: terrain.WORLD_COLORS_SIZE.y

generate_world_colors :: proc(land: []bool) -> (ok: bool) {
	start := time.tick_now()
	if err := os.make_directory_all(COLORS_CACHE); err != nil && err != .Exist { return }

	Job :: struct {
		months: [12]^jpeg.Image,
		land:   []bool,
		share:  []f32,    // how much of each pixel is land
		colors: [][3]f32, // linear, and black where we don't know yet
		failed: bool,
	}
	job := Job{land = land}
	job.share  = make([]f32,    COLORS_WIDTH * COLORS_HEIGHT)
	job.colors = make([][3]f32, COLORS_WIDTH * COLORS_HEIGHT)
	defer { delete(job.share); delete(job.colors) }

	fmt.println("Getting satellite images, 21 MB...")
	parallel(12, 4, &job, proc(job: ^Job, month: int) {
		path := fmt.tprintf("%s/2004%02d.jpg", COLORS_CACHE, month + 1)
		if download(fmt.tprintf("%s/%s/world.2004%02d.3x5400x2700.jpg", COLORS_SERVER, MONTHS[month], month + 1), path) {
			if file, err := os.read_entire_file(path, context.temp_allocator); err == nil {
				image, image_err := jpeg.load_from_bytes(file)
				if image_err == nil && image.width == COLORS_WIDTH && image.height == COLORS_HEIGHT && image.channels == 3 {
					job.months[month] = image
					return
				}
			}
			fmt.eprintfln("cannot read %s. If you delete it, it will be downloaded again.", path)
		}
		sync.atomic_store(&job.failed, true)
	})
	defer { for month in job.months { if month != nil { jpeg.destroy(month) } } }
	if job.failed { return }

	parallel(COLORS_HEIGHT, os.get_processor_core_count(), &job, proc(job: ^Job, row: int) {
		for column in 0..<COLORS_WIDTH {
			i := row * COLORS_WIDTH + column
			color := snowless_color(&job.months, i)

			// The map of what is land is 4 times as detailed.
			STEP :: WORLD_WIDTH / COLORS_WIDTH
			count := 0
			for y in 0..<STEP {
				for x in 0..<STEP {
					if job.land[(row * STEP + y) * WORLD_WIDTH + column * STEP + x] { count += 1 }
				}
			}
			job.share[i]  = f32(count) / f32(STEP * STEP)
			job.colors[i] = color
		}
	})
	remove_sea(job.colors, job.share)

	blocks := make([dynamic]u8, 0, terrain.world_colors_bytes())
	defer delete(blocks)
	level  := make([][3]f32, len(job.colors))
	copy(level, job.colors)
	defer delete(level)
	size := terrain.WORLD_COLORS_SIZE
	for mip in 0..<terrain.WORLD_COLORS_MIPS {
		if mip > 0 { size = halve(level, size) }
		append_bc1(&blocks, level, size)
	}
	compressed, err := terrain.world_colors_compress(blocks[:])
	defer delete(compressed)
	if err != nil { return }
	if write_err := os.write_entire_file(COLORS_FILE, compressed); write_err != nil {
		fmt.eprintfln("cannot write %s: %v", COLORS_FILE, write_err)
		return
	}
	fmt.printfln("%s: %.1f MB, in %.0f s", COLORS_FILE, f64(len(compressed)) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}

// Images are not linear: they have more steps for dark colors, as our eyes do.
to_linear :: proc(value: f32) -> f32 {
	return value / 12.92 if value <= 0.04045 else math.pow((value + 0.055) / 1.055, 2.4)
}

from_linear :: proc(value: f32) -> f32 {
	return value * 12.92 if value <= 0.0031308 else 1.055 * math.pow(value, 1.0 / 2.4) - 0.055
}

// The average of all months without snow. Snow is much brighter than what it falls on, so months that are a lot
// brighter than the darkest ones don't count. Then only ice that never melts stays white.
snowless_color :: proc(months: ^[12]^jpeg.Image, pixel: int) -> [3]f32 {
	colors:     [12][3]f32
	brightness: [12]f32
	for image, month in months {
		for &channel, c in colors[month] { channel = to_linear(f32(image.pixels[pixel * 3 + c]) / 255) }
		brightness[month] = linalg.dot(colors[month], [3]f32{0.2, 0.7, 0.1})
	}
	// Not the very darkest month, which may be a shadow or a mistake.
	sorted := brightness
	slice.sort(sorted[:])
	limit := sorted[2] * 1.5 + 0.01

	sum:   [3]f32
	count: f32
	for color, month in colors {
		if brightness[month] <= limit { sum += color; count += 1 }
	}
	return sum / count
}

/*
The game mixes neighboring pixels, so along the coast the dark sea would leak into the land. This replaces the
sea, and pixels with some sea in them, by the color of the nearest land.
*/
remove_sea :: proc(colors: [][3]f32, share: []f32) {
	known := make([]bool, len(colors))
	next  := make([]bool, len(colors))
	defer { delete(known); delete(next) }
	for s, i in share { known[i] = s == 1 }

	// Each round reaches one pixel further. Small islands have no pixel that is only land: after a few rounds,
	// when no larger land turned out to be near, they get their own color.
	ISLANDS :: 3
	ROUNDS  :: 40
	for round in 0..<ROUNDS {
		copy(next, known)
		for y in 0..<COLORS_HEIGHT {
			for x in 0..<COLORS_WIDTH {
				i := y * COLORS_WIDTH + x
				if known[i] { continue }
				if round == ISLANDS && share[i] >= 0.4 {
					next[i] = true
					continue
				}
				sum:   [3]f32
				count: f32
				for dy in -1..=1 {
					for dx in -1..=1 {
						j := clamp(y + dy, 0, COLORS_HEIGHT - 1) * COLORS_WIDTH + (x + dx) %% COLORS_WIDTH
						if known[j] { sum += colors[j]; count += 1 }
					}
				}
				if count > 0 {
					colors[i] = sum / count
					next[i]   = true
				}
			}
		}
		copy(known, next)
	}

	// Far from any land it doesn't matter, but the smallest mipmaps mix in everything, so use an average.
	sum:   [3]f64
	count: f64
	for color, i in colors {
		if share[i] == 1 { sum += {f64(color.r), f64(color.g), f64(color.b)}; count += 1 }
	}
	for &color, i in colors {
		if !known[i] { color = {f32(sum.r / count), f32(sum.g / count), f32(sum.b / count)} }
	}
}

// Makes the next mipmap in place, and returns its size.
halve :: proc(level: [][3]f32, size: [2]int) -> [2]int {
	half := [2]int{max(size.x / 2, 1), max(size.y / 2, 1)}
	for y in 0..<half.y {
		for x in 0..<half.x {
			x1, y1 := min(x * 2 + 1, size.x - 1), min(y * 2 + 1, size.y - 1)
			level[y * half.x + x] = (level[y * 2 * size.x + x * 2] + level[y * 2 * size.x + x1] +
			                         level[y1 * size.x + x * 2]    + level[y1 * size.x + x1]) / 4
		}
	}
	return half
}

/*
BC1: each block of 4 x 4 pixels has two colors of 16 bits, and for each pixel 2 bits that choose one of those, or
one of two mixes of them. So we look for the line through the colors of a block that fits them best.
*/
append_bc1 :: proc(output: ^[dynamic]u8, colors: [][3]f32, size: [2]int) {
	for top := 0; top < size.y; top += 4 {
		for left := 0; left < size.x; left += 4 {
			block: [16][3]f32
			middle: [3]f32
			for &color, i in block {
				x, y := min(left + i % 4, size.x - 1), min(top + i / 4, size.y - 1)
				for channel, c in colors[y * size.x + x] { color[c] = from_linear(channel) }
				middle += color / 16
			}

			// Which way do the colors differ most? Multiplying a direction by this matrix a few times finds it.
			spread: matrix[3, 3]f32
			for color in block { spread += linalg.outer_product(color - middle, color - middle) }
			direction := [3]f32{0.3, 0.6, 0.1}
			for _ in 0..<8 {
				direction = spread * direction
				length   := linalg.length(direction)
				if length < 1e-12 { break }
				direction /= length
			}
			low, high: f32
			for color in block {
				t := linalg.dot(color - middle, direction)
				low, high = min(low, t), max(high, t)
			}

			a, b := to_565(middle + direction * high), to_565(middle + direction * low)
			if a < b { a, b = b, a } // this order means "two mixes", the other "one mix, and black"
			palette := [4][3]f32{0 = from_565(a), 1 = from_565(b)}
			palette[2] = (palette[0] * 2 + palette[1]) / 3
			palette[3] = (palette[0] + palette[1] * 2) / 3
			choices: u32
			if a != b {
				for color, i in block {
					best, best_distance := 0, math.INF_F32
					for option, o in palette {
						if d := linalg.length2(option - color); d < best_distance { best, best_distance = o, d }
					}
					choices |= u32(best) << uint(i * 2)
				}
			}
			append(output, u8(a), u8(a >> 8), u8(b), u8(b >> 8))
			append(output, u8(choices), u8(choices >> 8), u8(choices >> 16), u8(choices >> 24))
		}
	}
}

// 5 bits of red, 6 of green, 5 of blue.
to_565 :: proc(color: [3]f32) -> u16 {
	c := linalg.clamp(color, 0, 1)
	return u16(c.r * 31 + 0.5) << 11 | u16(c.g * 63 + 0.5) << 5 | u16(c.b * 31 + 0.5)
}

from_565 :: proc(color: u16) -> [3]f32 {
	return {f32(color >> 11) / 31, f32(color >> 5 & 63) / 63, f32(color & 31) / 31}
}
