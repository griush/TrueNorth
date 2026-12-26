package terrain

import "../earth"
import "core:math/linalg"

/*
Roads are curves made of arcs, see package roads. Each tile has all roads that touch it, whole arcs at a time, so they can go a bit outside of it.
Less detailed tiles only have the important ones, as the others would be thinner than a pixel, and with fewer arcs.
*/
ROADS_LEVEL     :: 11 // The most detailed tiles with roads. Those with more detail are inside of one of these.
ROADS_MIN_LEVEL :: 8

Road_Class :: enum u8 {
	Motorway, Trunk, Primary, Secondary, Tertiary, Local, Residential, Service, Track,
	Taxiway, // never in a file: they come from airports, see airports/pavement.odin
}

// The first that isn't in tiles of each level.
@(rodata)
ROADS_UNTIL := [ROADS_LEVEL + 1]Road_Class{8 = .Primary, 9 = .Secondary, 10 = .Local, 11 = .Taxiway}

Road_Surface :: enum u8 { Asphalt, Concrete, Paving, Gravel, Dirt }

Road_Flag :: enum u8 {
	One_Way,
	Backwards,  // one way, but from the last point to the first
	Link,       // goes from one road to another, such as at an exit
	Roundabout,
	Lit,
	Bridge,
	Tunnel,
	Unlit,      // we know that it has no lamps. With neither this nor Lit, nobody mapped it.
}

Road_Kind :: struct #packed {
	class:   Road_Class,
	surface: Road_Surface,
	lanes:   u8, // of both directions together
	width:   u8, // in quarters of a meter
	flags:   bit_set[Road_Flag; u8],
	layer:   i8, // which one is on top where two cross: higher
}

Road :: struct {
	using kind: Road_Kind,
	start:      u32, // m along the road until here, so that dashes continue where another tile or kind of road begins
	points:     []Road_Point,
}

Road_Point :: struct {
	at:       [2]i32, // from the corner of the tile. ROAD_STEPS is the opposite one.
	bend:     i16,    // of the arc that starts here, as `bend` in roads.Knot, in steps of 1 / ROAD_BENDS
	junction: bool,   // Other roads start, end or cross here.
}

// How many meters to the east and north a step along each side of the tile is. Tiles aren't perfect squares, and arcs are only round in meters.
// It's the same for all of the tile, as those with roads are small.
road_axes :: proc(tile: Tile) -> matrix[2, 2]f64 {
	center := tile_location(tile, QUADS / 2)
	axes   := earth.axes(earth.position(center))
	along  :: proc(tile: Tile, axes: earth.Axes, step: [2]f64) -> [2]f64 {
		d := earth.position(tile_location(tile, QUADS / 2 + step)) - earth.position(tile_location(tile, QUADS / 2 - step))
		return {linalg.dot(d, axes.east), linalg.dot(d, axes.north)} / (2 * ROAD_STEPS / QUADS)
	}
	x, y := along(tile, axes, {1, 0}), along(tile, axes, {0, 1})
	return {
		x.x, y.x,
		x.y, y.y,
	}
}

ROAD_STEPS :: 65536 // 7 cm at the most detailed level
ROAD_BENDS :: 32767

@(private) MOST_ROAD_BYTES :: 32_000_000

// Numbers that are close to 0 become short: 7 bits in each byte, and the highest says that there is more.
@(private)
_put_number :: proc(bytes: ^[dynamic]u8, number: int) {
	n := u64(number << 1) ~ u64(number >> 63)
	for n >= 128 {
		append(bytes, u8(n) | 128)
		n >>= 7
	}
	append(bytes, u8(n))
}

@(private)
_take_number :: proc(bytes: ^[]u8) -> (number: int, ok: bool) {
	n: u64
	for shift := uint(0); shift < 42; shift += 7 {
		if len(bytes) == 0 { return }
		b := bytes[0]
		bytes^ = bytes[1:]
		n |= u64(b & 127) << shift
		if b < 128 { return int(n >> 1) ~ -int(n & 1), true }
	}
	return
}

@(require_results)
roads_compress :: proc(roads: []Road, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	context.allocator = context.temp_allocator
	// Numbers of the same type compress better together.
	kinds, places, bends: [dynamic]u8
	last: [2]i32
	count := 0
	for road in roads {
		count += len(road.points)
		kind := transmute([size_of(Road_Kind)]u8)road.kind
		append(&kinds, ..kind[:])
		_put_number(&kinds, int(road.start))
		_put_number(&kinds, len(road.points))
		for p in road.points {
			_put_number(&places, int(p.at.x - last.x))
			_put_number(&places, int(p.at.y - last.y))
			_put_number(&bends, int(p.bend) * 2 + int(p.junction))
			last = p.at
		}
	}
	all: [dynamic]u8
	_put_number(&all, len(roads))
	_put_number(&all, count)
	_put_number(&all, len(kinds))
	_put_number(&all, len(places))
	append(&all, ..kinds[:])
	append(&all, ..places[:])
	append(&all, ..bends[:])

	packed := _compress(all[:], context.temp_allocator) or_return
	compressed = make([]u8, len(packed) + 4, allocator) or_return
	(^u32le)(raw_data(compressed))^ = u32le(len(all))
	copy(compressed[4:], packed)
	return
}

// Other people make these files too, so this doesn't trust any number in them. Free it with `roads_delete`.
@(require_results)
roads_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (roads: []Road, err: Error) {
	if len(compressed) < 4 { return nil, .Corrupt }
	size := int((^u32le)(raw_data(compressed))^)
	if size > MOST_ROAD_BYTES { return nil, .Corrupt }
	bytes := _decompress(compressed[4:], size, context.temp_allocator) or_return

	count       := _take_between(&bytes, 0, size) or_return
	point_count := _take_between(&bytes, 0, size) or_return
	kinds_size  := _take_between(&bytes, 0, size) or_return
	places_size := _take_between(&bytes, 0, size) or_return
	if kinds_size + places_size > len(bytes) { return nil, .Corrupt }

	// The points of all roads are next to each other.
	points := make([]Road_Point, point_count, allocator) or_return
	read, alloc_err := make([]Road, count, allocator)
	if alloc_err == nil { err = _roads_read(bytes[:kinds_size], bytes[kinds_size:][:places_size], bytes[kinds_size + places_size:], points, read) } else { err = alloc_err }
	if err != nil || count == 0 {
		delete(points, allocator)
		delete(read, allocator)
		return nil, err
	}
	return read, nil
}

@(private)
_take_between :: proc(bytes: ^[]u8, low, high: int) -> (number: int, err: Error) {
	ok: bool
	number, ok = _take_number(bytes)
	return number, nil if ok && number >= low && number <= high else .Corrupt
}

@(private)
_roads_read :: proc(kinds, places, bends: []u8, points: []Road_Point, roads: []Road) -> Error {
	kinds, places, bends, points := kinds, places, bends, points
	last: [2]int
	for &road in roads {
		if len(kinds) < size_of(Road_Kind) { return .Corrupt }
		road.kind = (^Road_Kind)(raw_data(kinds))^
		kinds = kinds[size_of(Road_Kind):]
		if road.class >= .Taxiway || road.surface > max(Road_Surface) { return .Corrupt }
		road.start = u32(_take_between(&kinds, 0, 1 << 30) or_return)
		n := _take_between(&kinds, 2, len(points)) or_return
		road.points, points = points[:n], points[n:]
		for &p in road.points {
			// Nothing in our tiles is further away than this, and it can't overflow.
			for axis in 0..<2 { last[axis] += _take_between(&places, -1 << 30, 1 << 30) or_return }
			if max(abs(last.x), abs(last.y)) > 1 << 30 { return .Corrupt }
			bend := _take_between(&bends, -2 * ROAD_BENDS, 2 * ROAD_BENDS + 1) or_return
			p = {{i32(last.x), i32(last.y)}, i16(bend >> 1), bend & 1 != 0}
		}
	}
	return nil if len(points) == 0 else .Corrupt
}

roads_delete :: proc(roads: []Road, allocator := context.allocator) {
	if len(roads) > 0 { free(raw_data(roads[0].points), allocator) }
	delete(roads, allocator)
}

// Not every tile has them. Free them with `roads_delete`.
@(require_results)
region_read_roads :: proc(region: Region, tile: Tile, allocator := context.allocator) -> (roads: []Road, err: Error) {
	compressed := _region_read_layer(region, tile, .Roads) or_return
	return roads_decompress(compressed, allocator)
}
