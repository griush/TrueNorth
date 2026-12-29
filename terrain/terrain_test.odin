package terrain

import "../earth"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

@(private="file")
distance :: proc(a, b: earth.Location) -> f64 {
	return linalg.distance(earth.position(a), earth.position(b))
}

@(test)
location_to_tile_and_back :: proc(t: ^testing.T) {
	faces: bit_set[Face]
	for lat := -90.0; lat <= 90; lat += 7.5 {
		for lon := -180.0; lon <= 180; lon += 7.5 {
			for level in ([]u8{0, 5, 11, MAX_LEVEL}) {
				place := earth.location_degrees(lat, lon, 0)
				tile, sample := tile_at(place, level)
				faces += {tile.face}
				testing.expect(t, sample.x >= 0 && sample.x <= QUADS && sample.y >= 0 && sample.y <= QUADS)
				error := distance(place, tile_location(tile, sample))
				testing.expectf(t, error < 1e-6, "%v, %v: error of %v m", lat, lon, error)
			}
		}
	}
	testing.expect(t, faces == ~{}, "all faces must occur")
}

@(test)
neighbors_share_their_edge :: proc(t: ^testing.T) {
	a, b := Tile{.Positive_X, 3, 2, 7}, Tile{.Positive_X, 3, 3, 7}
	for i in 0..=QUADS {
		testing.expect(t, distance(tile_location(a, {QUADS, f64(i)}), tile_location(b, {0, f64(i)})) < 1e-6)
	}
	// Continuity across a cube edge: from the top of Positive_X to the pole.
	for i in 0..=QUADS {
		place := tile_location(a, {f64(i), QUADS})
		face, point := location_face({place.latitude + 1e-9, place.longitude, 0})
		testing.expect(t, face == .Positive_Z)
		testing.expect(t, distance(face_location(face, point), place) < 0.01)
	}
}

@(test)
tiles_are_about_as_large_as_promised :: proc(t: ^testing.T) {
	for x in u32(0)..<16 {
		for y in u32(0)..<16 {
			tile := Tile{.Positive_Y, 4, x, y}
			spacing := distance(tile_location(tile, {128, 128}), tile_location(tile, {129, 128}))
			ratio := spacing / level_spacing(4)
			testing.expectf(t, ratio > 0.7 && ratio < 1.3, "%v x the mean", ratio)
		}
	}
}

@(private="file")
test_heights :: proc(heights: ^Heights) {
	for &h, i in heights {
		h = u16(5000 + 3000 * math.sin(f64(i % STRIDE) / 40) * math.cos(f64(i / STRIDE) / 30)) + u16(rand.int_max(4))
	}
	for i in 0..<500 { heights[rand.int_max(len(heights))] = u16(rand.uint32()) if i % 2 == 0 else NO_DATA }
}

@(test)
compression_loses_nothing :: proc(t: ^testing.T) {
	before, after := new(Heights, context.temp_allocator), new(Heights, context.temp_allocator)
	test_heights(before)
	compressed, err := heights_compress(before, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, heights_decompress(compressed, after), nil)
	testing.expect(t, before^ == after^)
	testing.expect(t, heights_decompress(compressed[:len(compressed) / 2], after) != nil, "truncated data must be rejected")
}

@(test)
only_the_sea_is_at_zero :: proc(t: ^testing.T) {
	header := Header{height_offset = -1050, height_scale = 0.1875}
	for height in ([]f64{-400, -1, -0.01, 0, 0.01, 1, 3143, 8849}) {
		stored := sample_to_height(header, height_to_sample(header, height))
		testing.expectf(t, (stored == 0) == (height == 0), "expected %v, got %v", height, stored)
		testing.expectf(t, abs(stored - height) < 0.2, "expected %v, got %v", height, stored)
	}
	testing.expect(t, math.is_nan(sample_to_height(header, height_to_sample(header, math.nan_f64()))))
}

@(test)
write_and_read_region :: proc(t: ^testing.T) {
	PATH :: "build/test.terrain"
	tile := Tile{.Negative_Y, 9, 300, 511}
	before, after := new(Heights, context.temp_allocator), new(Heights, context.temp_allocator)
	test_heights(before)
	compressed, _ := heights_compress(before, context.temp_allocator)
	cover_before, cover_after := new(Cover_Map, context.temp_allocator), new(Cover_Map, context.temp_allocator)
	for &cell, i in cover_before { cell = {type = Cover((i / 700 + i % COVER_STRIDE / 9) % len(Cover)), rock = Rock(i / 900 % len(Rock))} }
	cover_compressed, _ := cover_compress(cover_before, context.temp_allocator)

	colors_before, colors_after := new(Tile_Colors, context.temp_allocator), new(Tile_Colors, context.temp_allocator)
	for &b, i in colors_before { b = u8(i * i / 50) }
	colors_compressed, _ := tile_colors_compress(colors_before, context.temp_allocator)

	writer, open_err := writer_open(PATH, {min_level = 9, max_level = 9, height_offset = -1000, height_scale = 0.2})
	defer writer_destroy(&writer)
	testing.expect_value(t, open_err, nil)
	testing.expect_value(t, writer_add(&writer, tile, .Heights, compressed), nil)
	testing.expect_value(t, writer_add(&writer, tile, .Cover, cover_compressed), nil)
	testing.expect_value(t, writer_add(&writer, tile, .Colors, colors_compressed), nil)
	testing.expect_value(t, writer_add(&writer, tile, .Airports, transmute([]u8)string("an airport")), nil)
	testing.expect_value(t, writer_finish(&writer, "from a test"), nil)
	defer os.remove(PATH)

	region, err := region_open(PATH)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, region.notice, "from a test")
	testing.expect_value(t, region_read_tile(region, tile, after), nil)
	testing.expect(t, before^ == after^)
	testing.expect(t, region_has(region, tile, .Cover) && !region_has(region, {}, .Cover))
	testing.expect_value(t, region_read_cover(region, tile, cover_after), nil)
	testing.expect(t, cover_before^ == cover_after^)
	testing.expect_value(t, region_read_colors(region, tile, colors_after), nil)
	testing.expect(t, colors_before^ == colors_after^)
	text, text_err := region_read_airports(region, tile, context.temp_allocator)
	testing.expect_value(t, text_err, nil)
	testing.expect_value(t, text, "an airport")
	testing.expect_value(t, region_read_tile(region, {}, after), Region_Error.No_Such_Tile)
	testing.expect(t, abs(sample_to_height(region.header, height_to_sample(region.header, 3143.1)) - 3143.1) < 0.101)
	region_close(&region)

	// Fuzzing: corrupt bytes may go undetected, but must not cause a crash.
	data, _ := os.read_entire_file(PATH, context.temp_allocator)
	for i in 0..<200 {
		damaged := make([]u8, len(data), context.temp_allocator)
		copy(damaged, data)
		at := rand.int_max(size_of(Header)) if i % 2 == 0 else len(data) - 1 - rand.int_max(60)
		damaged[at] = u8(rand.uint32())
		_ = os.write_entire_file(PATH, damaged)
		if r, damaged_err := region_open(PATH); damaged_err == nil {
			for key in r.tiles {
				_ = region_read_tile(r, key, after)
				_ = region_read_cover(r, key, cover_after)
			}
			region_close(&r)
		}
	}
}

// The built-in fallback.
@(test)
earth_without_land :: proc(t: ^testing.T) {
	sea, data, err := region_only_sea()
	testing.expect_value(t, err, nil)
	defer delete(data)
	defer region_close(&sea)
	testing.expect(t, region_is_world(sea))
	heights := new(Heights)
	defer free(heights)
	testing.expect_value(t, region_read_tile(sea, {max(Face), WORLD_MAX_LEVEL, 7, 5}, heights), nil)
	for h in heights { if sample_to_height(sea.header, h) != 0 { testing.fail_now(t, "unexpected land") } }
}

// Assets are in a separate repository and optional.
@(private="file")
asset :: proc(name: string) -> (path: string, found: bool) {
	path = strings.concatenate({#directory + "../assets/", name}, context.temp_allocator)
	if os.is_file(path) { return path, true }
	log.warnf("Skipped, file not found: assets/%s", name)
	return "", false
}

// The global terrain must be complete and plausible.
@(test)
world_is_like_the_real_one :: proc(t: ^testing.T) {
	path, found := asset("earth/world.terrain")
	if !found { return }
	world, err := region_open(path)
	testing.expect_value(t, err, nil)
	defer region_close(&world)
	testing.expect(t, region_is_world(world))
	testing.expect_value(t, len(world.tiles), 6 * (1 + 4 + 16 + 64))

	heights := new(Heights)
	defer free(heights)
	for tile in world.tiles {
		testing.expect_value(t, region_read_tile(world, tile, heights), nil)
		for h in heights { if h == NO_DATA { testing.fail_now(t, "missing data") } }
		free_all(context.temp_allocator)
	}

	Known :: struct { name: string, latitude, longitude, lowest, highest: f64 }
	for place in ([]Known{
		{"Atlantic",       0,    -30,       0,    0},
		{"Caspian Sea",   42,     51,       0,    0},
		{"Paris",         48.85,   2.35,   20,  130},
		{"Dead Sea",      31.5,   35.5,  -440, -200},
		{"Tibet",         33,     88,    4500, 5500},
		{"South Pole",   -90,      0,    2750, 2900},
		{"Greenland",     72,    -40,    2900, 3300},
	}) {
		tile, sample := tile_at(earth.location_degrees(place.latitude, place.longitude, 0), WORLD_MAX_LEVEL)
		testing.expect_value(t, region_read_tile(world, tile, heights), nil)
		height := height_in_tile(world.header, heights, sample)
		testing.expectf(t, height >= place.lowest && height <= place.highest, "%s: %.0f m", place.name, height)
	}
}

@(test)
colors_are_at_the_right_place :: proc(t: ^testing.T) {
	path, found := asset("earth/world_colors.bin")
	if !found { return }
	compressed, read_err := os.read_entire_file(path, context.allocator)
	testing.expect_value(t, read_err, nil)
	defer delete(compressed)
	blocks, err := world_colors_decompress(compressed)
	defer delete(blocks)
	testing.expect(t, err == nil)
	if err != nil { return }

	// First endpoint of the BC block at this location, as linear RGB from 0 to 1.
	color_at :: proc(blocks: []u8, lat, lon: f64) -> [3]f32 {
		x := int((lon + 180) / 360 * f64(WORLD_COLORS_SIZE.x)) / 4
		y := int((90 - lat) / 180 * f64(WORLD_COLORS_SIZE.y)) / 4
		i := (y * (WORLD_COLORS_SIZE.x / 4) + x) * 8
		c := u16(blocks[i]) | u16(blocks[i + 1]) << 8
		return {f32(c >> 11) / 31, f32(c >> 5 & 63) / 63, f32(c & 31) / 31}
	}
	sahara    := color_at(blocks, 23.3, 5.6)
	amazon    := color_at(blocks, -5, -65)
	greenland := color_at(blocks, 72, -40)
	superior  := color_at(blocks, 47.7, -87.5)
	siberia   := color_at(blocks, 62, 100) // seasonal snow
	testing.expectf(t, sahara.r > 0.5 && sahara.r > sahara.b * 1.3, "Sahara: %v", sahara)
	testing.expectf(t, amazon.g < 0.35 && amazon.g > amazon.r,      "Amazon: %v", amazon)
	testing.expectf(t, min(greenland.r, greenland.b) > 0.7,         "Greenland: %v", greenland)
	testing.expectf(t, superior.b > superior.r && superior.r < 0.2, "Lake Superior: %v", superior)
	testing.expectf(t, siberia.r < 0.45,                            "Siberia: %v", siberia)
}

// Compression is lossless for arbitrary input.
@(test)
shore_compresses :: proc(t: ^testing.T) {
	shore, back := new(Shore), new(Shore)
	defer free(shore)
	defer free(back)
	for &s, i in shore { s = i8(clamp((i % STRIDE - 100) * 3, -128, 127)) if i % 7 != 0 else i8(i % 256 - 128) }
	compressed, err := shore_compress(shore)
	defer delete(compressed)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, shore_decompress(compressed, back), nil)
	testing.expect(t, shore^ == back^)
	free_all(context.temp_allocator)
}

// With only a land mask, the coastline is placed halfway between samples.
@(test)
shore_of_old_files :: proc(t: ^testing.T) {
	header := Header{height_offset = -1050, height_scale = 0.1875}
	heights, shore := new(Heights), new(Shore)
	defer free(heights)
	defer free(shore)
	COAST :: 100 // last sea sample
	for &h, i in heights { h = height_to_sample(header, 0 if i % STRIDE <= COAST else 5) }
	shore_from_heights(header, heights, shore)
	for x in 0..<STRIDE {
		meters := shore_to_meters(shore[50 * STRIDE + x], 20)
		expected := clamp((f64(x) - COAST - 0.5) * 20, -320, 320)
		testing.expectf(t, abs(meters - expected) <= 2.6, "%d: got %f, expected %f", x, meters, expected)
	}
	free_all(context.temp_allocator)
}

// A north-south coastline with a 20 m cliff to the east, and a flat plateau beyond.
@(private="file")
coast_example :: proc(x, y: int) -> (height, shore: f64) {
	spacing := level_spacing(11)
	shore = (f64(x) - 100.3 + 3 * math.sin(f64(y) / 9)) * spacing
	height = 0 if shore < 0 else 20 + (30 * math.smoothstep(150.0, 200.0, f64(x)))
	return
}

@(private="file")
refine_example :: proc(tile: Tile, heights: ^Heights, shore: ^[STRIDE * STRIDE]f32) -> Header {
	header := Header{height_offset = -1050, height_scale = 0.1875}
	from   := new(Layers, context.temp_allocator)
	for y in -BORDER..=QUADS + BORDER {
		for x in -BORDER..=QUADS + BORDER {
			i := sample_index(x, y)
			height, meters := coast_example(x, y)
			from.heights[i] = height_to_sample(header, height)
			from.shore[i]   = shore_from_meters(meters, level_spacing(11))
		}
	}
	for &cell in from.cover { cell = {type = .Grass, rock = .Volcanic} }
	cover := new(Cover_Map, context.temp_allocator)
	fine := refine(header, from, {.Positive_X, 11, 0, 0}, tile, heights, shore, cover)
	for cell in cover { if cell.type != .Grass || cell.rock != .Volcanic { return {} } }
	return fine
}

@(test)
refined_coast :: proc(t: ^testing.T) {
	heights := new(Heights, context.temp_allocator)
	shore   := new([STRIDE * STRIDE]f32, context.temp_allocator)
	for column in u32(0)..<4 {
		header := refine_example({.Positive_X, 13, column, 1}, heights, shore)
		testing.expect(t, header != {}, "class must be preserved")
		for y in 0..=QUADS {
			for x in 0..=QUADS {
				i      := sample_index(x, y)
				height := sample_to_height(header, heights[i])
				testing.expect(t, (height == 0) == (shore[i] <= 0), "only the sea may be exactly 0")
				testing.expect(t, height >= 0 && height < 55, "overshoot out of bounds")
				if x % 4 != 0 || y % 4 != 0 { continue }
				// Source samples are preserved, except along the cliff.
				before, meters := coast_example(int(column) * QUADS / 4 + x / 4, QUADS / 4 + y / 4)
				testing.expect(t, abs(f64(shore[i]) - meters) < 2 || abs(meters) > 280)
				if meters > 20 { testing.expectf(t, abs(height - before) < 0.2, "got %v m, expected %v m", height, before) }
			}
		}
	}
}

@(test)
refined_neighbors_fit :: proc(t: ^testing.T) {
	a, b     := new(Heights, context.temp_allocator), new(Heights, context.temp_allocator)
	a_shore  := new([STRIDE * STRIDE]f32, context.temp_allocator)
	b_shore  := new([STRIDE * STRIDE]f32, context.temp_allocator)
	a_header := refine_example({.Positive_X, 13, 1, 1}, a, a_shore)
	b_header := refine_example({.Positive_X, 13, 1, 2}, b, b_shore)
	for x in 0..=QUADS {
		i, j := sample_index(x, QUADS), sample_index(x, 0)
		testing.expect(t, abs(sample_to_height(a_header, a[i]) - sample_to_height(b_header, b[j])) < 0.05)
		testing.expect(t, abs(a_shore[i] - b_shore[j]) < 0.01)
	}
}

@(test)
parking_stays_the_same :: proc(t: ^testing.T) {
	ring := [][2]i32{{-300, 70000}, {100, 65000}, {5000, 0}}
	hole := [][2]i32{{10, 20}, {30, 40}, {50, 65}, {0, 0}}
	lots := []Parking_Lot{
		{.Gravel, {ring}, nil},
		{.Asphalt, {ring, hole}, {{{5, -6}, {700, 20}, {-3, 71}, 12, .Any}, {{705, 14}, {58, 2}, {-3, 71}, 1, .Disabled}}},
	}
	compressed, err := parking_compress(lots)
	defer delete(compressed)
	testing.expect(t, err == nil)
	again, again_err := parking_decompress(compressed)
	defer parking_delete(again)
	testing.expect(t, again_err == nil && len(again) == len(lots))
	for lot, i in lots {
		testing.expect(t, again[i].surface == lot.surface && slice.equal(again[i].rows, lot.rows) && len(again[i].rings) == len(lot.rings))
		for r, j in lot.rings { testing.expect(t, slice.equal(again[i].rings[j], r)) }
	}
	// Corrupt input must fail without a crash.
	broken := slice.clone(compressed, context.temp_allocator)
	for &b in broken {
		before := b
		for bit in uint(0)..<8 {
			b = before ~ 1 << bit
			if l, e := parking_decompress(broken); e == nil { parking_delete(l) }
		}
		b = before
	}
	for size in 0..<len(compressed) { if l, e := parking_decompress(compressed[:size]); e == nil { parking_delete(l) } }
}

@(test)
roads_stay_the_same :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	a := []Road_Point{{{-300, 70000}, 0, false}, {{100, 65000}, 12000, true}, {{5000, 0}, -32767, false}, {{5001, -1}, 0, true}}
	b := []Road_Point{{{65536, 65536}, 1, true}, {{0, 0}, 0, false}}
	roads := []Road{
		{kind = {.Motorway, .Asphalt, {lanes = 3, condition = .Good}, 50, {.One_Way, .Lit, .Bridge}, 1}, start = 123_456, points = a},
		{kind = {.Track, .Dirt, {lanes = 1}, 10, {}, -1}, points = b},
	}
	compressed, err := roads_compress(roads)
	defer delete(compressed)
	testing.expect(t, err == nil)
	again, again_err := roads_decompress(compressed)
	defer roads_delete(again)
	testing.expect(t, again_err == nil && len(again) == 2)
	for road, i in roads {
		testing.expect(t, again[i].kind == road.kind && again[i].start == road.start && slice.equal(again[i].points, road.points))
	}

	// Corrupt input must be rejected, or at least not cause a crash.
	bytes, _ := _decompress(compressed[4:], int((^u32le)(raw_data(compressed))^), context.temp_allocator)
	for i in 0..<len(bytes) {
		for value in ([]u8{0, 1, 127, 128, 255}) {
			broken := slice.clone(bytes, context.temp_allocator)
			broken[i] = value
			packed, _ := _compress(broken, context.temp_allocator)
			size: u32le = u32le(len(broken))
			whole := slice.concatenate([][]u8{(cast([^]u8)&size)[:4], packed}, context.temp_allocator)
			if r, e := roads_decompress(whole); e == nil { roads_delete(r) }
		}
	}
	none, none_err := roads_compress(nil, context.temp_allocator)
	testing.expect(t, none_err == nil)
	r, e := roads_decompress(none)
	testing.expect(t, e == nil && len(r) == 0)
	roads_delete(r)
}

@(test)
buildings_in_files :: proc(t: ^testing.T) {
	list := []Building{
		{kind = {height = 123, use = .Apartments, known = .Floors, color = {90, 80, 70}}, corners = {{10, 20}, {500, 25}, {490, 700}, {-30, 690}}, ends = {4}},
		// With an inner ring.
		{kind = {height = 8300, use = .Office, known = .Mapped, color = {1, 2, 3}},
		 corners = {{60000, 60000}, {66000, 60000}, {66000, 66000}, {60000, 66000}, {61000, 61000}, {61000, 62000}, {62000, 61000}}, ends = {4, 7}},
		{kind = {height = 25, known = .Guess}, corners = {{0, 0}, {30, 0}, {0, 30}}, ends = {3}},
	}
	compressed, err := buildings_compress(list, context.temp_allocator)
	testing.expect(t, err == nil)
	read, read_err := buildings_decompress(compressed)
	testing.expect(t, read_err == nil && len(read) == len(list))
	for b, i in read {
		testing.expect_value(t, b.kind, list[i].kind)
		testing.expect(t, slice.equal(b.corners, list[i].corners) && slice.equal(b.ends, list[i].ends))
	}
	buildings_delete(read)

	// Corrupt input must be rejected or decode to valid data, without crashing.
	bytes, _ := _decompress(compressed[4:], int((^u32le)(raw_data(compressed))^), context.temp_allocator)
	for i in 0..<len(bytes) {
		for value in ([]u8{0, 1, 127, 128, 255}) {
			broken := slice.clone(bytes, context.temp_allocator)
			broken[i] = value
			packed, _ := _compress(broken, context.temp_allocator)
			size: u32le = u32le(len(broken))
			whole := slice.concatenate([][]u8{(cast([^]u8)&size)[:4], packed}, context.temp_allocator)
			if r, e := buildings_decompress(whole); e == nil { buildings_delete(r) }
		}
	}
	none, none_err := buildings_compress(nil, context.temp_allocator)
	testing.expect(t, none_err == nil)
	nothing, nothing_err := buildings_decompress(none)
	testing.expect(t, nothing_err == nil && len(nothing) == 0)
}

@(test)
places_outside_tiles :: proc(t: ^testing.T) {
	place := earth.location_degrees(41.9, 2.76, 0)
	tile, sample := tile_at(place, ROADS_LEVEL)
	testing.expect(t, linalg.distance(tile_sample(tile, place), sample) < 1e-6)
	next := tile
	next.x += 1
	testing.expect(t, linalg.distance(tile_sample(next, place), sample - {QUADS, 0}) < 1e-6)
}

@(test)
area_gets_full_detail :: proc(t: ^testing.T) {
	for area in ([]Area{{27.6, -18.22, 27.9, -17.8}, {-54.9, -68.4, -54.7, -68.1}, {-0.5, 9, 0.5, 10}}) {
		larger := area_with_blend(area)
		// Includes the side nearest to the equator, where a degree of longitude is longer.
		for latitude in ([]f64{area.south, area.north}) {
			scale := earth.meters_per_degree(math.to_radians(latitude))
			for margin in ([]f64{
				(area.south - larger.south) * scale.y, (larger.north - area.north) * scale.y,
				(area.west - larger.west) * scale.x, (larger.east - area.east) * scale.x,
			}) { testing.expectf(t, margin >= BLEND_DISTANCE && margin < BLEND_DISTANCE * 1.1, "%v: %v m", area, margin) }
		}
	}
	testing.expect_value(t, area_with_blend({-90, -180, 90, 180}), Area{-90, -180, 90, 180})
}
