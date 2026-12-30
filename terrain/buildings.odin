package terrain

/*
Buildings are extruded footprints. Each is stored only in the tile that contains its centroid, so it can extend beyond the tile. Coarser tiles
omit subpixel buildings, and simplify the outlines of the others.
*/
BUILDINGS_LEVEL     :: 11 // Finest level with buildings. Finer tiles use those of their ancestor at this level.
BUILDINGS_MIN_LEVEL :: 8
HIGHEST_BUILDING    :: 830.0 // m, the Burj Khalifa

// Minimum size per level in meters: maximum of the height and the square root of the footprint area.
@(rodata)
BUILDINGS_FROM := [BUILDINGS_LEVEL + 1]f64{8 = 80, 9 = 40, 10 = 20, 11 = 0}

Building_Use :: enum u8 { Unknown, House, Apartments, Shop, Office, Industry, Public, Church, Shed, Roof, Hangar, Terminal, Regional_Terminal, Greenhouse, Barn, Tank, Ruins, Stadium }

// From the tags building:material, roof:material and roof:shape. For houses, the shape is estimated from the tagged ones nearby. Unknown if missing, see
// `building_look` in building_roofs.odin of the game.
Building_Walls :: enum u8 { Unknown, Plaster, Brick, Stone, Concrete, Glass, Wood, Metal }
Building_Cover :: enum u8 { Unknown, Tiles, Slate, Shingles, Metal, Terrace, Membrane, Gravel, Glass }
Building_Shape :: enum u8 {
	Unknown, Flat,
	Pitched, // of an unknown type
	Gabled, Hipped, Pyramidal, Gambrel, Mansard, Skillion, Saltbox, Round, Dome, Onion,
}

Building_Tagged :: enum u8 {
	Roof_Color,
	Wall_Color,
	Part, // a building:part. Such buildings are mapped in detail, so nothing is added to them.
}

// Source of the height, by decreasing accuracy.
Building_Height :: enum u8 {
	Mapped,    // height tag in OpenStreetMap
	Floors,    // derived from the number of levels
	Satellite, // digital surface model
	Guess,     // estimated from footprint, use and neighbors
}

Building_Kind :: struct #packed {
	height:  u16, // units of 10 cm
	use:     Building_Use,
	known:   Building_Height,
	color:   [3]u8, // roof albedo from satellite imagery, with square root encoding for precision in dark tones. 0 if unknown.
	walls:   Building_Walls,
	cover:   Building_Cover,
	shape:   Building_Shape,
	wall_color: [3]u8, // from building:colour, in the same encoding
	tagged:  bit_set[Building_Tagged; u8], // which of the colors are from a tag. Then `color` is from roof:colour.
	lowest:  u16, // units of 10 cm above the ground, from min_height. Below it the building is open, as under a bridge.
	ridge:   Building_Ridge,
}

/*
Orientation of the roof, from roof:orientation and roof:direction: 0 if unknown, 1 with the ridge along the longer side, 2 across it, and from 3 the compass
direction that the main slope faces, in 253 steps.
*/
Building_Ridge :: distinct u8
RIDGE_ALONG      :: Building_Ridge(1)
RIDGE_ACROSS     :: Building_Ridge(2)
RIDGE_DIRECTIONS :: 253

@(private)
kind_size_of :: proc(version: u32) -> int {
	switch {
	case version >= 14: return size_of(Building_Kind)
	case version >= 12: return 14 // up to `tagged`
	}
	return 7 // up to `color`
}

Building :: struct {
	using kind: Building_Kind,
	corners:    [][2]i32, // relative to the tile origin, as `Road_Point.at`. The outer ring is counterclockwise, followed by clockwise inner rings.
	ends:       []u32,    // end offset of each ring in `corners`
}

@(private) MOST_BUILDING_BYTES :: 64_000_000

@(require_results)
buildings_compress :: proc(buildings: []Building, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	context.allocator = context.temp_allocator
	// Structure of arrays, for better compression.
	kinds: [size_of(Building_Kind)][dynamic]u8
	counts, places: [dynamic]u8
	last: [2]i32
	corner_count, ring_count := 0, 0
	for b in buildings {
		corner_count += len(b.corners)
		ring_count   += len(b.ends)
		for byte, i in transmute([size_of(Building_Kind)]u8)b.kind { append(&kinds[i], byte) }
		_put_number(&counts, len(b.ends))
		first := u32(0)
		for end in b.ends {
			_put_number(&counts, int(end - first))
			first = end
		}
		for c in b.corners {
			_put_number(&places, int(c.x - last.x))
			_put_number(&places, int(c.y - last.y))
			last = c
		}
	}
	all: [dynamic]u8
	for n in ([]int{len(buildings), ring_count, corner_count, len(counts)}) { _put_number(&all, n) }
	for list in kinds { append(&all, ..list[:]) }
	append(&all, ..counts[:])
	append(&all, ..places[:])

	packed := _compress(all[:], context.temp_allocator) or_return
	compressed = make([]u8, len(packed) + 4, allocator) or_return
	(^u32le)(raw_data(compressed))^ = u32le(len(all))
	copy(compressed[4:], packed)
	return
}

// Untrusted input: all values are validated. Free the result with `buildings_delete`.
@(require_results)
buildings_decompress :: proc(compressed: []u8, version: u32 = VERSION, allocator := context.allocator) -> (buildings: []Building, err: Error) {
	if len(compressed) < 4 { return nil, .Corrupt }
	size := int((^u32le)(raw_data(compressed))^)
	if size > MOST_BUILDING_BYTES { return nil, .Corrupt }
	bytes := _decompress(compressed[4:], size, context.temp_allocator) or_return

	count        := _take_between(&bytes, 0, size) or_return
	ring_count   := _take_between(&bytes, 0, size) or_return
	corner_count := _take_between(&bytes, 0, size) or_return
	counts_size  := _take_between(&bytes, 0, size) or_return
	if count == 0 { return }
	kind_size := kind_size_of(version)
	if count * kind_size + counts_size > len(bytes) || ring_count < count { return nil, .Corrupt }

	// The corners of all buildings share one allocation, and so do the ring offsets.
	corners := make([][2]i32, corner_count, allocator) or_return
	ends, ends_err := make([]u32, ring_count, allocator)
	read, read_err := make([]Building, count, allocator)
	err = ends_err if ends_err != nil else read_err
	if err == nil { err = _buildings_read(bytes, kind_size, counts_size, corners, ends, read) }
	if err != nil {
		delete(corners, allocator)
		delete(ends, allocator)
		delete(read, allocator)
		return nil, err
	}
	return read, nil
}

@(private)
_buildings_read :: proc(bytes: []u8, kind_size, counts_size: int, corners: [][2]i32, ends: []u32, buildings: []Building) -> Error {
	corners, ends := corners, ends
	counts := bytes[len(buildings) * kind_size:]
	places := counts[counts_size:]
	counts  = counts[:counts_size]
	last: [2]int
	for &b, i in buildings {
		kind: [size_of(Building_Kind)]u8
		for &byte, part in kind[:kind_size] { byte = bytes[part * len(buildings) + i] }
		b.kind = transmute(Building_Kind)kind
		if b.use > max(Building_Use) || b.known > max(Building_Height) || b.walls > max(Building_Walls) || b.cover > max(Building_Cover) || b.shape > max(Building_Shape) { return .Corrupt }
		rings := _take_between(&counts, 1, len(ends)) or_return
		b.ends, ends = ends[:rings], ends[rings:]
		total := 0
		for &end in b.ends {
			total += _take_between(&counts, 3, len(corners) - total) or_return
			end = u32(total)
		}
		b.corners, corners = corners[:total], corners[total:]
		for &c in b.corners {
			// Upper bound for valid coordinates, which also prevents overflow.
			for axis in 0..<2 { last[axis] += _take_between(&places, -1 << 30, 1 << 30) or_return }
			if max(abs(last.x), abs(last.y)) > 1 << 30 { return .Corrupt }
			c = {i32(last.x), i32(last.y)}
		}
	}
	return nil if len(corners) == 0 && len(ends) == 0 else .Corrupt
}

buildings_delete :: proc(buildings: []Building, allocator := context.allocator) {
	if len(buildings) > 0 {
		free(raw_data(buildings[0].corners), allocator)
		free(raw_data(buildings[0].ends), allocator)
	}
	delete(buildings, allocator)
}

// Optional layer. Free the result with `buildings_delete`.
@(require_results)
region_read_buildings :: proc(region: Region, tile: Tile, allocator := context.allocator) -> (buildings: []Building, err: Error) {
	compressed := _region_read_layer(region, tile, .Buildings) or_return
	return buildings_decompress(compressed, region.header.version, allocator)
}
