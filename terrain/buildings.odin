package terrain

/*
Buildings are outlines with a height. Each is only in the tile that has its middle, so a part of it can be outside. Less detailed tiles only
have the large ones, as the others would be smaller than a pixel, and with simpler outlines.
*/
BUILDINGS_LEVEL     :: 11 // The most detailed tiles with buildings. Those with more detail are inside of one of these.
BUILDINGS_MIN_LEVEL :: 8
HIGHEST_BUILDING    :: 830.0 // m, the Burj Khalifa

// The smallest in tiles of each level, in meters: the higher one of its height and the side of a square that is as large as the building.
@(rodata)
BUILDINGS_FROM := [BUILDINGS_LEVEL + 1]f64{8 = 80, 9 = 40, 10 = 20, 11 = 0}

Building_Use :: enum u8 { Unknown, House, Apartments, Shop, Office, Industry, Public, Church, Shed, Roof, Hangar }

// How we know how high it is, from the best to the worst.
Building_Height :: enum u8 {
	Mapped,    // in meters, by the people of OpenStreetMap
	Floors,    // they only counted those
	Satellite, // what is on top of the ground there
	Guess,     // from its size, its use and its neighbors
}

Building_Kind :: struct #packed {
	height:  u16, // in steps of 10 cm
	use:     Building_Use,
	known:   Building_Height,
	color:   [3]u8, // of its roof from space: the square root of how much light it reflects, as our eyes see dark colors better. 0 if unknown.
}

Building :: struct {
	using kind: Building_Kind,
	corners:    [][2]i32, // from the corner of the tile, as `Road_Point.at`. First the outline, to the left around it, and then courtyards, to the right.
	ends:       []u32,    // where each of those ends in `corners`
}

@(private) MOST_BUILDING_BYTES :: 64_000_000

@(require_results)
buildings_compress :: proc(buildings: []Building, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	context.allocator = context.temp_allocator
	// Numbers of the same type compress better together.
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

// Other people make these files too, so this doesn't trust any number in them. Free it with `buildings_delete`.
@(require_results)
buildings_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (buildings: []Building, err: Error) {
	if len(compressed) < 4 { return nil, .Corrupt }
	size := int((^u32le)(raw_data(compressed))^)
	if size > MOST_BUILDING_BYTES { return nil, .Corrupt }
	bytes := _decompress(compressed[4:], size, context.temp_allocator) or_return

	count        := _take_between(&bytes, 0, size) or_return
	ring_count   := _take_between(&bytes, 0, size) or_return
	corner_count := _take_between(&bytes, 0, size) or_return
	counts_size  := _take_between(&bytes, 0, size) or_return
	if count == 0 { return }
	if count * size_of(Building_Kind) + counts_size > len(bytes) || ring_count < count { return nil, .Corrupt }

	// The corners of all buildings are next to each other, and so are the ends.
	corners := make([][2]i32, corner_count, allocator) or_return
	ends, ends_err := make([]u32, ring_count, allocator)
	read, read_err := make([]Building, count, allocator)
	err = ends_err if ends_err != nil else read_err
	if err == nil { err = _buildings_read(bytes, counts_size, corners, ends, read) }
	if err != nil {
		delete(corners, allocator)
		delete(ends, allocator)
		delete(read, allocator)
		return nil, err
	}
	return read, nil
}

@(private)
_buildings_read :: proc(bytes: []u8, counts_size: int, corners: [][2]i32, ends: []u32, buildings: []Building) -> Error {
	corners, ends := corners, ends
	counts := bytes[len(buildings) * size_of(Building_Kind):]
	places := counts[counts_size:]
	counts  = counts[:counts_size]
	last: [2]int
	for &b, i in buildings {
		kind: [size_of(Building_Kind)]u8
		for &byte, part in kind { byte = bytes[part * len(buildings) + i] }
		b.kind = transmute(Building_Kind)kind
		if b.use > max(Building_Use) || b.known > max(Building_Height) { return .Corrupt }
		rings := _take_between(&counts, 1, len(ends)) or_return
		b.ends, ends = ends[:rings], ends[rings:]
		total := 0
		for &end in b.ends {
			total += _take_between(&counts, 3, len(corners) - total) or_return
			end = u32(total)
		}
		b.corners, corners = corners[:total], corners[total:]
		for &c in b.corners {
			// Nothing in our tiles is further away than this, and it can't overflow.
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

// Not every tile has them. Free them with `buildings_delete`.
@(require_results)
region_read_buildings :: proc(region: Region, tile: Tile, allocator := context.allocator) -> (buildings: []Building, err: Error) {
	compressed := _region_read_layer(region, tile, .Buildings) or_return
	return buildings_decompress(compressed, allocator)
}
