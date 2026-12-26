package terrain_tool

import "../../earth"
import "../../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:sync"

/*
The real colors of the land, from the Sentinel-2 satellites. The makers of WorldCover took all photos of 2021, and kept the middle value of
each pixel, which leaves out clouds and most snow. These are not pictures but measurements: how much of the light that falls on the
ground it reflects, which is exactly what the game needs.

There is a file for every square of 1 by 1 degree with land in it, with a pixel every 10 m. It also has smaller versions of the same image,
which come first. So we only download the start of the file, up to the one with a pixel every 20 m.
*/
SATELLITE_SERVER :: "https://esa-worldcover-s2.s3.eu-central-1.amazonaws.com"
SATELLITE_CACHE  :: "sentinel-2"
SATELLITE_NOTICE :: `Colors: © ESA WorldCover project 2021 / Contains modified Copernicus Sentinel data (2021) processed by ESA WorldCover consortium.`

SATELLITE_PIXELS :: 6000 // per degree, in the largest version that we use
SATELLITE_BLOCK  :: 1024
SATELLITE_MIPS   :: 4    // each half as large as the one before

// Red, green and blue, from 0 to 10000. All 0 where there is no data.
Satellite_Square :: struct {
	mips: [SATELLITE_MIPS][][3]u16, // row by row, or nil if there is only sea
}

// By degrees from the north pole and from longitude -180, as in `Source`.
Satellite_Source :: struct {
	squares: ^[180][360]Satellite_Square,
}

@(private="file")
satellite_name :: proc(row, column: int) -> string {
	south, west := 89 - row, column - 180
	return fmt.tprintf("%s%02d%s%03d", "N" if south >= 0 else "S", abs(south), "E" if west >= 0 else "W", abs(west))
}

satellite_load :: proc(source: Satellite_Source, area: terrain.Area, level: u8) -> (ok: bool) {
	Wanted :: struct {
		square: ^Satellite_Square,
		name:   string,
	}
	Job :: struct {
		wanted: [dynamic]Wanted,
		failed: bool,
	}
	job: Job
	defer {
		for w in job.wanted { delete(w.name) }
		delete(job.wanted)
	}

	margin := margin_around(area, level)
	for row in clamp(int(90 - area.north - margin.y), 0, 179)..=clamp(int(90 - area.south + margin.y), 0, 179) {
		// Which files there are in this row.
		row_name  := satellite_name(row, 0)[:3]
		list_path := cached(fmt.tprintf(SATELLITE_CACHE + "/list-%s.xml", row_name))
		download(fmt.tprintf(SATELLITE_SERVER + "/?list-type=2&prefix=rgbnir/2021/%s/", row_name), list_path) or_return
		list, list_err := os.read_entire_file(list_path, context.temp_allocator)
		if list_err != nil { return }

		for c in int(math.floor(area.west + 180 - margin.x))..=int(math.floor(area.east + 180 + margin.x)) {
			column := c %% 360
			name   := satellite_name(row, column)
			square := &source.squares[row][column]
			if !strings.contains(string(list), fmt.tprintf("_%s_", name)) { continue } // only sea
			twice := false // when going around the whole Earth
			for w in job.wanted { twice ||= w.square == square }
			if !twice { append(&job.wanted, Wanted{square, strings.clone(name)}) }
		}
	}

	fmt.printfln("Getting %d squares of colors, up to 180 MB each and 290 MB in memory...", len(job.wanted))
	parallel(len(job.wanted), 4, &job, proc(job: ^Job, index: int) {
		w := job.wanted[index]
		if satellite_download(w.name) {
			if satellite_read(w.square, satellite_path(w.name)) { return }
			print_broken(satellite_path(w.name))
		}
		sync.atomic_store(&job.failed, true)
	})
	return !job.failed
}

@(private="file")
satellite_path :: proc(name: string) -> string {
	return cached(fmt.tprintf(SATELLITE_CACHE + "/%s.tif", name))
}

@(private="file")
satellite_download :: proc(name: string) -> (ok: bool) {
	path := satellite_path(name)
	if os.exists(path) { return true }
	url := fmt.tprintf(SATELLITE_SERVER + "/rgbnir/2021/%s/ESA_WorldCover_10m_2021_v200_%s_S2RGBNIR.tif", name[:3], name)

	// The file starts with a list of where everything is. The largest image comes last, and that is the one we don't need.
	START :: 65536
	start_path := fmt.tprintf("%s.start", path)
	download(url, start_path, START) or_return
	defer os.remove(start_path)
	start, err := os.read_entire_file(start_path, context.temp_allocator)
	if err != nil { return }
	full   := tiff_open(start, SATELLITE_PIXELS * 2, SATELLITE_PIXELS * 2, SATELLITE_BLOCK, .Colors) or_return
	needed := tiff_number(start, full.offsets.value, 4) or_return
	return download(url, path, needed)
}

@(private="file")
satellite_read :: proc(square: ^Satellite_Square, path: string) -> (ok: bool) {
	file, err := os.read_entire_file(path, context.allocator)
	if err != nil { return }
	defer delete(file)
	bytes: [dynamic]u8
	defer delete(bytes)

	CHANNELS :: 4 // red, green, blue and infrared
	for &mip, m in square.mips {
		size := SATELLITE_PIXELS >> uint(m)
		tiff := tiff_open(file, size, size, SATELLITE_BLOCK, .Colors, m + 1) or_return
		mip   = make([][3]u16, size * size)
		for block in 0..<tiff.offsets.count {
			tiff_block(tiff, block, &bytes) or_return
			left, top := block % tiff.across.x * SATELLITE_BLOCK, block / tiff.across.x * SATELLITE_BLOCK
			for y in 0..<min(SATELLITE_BLOCK, size - top) {
				// Each number is the difference with the pixel on its left.
				pixel: [CHANNELS]u16
				for x in 0..<min(SATELLITE_BLOCK, size - left) {
					for &channel, c in pixel {
						i := ((y * SATELLITE_BLOCK + x) * CHANNELS + c) * 2
						channel += u16(bytes[i]) | u16(bytes[i + 1]) << 8
					}
					mip[(top + y) * size + left + x] = pixel.rgb
				}
			}
		}
	}
	return true
}

// Mixes the 4 pixels around a place. Black if none of them has data.
satellite_sample :: proc(source: Satellite_Source, mip: int, latitude, longitude: f64) -> [3]f32 {
	size := SATELLITE_PIXELS >> uint(mip)
	x, y := (longitude + 180) * f64(size) - 0.5, (90 - latitude) * f64(size) - 0.5
	column, row := int(math.floor(x)), int(math.floor(y))
	t    := [2]f32{f32(x - math.floor(x)), f32(y - math.floor(y))}
	sum:   [3]f32
	count: f32
	for i in 0..<4 {
		r      := clamp(row + i / 2, 0, 180 * size - 1)
		c      := (column + i % 2) %% (360 * size)
		pixels := source.squares[r / size][c / size].mips[mip]
		if pixels == nil { continue }
		pixel  := pixels[r % size * size + c % size]
		if pixel == {} { continue }
		weight := (t.x if i % 2 == 1 else 1 - t.x) * (t.y if i / 2 == 1 else 1 - t.y)
		sum    += {f32(pixel.r), f32(pixel.g), f32(pixel.b)} * weight
		count  += weight
	}
	return sum / count / 10_000 if count > 0.01 else {}
}

// The game draws its own water, so this only wants to know the color of land.
@(private="file")
is_water :: proc(type: terrain.Cover) -> bool {
	return type == .Water || type == .Unknown
}

/*
The game also has its own light and snow, but photos have some of those in them:

- In the shade of a mountain, the only light is that of the blue sky. So the ground there looks darker and bluer than it is.
- Where snow stays for more than half of the year, the middle value has some of it. Snow reflects more blue than green, and nearly
  nothing else does. So that tells how much snow there is in a pixel, and what is left without it. Black if that is nearly nothing.
*/
clean_color :: proc(color: [3]f32, type: terrain.Cover) -> [3]f32 {
	BLUEST :: 0.92 // most blue that ground has, compared to its green
	SNOW   :: [3]f32{0.8, 0.83, 0.88}
	color  := color
	if color == {} { return {} }
	if type == .Snow { return SNOW } // all year

	if type != .Town {
		snow := max(color.b - BLUEST * color.g, 0) / (SNOW.b - BLUEST * SNOW.g)
		if snow > 0.75 { return {} }
		color = linalg.max((color - SNOW * snow) / (1 - snow), 0)
	}
	// Trees are green, and other ground always has less blue than red.
	color.b = min(color.b, color.g * (0.65 if type == .Trees else BLUEST))
	color.r = max(color.r, color.g * 0.6, color.b / 0.88)

	DARKEST :: 0.03 // about that of a dense forest
	brightness := linalg.dot(color, [3]f32{0.25, 0.65, 0.1})
	if brightness < DARKEST { color = linalg.lerp([3]f32{0.6, 1, 0.55} * 0.034, color, brightness / DARKEST) }
	return color
}

/*
The colors of a tile, with a pixel for every height. More detailed tiles only have them if at least 2% is town, see terrain/colors.odin.

The game mixes neighboring pixels, so along the water its dark color would leak into the land. There, pixels get the color of the land
next to them.
*/
tile_colors :: proc(source: Satellite_Source, cover: Cover_Source, all_areas: []Airport_Area, tile: terrain.Tile, colors: ^terrain.Tile_Colors) -> (has_data: bool) {
	airport_areas := airport_areas_near(all_areas, tile)
	if tile.level > terrain.SOFT_COLORS_LEVEL {
		// Only for towns.
		POINTS :: 128
		towns  := 0
		for i in 0..<POINTS * POINTS {
			place := terrain.tile_location(tile, ([2]f64{f64(i % POINTS), f64(i / POINTS)} + 0.5) * terrain.QUADS / POINTS)
			if source_cover(cover, math.to_degrees(place.latitude), math.to_degrees(place.longitude)) == .Town { towns += 1 }
		}
		if towns < POINTS * POINTS / 50 { return }
	}

	SOURCE_SPACING :: f64(earth.METERS_PER_DEGREE) / SATELLITE_PIXELS
	spacing := terrain.level_spacing(tile.level)
	mip     := clamp(int(math.floor(math.log2(spacing / SOURCE_SPACING) + 0.1)), 0, SATELLITE_MIPS - 1)
	count   := clamp(int(math.round(spacing / SOURCE_SPACING / f64(int(1) << uint(mip)))), 1, 8)

	SPREAD :: 4 // pixels. We calculate that many more around the tile, so that it ends up the same as its neighbors.
	SIZE   :: terrain.TILE_COLORS_SIZE + 2 * SPREAD
	pixels := make([][3]f32, SIZE * SIZE, context.temp_allocator)
	next   := make([][3]f32, SIZE * SIZE, context.temp_allocator)
	for &pixel, i in pixels {
		place     := terrain.tile_location(tile, {f64(i % SIZE), f64(i / SIZE)} - SPREAD - terrain.BORDER)
		latitude  := math.to_degrees(place.latitude)
		longitude := math.to_degrees(place.longitude)
		size      := to_degrees(place, spacing)
		if count == 1 && mip == 0 {
			// Also not when there is water in a part of it.
			wet := false
			for offset in ([5][2]f64{{0, 0}, {-0.7, 0}, {0.7, 0}, {0, -0.7}, {0, 0.7}}) {
				wet ||= is_water(source_cover(cover, latitude + offset.y * size.y, longitude + offset.x * size.x))
			}
			if !wet { pixel = clean_color(satellite_sample(source, 0, latitude, longitude), source_cover(cover, latitude, longitude)) }
			if a := airport_area_at(airport_areas, to_map({longitude, latitude})); !wet && a >= 0 { pixel = airport_areas[a].grass }
			continue
		}
		sum:   [3]f32
		found: f32
		for j in 0..<count * count {
			offset := (([2]f64{f64(j % count), f64(j / count)} + 0.5) / f64(count) - 0.5) * size
			type   := source_cover(cover, latitude + offset.y, longitude + offset.x)
			if is_water(type) { continue }
			color := clean_color(satellite_sample(source, mip, latitude + offset.y, longitude + offset.x), type)
			if a := airport_area_at(airport_areas, to_map({longitude + offset.x, latitude + offset.y})); a >= 0 { color = airport_areas[a].grass }
			if color != {} { sum += color; found += 1 }
		}
		if found > 0 { pixel = sum / found }
	}

	for _ in 0..<SPREAD {
		copy(next, pixels)
		for &pixel, i in next {
			if pixel != {} { continue }
			sum:   [3]f32
			found: f32
			for dy in max(i / SIZE - 1, 0)..=min(i / SIZE + 1, SIZE - 1) {
				for dx in max(i % SIZE - 1, 0)..=min(i % SIZE + 1, SIZE - 1) {
					if color := pixels[dy * SIZE + dx]; color != {} { sum += color; found += 1 }
				}
			}
			if found > 0 { pixel = sum / found }
		}
		pixels, next = next, pixels
	}

	inside := make([][3]f32, terrain.TILE_COLORS_SIZE * terrain.TILE_COLORS_SIZE, context.temp_allocator)
	for &pixel, i in inside {
		color := pixels[(i / terrain.TILE_COLORS_SIZE + SPREAD) * SIZE + i % terrain.TILE_COLORS_SIZE + SPREAD]
		pixel  = linalg.clamp(color * terrain.TILE_COLORS_SCALE, 0, 1)
		if color != {} { has_data = true }
	}
	if !has_data { return }
	blocks := make([dynamic]u8, 0, len(terrain.Tile_Colors), context.temp_allocator)
	append_bc1(&blocks, inside, terrain.TILE_COLORS_SIZE)
	copy(colors[:], blocks[:])
	return
}
