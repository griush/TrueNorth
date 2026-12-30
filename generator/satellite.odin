package generator

import "../earth"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:sync"

/*
Surface albedo from Sentinel-2 imagery: the annual median composite for 2021 from the WorldCover project, which excludes clouds and most snow. Values
are calibrated surface reflectance rather than display colors.

One GeoTIFF per 1 x 1 degree cell with land, at a resolution of 10 m, with overviews stored first. Only the start of the file is downloaded, up to the
20 m overview.
*/
SATELLITE_SERVER :: "https://esa-worldcover-s2.s3.eu-central-1.amazonaws.com"
SATELLITE_CACHE  :: "sentinel-2"
SATELLITE_NOTICE :: `Surface albedo: © ESA WorldCover project 2021 / Contains modified Copernicus Sentinel data (2021) processed by ESA WorldCover consortium.`

SATELLITE_PIXELS :: 6000 // per degree, in the overview with the highest resolution used
SATELLITE_BLOCK  :: 1024
SATELLITE_MIPS   :: 4    // including the first level

// RGB reflectance, 0 to 10000. All 0 if there is no data.
Satellite_Square :: struct {
	mips: [SATELLITE_MIPS][][3]u16, // row-major, or nil for sea
}

// Indexed by degrees from the north pole and from longitude -180, as in `Source`.
Satellite_Source :: struct {
	squares: ^[180][360]Satellite_Square,
}

@(private="file")
satellite_name :: proc(row, column: int) -> string {
	south, west := 89 - row, column - 180
	return fmt.tprintf("%s%02d%s%03d", "N" if south >= 0 else "S", abs(south), "E" if west >= 0 else "W", abs(west))
}

@(private="file")
Satellite_Wanted :: struct {
	square: ^Satellite_Square,
	name:   string,
	corner: [2]f64, // degrees from longitude -180 and from the north pole
	file:   []u8,
	tiffs:  [SATELLITE_MIPS]Tiff,
}

satellite_load :: proc(source: Satellite_Source, area: terrain.Area, level: u8) -> (ok: bool) {
	Block :: struct { wanted, mip, index: int }
	Job :: struct {
		wanted: [dynamic]Satellite_Wanted,
		blocks: [dynamic]Block,
		failed: bool,
	}
	job: Job
	defer {
		for w in job.wanted { delete(w.name); delete(w.file) }
		delete(job.wanted)
		delete(job.blocks)
	}

	margin := margin_around(area, level)
	for row in clamp(int(90 - area.north - margin.y), 0, 179)..=clamp(int(90 - area.south + margin.y), 0, 179) {
		// Listing of the files in this row.
		row_name  := satellite_name(row, 0)[:3]
		list_path := cached(fmt.tprintf(SATELLITE_CACHE + "/list-%s.xml", row_name))
		download(fmt.tprintf(SATELLITE_SERVER + "/?list-type=2&prefix=rgbnir/2021/%s/", row_name), list_path) or_return
		list, list_err := os.read_entire_file(list_path, context.temp_allocator)
		if list_err != nil { return }

		for c in int(math.floor(area.west + 180 - margin.x))..=int(math.floor(area.east + 180 + margin.x)) {
			column := c %% 360
			name   := satellite_name(row, column)
			square := &source.squares[row][column]
			if !strings.contains(string(list), fmt.tprintf("_%s_", name)) { continue } // sea
			twice := false // duplicate, for areas that span all longitudes
			for w in job.wanted { twice ||= w.square == square }
			if !twice { append(&job.wanted, Satellite_Wanted{square = square, name = strings.clone(name), corner = {f64(c), f64(row)}}) }
		}
	}

	fmt.printfln("Fetching %d satellite image cells, up to 180 MB each and 290 MB in memory...", len(job.wanted))
	parallel(len(job.wanted), 4, &job, proc(job: ^Job, index: int) {
		w := &job.wanted[index]
		if satellite_download(w.name) {
			if satellite_open(w) { return }
			print_broken(satellite_path(w.name))
		}
		sync.atomic_store(&job.failed, true)
	})
	if job.failed { return }

	// Only the blocks in the area are decompressed. The others remain without data.
	low  := [2]f64{area.west + 180, 90 - area.north} - margin
	high := [2]f64{area.east + 180, 90 - area.south} + margin
	for w, index in job.wanted {
		for tiff, mip in w.tiffs {
			size := f64(SATELLITE_BLOCK) / f64(tiff.size.x) // degrees
			for block in 0..<tiff.offsets.count {
				corner := w.corner + size * [2]f64{f64(block % tiff.across.x), f64(block / tiff.across.x)}
				if corner.x <= high.x && corner.y <= high.y && corner.x + size >= low.x && corner.y + size >= low.y { append(&job.blocks, Block{index, mip, block}) }
			}
		}
	}
	parallel(len(job.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := job.blocks[index]
		w     := &job.wanted[block.wanted]
		if satellite_read_block(w.square, w.tiffs[block.mip], block.mip, block.index) { return }
		print_broken(satellite_path(w.name))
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

	// The header with all offsets comes first. The full-resolution image is last, and not needed.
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
satellite_open :: proc(w: ^Satellite_Wanted) -> (ok: bool) {
	err: os.Error
	w.file, err = os.read_entire_file(satellite_path(w.name), context.allocator)
	if err != nil { return }
	for &tiff, mip in w.tiffs {
		size := SATELLITE_PIXELS >> uint(mip)
		tiff  = tiff_open(w.file, size, size, SATELLITE_BLOCK, .Colors, mip + 1) or_return
		w.square.mips[mip] = make([][3]u16, size * size)
	}
	return true
}

@(private="file")
satellite_read_block :: proc(square: ^Satellite_Square, tiff: Tiff, mip, block: int) -> (ok: bool) {
	CHANNELS :: 4 // red, green, blue and near infrared
	bytes := make([dynamic]u8, context.temp_allocator)
	tiff_block(tiff, block, &bytes) or_return
	left, top := block % tiff.across.x * SATELLITE_BLOCK, block / tiff.across.x * SATELLITE_BLOCK
	for y in 0..<min(SATELLITE_BLOCK, tiff.size.y - top) {
		// Horizontal differencing.
		pixel: [CHANNELS]u16
		for x in 0..<min(SATELLITE_BLOCK, tiff.size.x - left) {
			for &channel, c in pixel {
				i := ((y * SATELLITE_BLOCK + x) * CHANNELS + c) * 2
				channel += u16(bytes[i]) | u16(bytes[i + 1]) << 8
			}
			square.mips[mip][(top + y) * tiff.size.x + left + x] = pixel.rgb
		}
	}
	return true
}

// Bilinear interpolation. Black if none of the 4 pixels has data.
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

// Water is rendered separately, so its pixels are excluded.
@(private="file")
is_water :: proc(type: terrain.Cover) -> bool {
	return type == .Water || type == .Unknown
}

/*
Removes illumination and snow from the imagery, as both are rendered at runtime:

- Shaded slopes only receive skylight, so they appear darker and bluer than their albedo.
- Where snow persists for more than half of the year, the median contains it. Snow is the only common surface with a higher reflectance in blue than in
  green, which allows estimating and removing its fraction. The result is black if almost no other signal remains.
*/
clean_color :: proc(color: [3]f32, type: terrain.Cover) -> [3]f32 {
	BLUEST :: 0.92 // maximum ratio of blue to green for snow-free ground
	SNOW   :: [3]f32{0.8, 0.83, 0.88}
	color  := color
	if color == {} { return {} }
	if type == .Snow { return SNOW } // permanent

	if type != .Town {
		snow := max(color.b - BLUEST * color.g, 0) / (SNOW.b - BLUEST * SNOW.g)
		if snow > 0.75 { return {} }
		color = linalg.max((color - SNOW * snow) / (1 - snow), 0)
	}
	// Vegetation is green, and bare ground has less blue than red.
	color.b = min(color.b, color.g * (0.65 if type == .Trees else BLUEST))
	color.r = max(color.r, color.g * 0.6, color.b / 0.88)

	DARKEST :: 0.03 // albedo of dense forest
	brightness := linalg.dot(color, [3]f32{0.25, 0.65, 0.1})
	if brightness < DARKEST { color = linalg.lerp([3]f32{0.6, 1, 0.55} * 0.034, color, brightness / DARKEST) }
	return color
}

/*
Satellite albedo of a tile, one texel per height sample. Fine levels are only generated if the urban fraction is at least 2%, see
terrain/colors.odin.

Dark water would bleed into the land through texture filtering, so water texels are filled with the color of adjacent land.
*/
tile_colors :: proc(source: Satellite_Source, cover: Cover_Source, all_areas: []Airport_Area, tile: terrain.Tile, colors: ^terrain.Tile_Colors) -> (has_data: bool) {
	airport_areas := airport_areas_near(all_areas, tile)
	if tile.level > terrain.SOFT_COLORS_LEVEL {
		// Urban areas only.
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

	SPREAD :: 4 // texels. The same margin is computed around the tile, for consistency with adjacent tiles.
	SIZE   :: terrain.TILE_COLORS_SIZE + 2 * SPREAD
	pixels := make([][3]f32, SIZE * SIZE, context.temp_allocator)
	next   := make([][3]f32, SIZE * SIZE, context.temp_allocator)
	for &pixel, i in pixels {
		place     := terrain.tile_location(tile, {f64(i % SIZE), f64(i / SIZE)} - SPREAD - terrain.BORDER)
		latitude  := math.to_degrees(place.latitude)
		longitude := math.to_degrees(place.longitude)
		size      := to_degrees(place, spacing)
		if count == 1 && mip == 0 {
			// Also excludes partial water coverage.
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
