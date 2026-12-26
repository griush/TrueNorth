package terrain_tool

import "../../earth"
import "../../terrain"
import "core:compress/deflate"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

/*
Heights from Copernicus GLO-30: a satellite measured the whole Earth with radar from 2011 to 2015, with a
height about every 30 m. It measures what it sees from above, so forests and buildings are part of the ground. For
buildings, see bare_ground.odin.

There is a file for every square of 1 by 1 degree with land in it. Rows go from north to south.
*/
SERVER   :: "https://copernicus-dem-30m.s3.amazonaws.com"
SERVER90 :: "https://copernicus-dem-90m.s3.amazonaws.com" // less detailed, but has all countries

// The licence requires both sentences with everything that is made from it.
NOTICE :: `Produced using Copernicus WorldDEM-30 © DLR e.V. 2010-2014 and © Airbus Defence and Space GmbH 2014-2018 provided under COPERNICUS by the European Union and ESA; all rights reserved.
The organisations in charge of the Copernicus programme by law or by delegation do not incur any liability for any use of the Copernicus WorldDEM-30.`

ROWS :: 3600 // in a square, so 1 arcsecond or 31 m apart

// Each half as detailed as the one before, by averaging. This is what images on the GPU call mipmaps: to draw
// something small, taking one of many samples gives noise, and averaging all of them each time is slow.
MIPS :: 4

Square :: struct {
	kind: enum {
		Not_Loaded,
		Sea,     // not in the list, as there is no land
		Missing, // has land, but is not public. This is the case for Armenia and Azerbaijan.
		Land,
	},
	mips: [MIPS][]f32, // row by row
}

// By degrees from the north pole and from longitude -180: [0][0] is the square with corner 90 N 180 W.
Source :: struct {
	squares: ^[180][360]Square,
}

// Degrees of longitude get narrower towards the poles, so there are fewer columns.
columns :: proc(row_of_squares: int) -> int {
	from_equator := 89 - row_of_squares if row_of_squares < 90 else row_of_squares - 90
	switch {
	case from_equator < 50: return 3600
	case from_equator < 60: return 2400
	case from_equator < 70: return 1800
	case from_equator < 80: return 1200
	case from_equator < 85: return 720
	}
	return 360
}

square_name :: proc(row, column: int, spacing: int) -> string {
	south, west := 89 - row, column - 180
	return fmt.tprintf("Copernicus_DSM_COG_%d_%s%02d_00_%s%03d_00_DEM", spacing,
		"N" if south >= 0 else "S", abs(south), "E" if west >= 0 else "W", abs(west))
}

// Downloads to a file, unless we already have it. With `bytes`, only the first part. Needs the program `curl`, for its encryption.
// The file gets the date that the server says it's from.
download :: proc(url, path: string, bytes := 0) -> (ok: bool) {
	if os.exists(path) { return true }
	make_folder_for(path) or_return
	unfinished := fmt.tprintf("%s.unfinished", path)
	state, _, message, err := os.process_exec(
		{command = {
			"curl", "--fail", "--silent", "--show-error", "--location", "--retry", "3", "--remote-time",
			"--range", fmt.tprintf("0-%d", bytes - 1) if bytes > 0 else "0-", "--output", unfinished, url,
		}},
		context.temp_allocator,
	)
	if err != nil || state.exit_code != 0 {
		fmt.eprintfln("cannot download %s: %s %v", url, strings.trim_space(string(message)), err)
		return false
	}
	return os.rename(unfinished, path) == nil
}

make_folder_for :: proc(path: string) -> (ok: bool) {
	end := strings.last_index_any(path, "/\\")
	if end < 0 { return true }
	folder := path[:end]
	if err := os.make_directory_all(folder); err != nil && err != .Exist {
		fmt.eprintfln("cannot make the folder %s: %v", folder, err)
		return false
	}
	return true
}

print_broken :: proc(path: string) {
	fmt.eprintfln("cannot read %s. If you delete it, it will be downloaded again.", path)
}

// How many degrees of longitude and latitude these meters are.
to_degrees :: proc(place: earth.Location, meters: f64) -> [2]f64 {
	return {meters / earth.METERS_PER_DEGREE / max(math.cos(place.latitude), 0.01), meters / earth.METERS_PER_DEGREE}
}

// Tiles stick out of the area, so data must go a bit further than its edge. In degrees, as above.
margin_around :: proc(area: terrain.Area, level: u8) -> [2]f64 {
	margin := terrain.level_spacing(level) * terrain.QUADS * 1.5 / earth.METERS_PER_DEGREE
	middle := max(abs(area.south), abs(area.north))
	return {margin / max(math.cos(math.to_radians(middle)), 0.05), margin}
}

// Fills in the mips of a square from its file.
square_load :: proc(square: ^Square, path: string, width: int) -> (ok: bool) {
	file, err := os.read_entire_file(path, context.allocator)
	if err != nil { return false }
	defer delete(file)

	square.mips[0] = make([]f32, width * ROWS)
	if !tiff_decode(file, width, ROWS, 1024, square.mips[0]) { return false }
	square_average(square, width)
	square.kind = .Land
	return true
}

// Makes the less detailed mips from the first one.
square_average :: proc(square: ^Square, width: int) {
	w, h := width, ROWS
	for level in 1..<MIPS {
		above := square.mips[level - 1]
		mip   := make([]f32, (w / 2) * (h / 2))
		for y in 0..<h / 2 {
			for x in 0..<w / 2 {
				i := y * 2 * w + x * 2
				mip[y * (w / 2) + x] = (above[i] + above[i + 1] + above[i + w] + above[i + w + 1]) / 4
			}
		}
		square.mips[level] = mip
		w, h = w / 2, h / 2
	}
}

/*
The largest image of a TIFF file. That format can contain nearly anything, but all our sources are alike: square
blocks of numbers, compressed with zlib.
*/
Tiff :: struct {
	file:           []u8,
	size, across:   [2]int, // in pixels, and in blocks
	block_size:     int,
	block_bytes:    int,
	offsets, sizes: Tiff_Tag, // of the blocks
}

Tiff_Tag :: struct { count, value: int }

Tiff_Kind :: enum {
	Floats, // f32, with "predictor 3": numbers split in their 4 bytes, and only differences between bytes
	Bytes,
	Colors, // 4 times u16 for each pixel, with "predictor 2": only differences between pixels
}

tiff_number :: proc(file: []u8, at, size: int) -> (value: int, ok: bool) {
	if at < 0 || at + size > len(file) { return }
	for i in 0..<size { value |= int(file[at + i]) << uint(8 * i) }
	return value, true
}

// Skips the first images, as a file can have smaller versions after the largest. Fails if the file is not as expected.
tiff_open :: proc(file: []u8, width, height, block_size: int, kind: Tiff_Kind, skip := 0) -> (tiff: Tiff, ok: bool) {
	if len(file) < 8 || string(file[:4]) != "II*\x00" { return }
	directory := tiff_number(file, 4, 4) or_return
	for _ in 0..<skip {
		count    := tiff_number(file, directory, 2) or_return
		directory = tiff_number(file, directory + 2 + count * 12, 4) or_return
		if directory == 0 { return }
	}
	tags: map[int]Tiff_Tag
	defer delete(tags)
	for i in 0..<(tiff_number(file, directory, 2) or_return) {
		at := directory + 2 + i * 12
		type := tiff_number(file, at + 2, 2) or_return
		tags[tiff_number(file, at, 2) or_return] = {
			count = tiff_number(file, at + 4, 4) or_return,
			value = tiff_number(file, at + 8, 2 if type == 3 else 4) or_return, // type 3 is u16
		}
	}

	// By number: size, compression, numbers per pixel, predictor and block size.
	predictor := [Tiff_Kind]int{.Floats = 3, .Bytes = 1, .Colors = 2}
	expected  := [?][2]int{
		{256, width}, {257, height}, {259, 8}, {277, 4 if kind == .Colors else 1}, {317, predictor[kind]}, {322, block_size}, {323, block_size},
	}
	for e in expected {
		if tags[e[0]].value != e[1] { return }
	}
	// Bits, and what kind of numbers. With several numbers per pixel, these are lists for which the tag only says where they are.
	switch kind {
	case .Floats: if tags[258].value != 32 || tags[339].value != 3 { return }
	case .Bytes:  if tags[258].value != 8  || tags[339].value != 1 { return }
	case .Colors: if (tiff_number(file, tags[258].value, 2) or_return) != 16 { return }
	}

	bytes := [Tiff_Kind]int{.Floats = 4, .Bytes = 1, .Colors = 8}
	tiff = {
		file        = file,
		size        = {width, height},
		across      = {(width + block_size - 1) / block_size, (height + block_size - 1) / block_size},
		block_size  = block_size,
		block_bytes = block_size * block_size * bytes[kind],
		offsets     = tags[324],
		sizes       = tags[325],
	}
	if tiff.offsets.count != tiff.across.x * tiff.across.y || tiff.sizes.count != tiff.offsets.count { return }
	return tiff, true
}

// Decompresses one block. Those at the right and bottom edge are as large as the others, and partly empty.
tiff_block :: proc(tiff: Tiff, block: int, bytes: ^[dynamic]u8) -> (ok: bool) {
	// A single number is in the tag itself, more are elsewhere.
	offset, size := tiff.offsets.value, tiff.sizes.value
	if tiff.offsets.count > 1 {
		offset = tiff_number(tiff.file, tiff.offsets.value + block * 4, 4) or_return
		size   = tiff_number(tiff.file, tiff.sizes.value   + block * 4, 4) or_return
	}
	if offset + size > len(tiff.file) { return }
	clear(bytes)
	if deflate.decompress_zlib(bytes, tiff.file[offset:][:size], tiff.block_bytes) != nil { return }
	return len(bytes) == tiff.block_bytes
}

// Reads the whole image.
tiff_decode :: proc(file: []u8, width, height, block_size: int, output: []f32) -> (ok: bool) {
	tiff := tiff_open(file, width, height, block_size, .Floats) or_return
	bytes := make([dynamic]u8)
	defer delete(bytes)
	for block in 0..<tiff.offsets.count {
		tiff_block(tiff, block, &bytes) or_return
		left, top := block % tiff.across.x * block_size, block / tiff.across.x * block_size
		for y in 0..<min(block_size, height - top) {
			row := bytes[y * block_size * 4:][:block_size * 4]
			for i in 1..<len(row) { row[i] += row[i - 1] }
			for x in 0..<min(block_size, width - left) {
				bits := u32(row[x]) << 24 | u32(row[x + block_size]) << 16 | u32(row[x + block_size * 2]) << 8 | u32(row[x + block_size * 3])
				output[(top + y) * width + left + x] = transmute(f32)bits
			}
		}
	}
	return true
}

// NaN where we have no data.
@(private="file")
get :: proc(source: Source, mip, row, column, width: int) -> f64 {
	rows := ROWS >> uint(mip)
	r := clamp(row, 0, 180 * rows - 1)
	c := column %% (360 * width)
	square := &source.squares[r / rows][c / width]
	switch square.kind {
	case .Sea:                  return 0
	case .Not_Loaded, .Missing: return math.nan_f64()
	case .Land:
	}
	return f64(square.mips[mip][r % rows * width + c % width])
}

// Catmull-Rom: a smooth curve through b and c, using their neighbors for its slope. Straight lines between
// samples would show as facets, as our tiles have more samples than the source.
@(private="file")
curve :: proc(a, b, c, d, t: f64) -> f64 {
	return b + t / 2 * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)))
}

@(private="file")
smooth_height :: proc(source: Source, mip: int, latitude, longitude: f64) -> f64 {
	// Averaging moved the first sample of each mip: it's now in the middle of those it came from.
	scale := f64(int(1) << uint(mip))
	shift := (scale - 1) / 2

	y      := ((90 - latitude) * ROWS - shift) / scale
	row    := math.floor(y)
	rows   : [4]f64
	lowest := math.inf_f64(1) // of the 4 closest samples
	for &value, i in rows {
		r := int(row) + i - 1
		width  := columns(clamp(r / (ROWS >> uint(mip)), 0, 179)) // differs per row, at some latitudes
		x      := ((longitude + 180) * f64(width) - shift) / scale
		column := math.floor(x)
		s: [4]f64
		for &sample, j in s {
			sample = get(source, mip, r, int(column) + j - 1, width >> uint(mip))
		}
		value = curve(s[0], s[1], s[2], s[3], x - column)
		if i == 1 || i == 2 { lowest = min(lowest, s[1], s[2]) }
	}
	height := curve(rows[0], rows[1], rows[2], rows[3], y - row)

	// The curve goes a bit too low where a slope ends. Next to the sea that would put the beach under water.
	return 0 if lowest == 0 && height < 0 else height
}

// The average height of an area of `spacing` meters around a place.
source_height :: proc(source: Source, place: earth.Location, spacing: f64) -> f64 {
	SOURCE_SPACING :: 30.9
	mip    := clamp(int(math.floor(math.log2(spacing / SOURCE_SPACING))), 0, MIPS - 1)
	count  := max(int(math.round(spacing / (SOURCE_SPACING * f64(int(1) << uint(mip))))), 1)

	latitude  := math.to_degrees(place.latitude)
	longitude := math.to_degrees(place.longitude)
	if count == 1 { return smooth_height(source, mip, latitude, longitude) }

	size := to_degrees(place, spacing)
	sum: f64
	for y in 0..<count {
		for x in 0..<count {
			offset := (([2]f64{f64(x), f64(y)} + 0.5) / f64(count) - 0.5) * size
			sum += smooth_height(source, mip, clamp(latitude + offset.y, -90, 90), longitude + offset.x)
		}
	}
	return sum / f64(count * count)
}

tile_heights :: proc(source: ^Source, header: terrain.Header, tile: terrain.Tile, heights: ^terrain.Heights) -> (has_data: bool) {
	spacing := terrain.level_spacing(tile.level)
	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			height := source_height(source^, terrain.tile_location(tile, {f64(x), f64(y)}), spacing)
			sample := terrain.height_to_sample(header, height)
			heights[terrain.sample_index(x, y)] = sample
			if sample != terrain.NO_DATA { has_data = true }
		}
	}
	return
}
