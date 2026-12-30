package terrain

import "base:runtime"
import "core:compress/deflate"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "../earth"
import "../source"

/*
A region file contains the tiles of an area at several levels:

	Header
	the layers of each tile, compressed individually
	Index_Entry for each layer
	attribution notice, which must be displayed to the user

Little-endian. Tiles can be partially covered: missing samples are NO_DATA, and are filled from coarser data or from other regions.

Sea level is exactly 0. Land is never exactly 0, as elevations below sea level are valid, for example in the Ebro Delta.
*/

MAGIC   :: [4]u8{'F', 'S', 'T', 'R'}
VERSION :: 15 // must be incremented with every format change

// Changes: version 3 added airports, version 4 shore distances, version 5 colors, version 6 roads, version 7 buildings, version 8 taxiways
// and aprons, version 10 rock types, version 11 parking lots, version 12 building materials, version 13 regional terminals,
// version 14 roof orientations, raised parts and more building types, and version 15 sports pitches and stadiums. Older versions are otherwise compatible.
OLDEST_VERSION :: 1

Header :: struct #packed {
	magic:         [4]u8,
	version:       u32,
	samples:       u32, // SAMPLES
	border:        u32, // BORDER
	min_level:     u32,
	max_level:     u32,
	height_offset: f32, // height in meters = height_offset + height_scale * sample
	height_scale:  f32,
	height_zero:   Height_Zero,
	entry_count:   u32,
	index_offset:  u64, // bytes from the start of the file
	notice_size:   u32, // bytes, directly after the index
	osm_time:      u32, // timestamp of the OpenStreetMap data, in Unix time. 0 if unknown.
	area:          Area,
}

// Vertical datum.
Height_Zero :: enum u32 {
	Ellipsoid, // WGS84 ellipsoid, see package earth
	EGM2008,   // geoid, which deviates by up to 100 m from the ellipsoid. Currently treated as identical.
}

// Degrees.
Area :: struct #packed {
	south, west, north, east: f64,
}

// The global terrain is much coarser than regions. Over this distance inside the region boundary, the game interpolates between both, and omits
// airports.
BLEND_DISTANCE :: 10_000 // m

// Expanded by the blend distance, so that all of `area` has full detail.
area_with_blend :: proc(area: Area) -> Area {
	// The latitude farthest from the equator, where a degree of longitude is shortest.
	latitude := math.to_radians(min(max(abs(area.south), abs(area.north)), 89))
	margin   := BLEND_DISTANCE / earth.meters_per_degree(latitude)
	// Rounded, as the coordinates are part of cache file names.
	down :: proc(degrees: f64) -> f64 { return math.floor(degrees * 1000) / 1000 }
	up   :: proc(degrees: f64) -> f64 { return math.ceil(degrees * 1000) / 1000 }
	return {
		south = max(down(area.south - margin.y), -90),
		west  = max(down(area.west - margin.x), -180),
		north = min(up(area.north + margin.y), 90),
		east  = min(up(area.east + margin.x), 180),
	}
}

// Layers are independent, so they can be loaded on demand.
Layer :: enum u8 {
	Heights, // present in every tile
	Cover,
	Airports, // text, see package airports. Stored in the tile at AIRPORTS_LEVEL that contains the airport center.
	Shore,    // see shore.odin
	Colors,   // see Tile_Colors
	Roads,    // see roads.odin
	Buildings, // see buildings.odin
	Parking,   // see parking.odin
}

// Tiles of 78 km, or the finest level if the region has fewer levels.
AIRPORTS_LEVEL :: 7

Index_Entry :: struct #packed {
	face:   Face,
	level:  u8,
	layer:  Layer,
	_:      u8,
	x, y:   u32,
	size:   u32, // compressed size in bytes
	offset: u64, // bytes from the start of the file
}

// Quantized heights, row-major, including the border. Indexed with `sample_index`.
Heights :: [STRIDE * STRIDE]u16

NO_DATA :: max(u16)

@(private) MOST_LAYER_BYTES :: 32_000_000 // compressed. Larger sizes are treated as corruption.

// `x` and `y` range from -BORDER to QUADS + BORDER.
sample_index :: proc(x, y: int) -> int {
	return (y + BORDER) * STRIDE + x + BORDER
}

Region_Error :: enum {
	None,
	Not_A_Region,
	Wrong_Version, // incompatible format version
	Corrupt,
	No_Such_Tile,
}

Error :: union #shared_nil {
	Region_Error,
	source.Error,
	os.Error,
	runtime.Allocator_Error,
	deflate.Error,
}

Region :: struct {
	source: source.Source, // backing data
	header: Header,
	notice: string,
	tiles:  map[Tile][Layer]Part,
}

// Location of a layer in the file. `size` is 0 if the tile doesn't have it.
Part :: struct {
	offset: u64,
	size:   u32,
}

// Reads only the header and the index.
@(require_results)
region_open :: proc(path: string, allocator := context.allocator) -> (region: Region, err: Error) {
	return region_open_source(source.open_file(path) or_return, allocator)
}

// Ownership passes to the region, including on error.
@(require_results)
region_open_source :: proc(from: source.Source, allocator := context.allocator) -> (region: Region, err: Error) {
	region.source = from
	defer if err != nil { region_close(&region) }
	_region_read_index(&region, allocator) or_return
	return
}

// Whether it contains all tiles required of the global terrain.
@(require_results)
region_is_world :: proc(region: Region) -> bool {
	for face in Face {
		for level in u8(0)..=WORLD_MAX_LEVEL {
			for y in 0..<u32(1) << level {
				for x in 0..<u32(1) << level { if (Tile{face, level, x, y}) not_in region.tiles { return false } }
			}
		}
	}
	return true
}

// Global terrain without land, as a fallback. All tiles share the same layer data in `data`, which must be freed after closing the region.
@(require_results)
region_only_sea :: proc(allocator := context.allocator) -> (region: Region, data: []u8, err: Error) {
	heights := new(Heights, allocator) or_return
	defer free(heights, allocator)
	data = heights_compress(heights, allocator) or_return
	region.source        = source.from_memory(data)
	region.header        = {magic = MAGIC, version = VERSION, samples = SAMPLES, border = BORDER, max_level = WORLD_MAX_LEVEL, height_scale = 1}
	region.header.area   = {-90, -180, 90, 180}
	region.tiles         = make(map[Tile][Layer]Part, 512, allocator)
	for face in Face {
		for level in u8(0)..=WORLD_MAX_LEVEL {
			for y in 0..<u32(1) << level {
				for x in 0..<u32(1) << level { region.tiles[Tile{face, level, x, y}] = {.Heights = {0, u32(len(data))}, .Cover = {}, .Airports = {}, .Shore = {}, .Colors = {}, .Roads = {}, .Buildings = {}, .Parking = {}} }
			}
		}
	}
	return
}

@(private)
_region_read_index :: proc(region: ^Region, allocator: runtime.Allocator) -> Error {
	region.tiles.allocator = allocator
	file_size := region.source.size

	// Untrusted input: all values are validated.
	h := &region.header
	if file_size < size_of(Header) { return .Not_A_Region }
	source.read(region.source, mem.ptr_to_bytes(h), 0) or_return
	if h.magic != MAGIC { return .Not_A_Region }
	if h.version < OLDEST_VERSION || h.version > VERSION { return .Wrong_Version }

	index_size := u64(h.entry_count) * size_of(Index_Entry)
	if h.samples != SAMPLES || h.border != BORDER || h.max_level > MAX_LEVEL || h.min_level > h.max_level ||
	   h.index_offset > file_size || index_size + u64(h.notice_size) > file_size - h.index_offset ||
	   !(h.height_scale > 0) {
		return .Corrupt
	}

	index := make([]Index_Entry, h.entry_count, allocator) or_return
	defer delete(index, allocator)
	source.read(region.source, slice.to_bytes(index), h.index_offset) or_return
	reserve(&region.tiles, len(index)) or_return
	for entry in index {
		if entry.layer > max(Layer) { continue } // unknown layer of a newer version
		if entry.face > max(Face) || entry.level > MAX_LEVEL || entry.x >> entry.level != 0 || entry.y >> entry.level != 0 ||
		   entry.offset > file_size || u64(entry.size) > file_size - entry.offset || entry.size == 0 || entry.size > MOST_LAYER_BYTES {
			return .Corrupt
		}
		tile := Tile{entry.face, entry.level, entry.x, entry.y}
		parts := region.tiles[tile]
		parts[entry.layer]  = {entry.offset, entry.size}
		region.tiles[tile] = parts
	}
	for _, parts in region.tiles {
		if parts[.Heights].size == 0 { return .Corrupt }
	}

	notice := make([]u8, h.notice_size, allocator) or_return
	region.notice = string(notice)
	source.read(region.source, notice, h.index_offset + index_size) or_return
	return nil
}

region_close :: proc(region: ^Region) {
	delete(region.notice, region.tiles.allocator)
	delete(region.tiles)
	source.close(&region.source)
	region^ = {}
}

// The following procedures are thread-safe.
@(require_results)
region_read_tile :: proc(region: Region, tile: Tile, heights: ^Heights) -> Error {
	compressed := _region_read_layer(region, tile, .Heights) or_return
	return heights_decompress(compressed, heights)
}

// Optional layers.
@(require_results)
region_has :: proc(region: Region, tile: Tile, layer: Layer) -> bool {
	parts := region.tiles[tile] // separate statement, as a combined expression crashes on missing keys
	return parts[layer].size > 0
}

@(require_results)
region_read_cover :: proc(region: Region, tile: Tile, cover: ^Cover_Map) -> Error {
	compressed := _region_read_layer(region, tile, .Cover) or_return
	return cover_decompress(compressed, cover)
}

// For tiles without this layer, use `shore_from_heights`.
@(require_results)
region_read_shore :: proc(region: Region, tile: Tile, shore: ^Shore) -> Error {
	compressed := _region_read_layer(region, tile, .Shore) or_return
	return shore_decompress(compressed, shore)
}

@(require_results)
region_read_colors :: proc(region: Region, tile: Tile, colors: ^Tile_Colors) -> Error {
	compressed := _region_read_layer(region, tile, .Colors) or_return
	return tile_colors_decompress(compressed, colors)
}

@(require_results)
region_read_airports :: proc(region: Region, tile: Tile, allocator := context.allocator) -> (text: string, err: Error) {
	bytes := _region_read_layer(region, tile, .Airports) or_return
	return strings.clone(string(bytes), allocator)
}

@(private)
_region_read_layer :: proc(region: Region, tile: Tile, layer: Layer) -> (compressed: []u8, err: Error) {
	parts := region.tiles[tile]
	part  := parts[layer]
	if part.size == 0 { return nil, .No_Such_Tile }
	compressed = make([]u8, part.size, context.temp_allocator) or_return
	source.read(region.source, compressed, part.offset) or_return
	return
}

height_to_sample :: proc(header: Header, meters: f64) -> u16 {
	if math.is_nan(meters) { return NO_DATA }
	sample := math.round((meters - f64(header.height_offset)) / f64(header.height_scale))
	if meters != 0 && f64(header.height_offset) + f64(header.height_scale) * sample == 0 {
		sample += math.sign(meters) // rounding must not turn land into sea
	}
	return u16(clamp(sample, 0, f64(NO_DATA - 1)))
}

sample_to_height :: proc(header: Header, sample: u16) -> f64 {
	if sample == NO_DATA { return math.nan_f64() }
	return f64(header.height_offset) + f64(header.height_scale) * f64(sample)
}

/*
NaN if there is no data. For `sample`, see `tile_at`.

Interpolates on the two triangles of each quad, exactly as rendered, so that wheel contact matches the visible surface.
*/
height_in_tile :: proc(header: Header, heights: ^Heights, sample: [2]f64) -> f64 {
	x := clamp(int(sample.x), 0, QUADS - 1)
	y := clamp(int(sample.y), 0, QUADS - 1)
	t := sample - {f64(x), f64(y)}
	at :: proc(header: Header, heights: ^Heights, x, y: int) -> f64 {
		return sample_to_height(header, heights[sample_index(x, y)])
	}
	b, c := at(header, heights, x + 1, y), at(header, heights, x, y + 1)
	if t.x + t.y < 1 {
		a := at(header, heights, x, y)
		return a + (b - a) * t.x + (c - a) * t.y
	}
	d := at(header, heights, x + 1, y + 1)
	return d + (c - d) * (1 - t.x) + (b - d) * (1 - t.y)
}

/*
Heights have little byte-level redundancy, but are spatially predictable. Only the residuals are stored, which are mostly small and compress
well.

The predictor is the median edge detector of JPEG-LS (LOCO-I).
*/
@(private)
_predict :: proc "contextless" (heights: ^Heights, i: int) -> u16 {
	x, y := i % STRIDE, i / STRIDE
	if i == 0 { return 0 }
	if y == 0 { return heights[i - 1] }
	if x == 0 { return heights[i - STRIDE] }
	left, below, corner := heights[i - 1], heights[i - STRIDE], heights[i - STRIDE - 1]
	switch {
	case corner >= max(left, below): return min(left, below)
	case corner <= min(left, below): return max(left, below)
	}
	return left + below - corner
}

@(require_results)
heights_compress :: proc(heights: ^Heights, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	N :: len(Heights)
	split := make([]u8, N * 2, context.temp_allocator) or_return
	for h, i in heights {
		wrong := h - _predict(heights, i) // may wrap around, which is reversed in `heights_decompress`

		// ZigZag encoding, as the sign extension of negative residuals sets all high bits: 0, -1, 1, -2, 2...
		zigzag := (wrong << 1) ~ u16(i16(wrong) >> 15)

		// Low bytes first, as the high bytes are mostly 0.
		split[i]     = u8(zigzag)
		split[i + N] = u8(zigzag >> 8)
	}
	return _compress(split, allocator, .Filtered)
}

@(require_results)
heights_decompress :: proc(compressed: []u8, heights: ^Heights) -> Error {
	N :: len(Heights)
	split := _decompress(compressed, N * 2, context.temp_allocator) or_return

	for &h, i in heights {
		zigzag := u16(split[i]) | u16(split[i + N]) << 8
		h = _predict(heights, i) + ((zigzag >> 1) ~ -(zigzag & 1))
	}
	return nil
}

// Suffix of a completed region file that is waiting to replace an open one.
WAITING :: ".new"

// Writes a region file. The output only appears at `path` with `writer_finish`, so partial files are never visible.
Writer :: struct {
	file:       ^os.File,
	path:       string,
	unfinished: string, // temporary path
	header:     Header,
	index:      [dynamic]Index_Entry,
	offset:     u64,
}

@(require_results)
writer_open :: proc(path: string, header: Header, allocator := context.allocator) -> (writer: Writer, err: Error) {
	writer.path       = strings.clone(path, allocator) or_return
	writer.unfinished = strings.concatenate({path, ".unfinished"}, allocator) or_return
	writer.header     = header
	writer.index      = make([dynamic]Index_Entry, allocator)
	writer.offset     = size_of(Header) // written at the end
	writer.file       = os.create(writer.unfinished) or_return
	return
}

@(require_results)
writer_add :: proc(writer: ^Writer, tile: Tile, layer: Layer, compressed: []u8) -> Error {
	_write_all(writer.file, compressed, writer.offset) or_return
	append(&writer.index, Index_Entry{
		face = tile.face, level = tile.level, layer = layer, x = tile.x, y = tile.y,
		size = u32(len(compressed)), offset = writer.offset,
	}) or_return
	writer.offset += u64(len(compressed))
	return nil
}

@(require_results)
writer_finish :: proc(writer: ^Writer, notice: string) -> Error {
	h := &writer.header
	h.magic        = MAGIC
	h.version      = VERSION
	h.samples      = SAMPLES
	h.border       = BORDER
	h.entry_count  = u32(len(writer.index))
	h.index_offset = writer.offset
	h.notice_size  = u32(len(notice))

	index := slice.to_bytes(writer.index[:])
	_write_all(writer.file, index, writer.offset) or_return
	_write_all(writer.file, transmute([]u8)notice, writer.offset + u64(len(index))) or_return
	_write_all(writer.file, mem.ptr_to_bytes(h), 0) or_return
	os.close(writer.file) or_return
	writer.file = nil
	if err := os.rename(writer.unfinished, writer.path); err != nil {
		// On Windows this fails while the game has the target open. The game installs the new file when it reopens its regions.
		os.rename(writer.unfinished, strings.concatenate({writer.path, WAITING}, context.temp_allocator)) or_return
	}
	return nil
}

// Must always be called, including after errors.
writer_destroy :: proc(writer: ^Writer) {
	if writer.file != nil { os.close(writer.file) }
	allocator := writer.index.allocator
	delete(writer.path, allocator)
	delete(writer.unfinished, allocator)
	delete(writer.index)
	writer^ = {}
}

// Handles partial writes.
@(private)
_write_all :: proc(file: ^os.File, data: []u8, offset: u64) -> Error {
	data, offset := data, offset
	for len(data) > 0 {
		n := os.write_at(file, data, i64(offset)) or_return
		data = data[n:]
		offset += u64(n)
	}
	return nil
}
