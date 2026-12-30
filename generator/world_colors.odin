package generator

import "../pack"
import "../terrain"
import "core:fmt"
import "core:image/jpeg"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"

/*
Global land albedo from NASA's Blue Marble: cloud-free composites from the Terra satellite, one per month of 2004. Snow and sea are removed, as they are
rendered at runtime.
*/
COLORS_FILE   :: "earth/world_colors.bin"
COLORS_CACHE  :: "blue-marble"
COLORS_SERVER :: "https://assets.science.nasa.gov/content/dam/science/esd/eo/images/bmng/bmng-base"
MONTHS        := [12]string{
	"january", "february", "march", "april", "may", "june",
	"july", "august", "september", "october", "november", "december",
}

COLORS_WIDTH  :: terrain.WORLD_COLORS_SIZE.x
COLORS_HEIGHT :: terrain.WORLD_COLORS_SIZE.y

generate_world_colors :: proc(land: []bool) -> (ok: bool) {
	start := time.tick_now()

	Job :: struct {
		months: [12]^jpeg.Image,
		land:   []bool,
		share:  []f32,    // land fraction per pixel
		colors: [][3]f32, // linear, and black where unknown
		failed: bool,
	}
	job := Job{land = land}
	job.share  = make([]f32,    COLORS_WIDTH * COLORS_HEIGHT)
	job.colors = make([][3]f32, COLORS_WIDTH * COLORS_HEIGHT)
	defer { delete(job.share); delete(job.colors) }

	fmt.println("Fetching satellite images, 21 MB...")
	parallel(12, 4, &job, proc(job: ^Job, month: int) {
		path := cached(fmt.tprintf(COLORS_CACHE + "/2004%02d.jpg", month + 1))
		if download(fmt.tprintf("%s/%s/world.2004%02d.3x5400x2700.jpg", COLORS_SERVER, MONTHS[month], month + 1), path) {
			if file, err := os.read_entire_file(path, context.temp_allocator); err == nil {
				image, image_err := jpeg.load_from_bytes(file)
				if image_err == nil && image.width == COLORS_WIDTH && image.height == COLORS_HEIGHT && image.channels == 3 {
					job.months[month] = image
					return
				}
			}
			print_broken(path)
		}
		sync.atomic_store(&job.failed, true)
	})
	defer { for month in job.months { if month != nil { jpeg.destroy(month) } } }
	if job.failed { return }

	parallel(COLORS_HEIGHT, os.get_processor_core_count(), &job, proc(job: ^Job, row: int) {
		for column in 0..<COLORS_WIDTH {
			i := row * COLORS_WIDTH + column
			color := snowless_color(&job.months, i)

			// The land mask has 4 times the resolution.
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
	for mip in 0..<terrain.WORLD_COLORS_MIPS {
		size := terrain.world_colors_size(mip)
		if mip > 0 { pack.halve(level, terrain.world_colors_size(mip - 1), size) }
		append_bc1(&blocks, level, size)
	}
	compressed, err := terrain.world_colors_compress(blocks[:])
	defer delete(compressed)
	if err != nil { return }
	if write_err := os.write_entire_file(essential(COLORS_FILE), compressed); write_err != nil {
		fmt.eprintfln("cannot write %s: %v", essential(COLORS_FILE), write_err)
		return
	}
	fmt.printfln("%s: %.1f MB, in %.0f s", essential(COLORS_FILE), f64(len(compressed)) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}

// Mean of all months without snow. Months much brighter than the darkest ones are treated as snow-covered and excluded, so only permanent ice
// remains white.
snowless_color :: proc(months: ^[12]^jpeg.Image, pixel: int) -> [3]f32 {
	colors:     [12][3]f32
	brightness: [12]f32
	for image, month in months {
		for &channel, c in colors[month] { channel = pack.to_linear(f32(image.pixels[pixel * 3 + c]) / 255) }
		brightness[month] = linalg.dot(colors[month], [3]f32{0.2, 0.7, 0.1})
	}
	// The minimum itself is excluded, as it can be a shadow or an artifact.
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
Inpaints sea and mixed coastal pixels with the color of the nearest land, to prevent bleeding through texture filtering.
*/
remove_sea :: proc(colors: [][3]f32, share: []f32) {
	known := make([]bool, len(colors))
	next  := make([]bool, len(colors))
	defer { delete(known); delete(next) }
	for s, i in share { known[i] = s == 1 }

	// Each iteration extends the fill by one pixel. Islands without pure land pixels keep their own color, unless larger land is found within a few
	// iterations.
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

	// The remaining sea is set to the mean, as it contributes to the coarsest mip levels.
	sum:   [3]f64
	count: f64
	for color, i in colors {
		if share[i] == 1 { sum += {f64(color.r), f64(color.g), f64(color.b)}; count += 1 }
	}
	for &color, i in colors {
		if !known[i] { color = {f32(sum.r / count), f32(sum.g / count), f32(sum.b / count)} }
	}
}

append_bc1 :: proc(output: ^[dynamic]u8, colors: [][3]f32, size: [2]int) {
	for top := 0; top < size.y; top += 4 {
		for left := 0; left < size.x; left += 4 {
			pack.append_bc1_block(output, colors, size, {left, top})
		}
	}
}
