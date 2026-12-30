package terrain

/*
Surface parking lots: polygons with rows of parking spaces. Also sports pitches, without rows. Each tile contains all lots that intersect it, as a whole. Coarser tiles only contain large
lots, without rows.
*/
Parking_Lot :: struct {
	surface: Road_Surface,
	rings:   [][][2]i32, // relative to the tile origin, with ROAD_STEPS as the tile size. The outer ring, followed by holes.
	rows:    []Parking_Row,
}

// Adjacent spaces, which divide a parallelogram evenly.
Parking_Row :: struct {
	at:    [2]i32, // corner
	along: [2]i32, // the whole row
	depth: [2]i32, // from the aisle to the back
	count: u16,
	use:   Parking_Use,
}

Parking_Use :: enum u8 { Any, Disabled }

// Minimum area of the lots at each level, in m².
@(rodata)
PARKING_FROM := [ROADS_LEVEL + 1]f64{8 = 12_000, 9 = 3_000}

@(private) MOST_SPACES :: 10_000 // per row

@(require_results)
parking_compress :: proc(lots: []Parking_Lot, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	context.allocator = context.temp_allocator
	all: [dynamic]u8
	last: [2]i32
	put :: proc(all: ^[dynamic]u8, v: [2]i32) { _put_number(all, int(v.x)); _put_number(all, int(v.y)) }

	rings, points, rows := 0, 0, 0
	for lot in lots {
		rings += len(lot.rings)
		rows  += len(lot.rows)
		for ring in lot.rings { points += len(ring) }
	}
	for n in ([]int{len(lots), rings, points, rows}) { _put_number(&all, n) }
	for lot in lots {
		_put_number(&all, int(lot.surface))
		_put_number(&all, len(lot.rings))
		_put_number(&all, len(lot.rows))
		for ring in lot.rings {
			_put_number(&all, len(ring))
			for p in ring { put(&all, p - last); last = p }
		}
		for row in lot.rows {
			put(&all, row.at - last)
			put(&all, row.along)
			put(&all, row.depth)
			_put_number(&all, int(row.count))
			_put_number(&all, int(row.use))
			last = row.at
		}
	}
	packed := _compress(all[:], context.temp_allocator) or_return
	compressed = make([]u8, len(packed) + 4, allocator) or_return
	(^u32le)(raw_data(compressed))^ = u32le(len(all))
	copy(compressed[4:], packed)
	return
}

// Untrusted input: all values are validated. Free the result with `parking_delete`.
@(require_results)
parking_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (lots: []Parking_Lot, err: Error) {
	if len(compressed) < 4 { return nil, .Corrupt }
	size := int((^u32le)(raw_data(compressed))^)
	if size > MOST_ROAD_BYTES { return nil, .Corrupt }
	bytes := _decompress(compressed[4:], size, context.temp_allocator) or_return

	counts: [4]int
	for &n in counts { n = _take_between(&bytes, 0, size) or_return }
	if counts[0] == 0 { return nil, nil if counts == {} else .Corrupt }
	if counts[1] < counts[0] { return nil, .Corrupt }

	// The rings, points and rows of all lots share one allocation each.
	rings  := make([][][2]i32,   counts[1], allocator) or_return
	points := make([][2]i32,     counts[2], allocator) or_return
	rows   := make([]Parking_Row, counts[3], allocator) or_return
	lots    = make([]Parking_Lot, counts[0], allocator) or_return
	if err = _parking_read(&bytes, lots, rings, points, rows); err != nil {
		delete(rings, allocator); delete(points, allocator); delete(rows, allocator); delete(lots, allocator)
		return nil, err
	}
	return
}

@(private)
_parking_read :: proc(bytes: ^[]u8, lots: []Parking_Lot, rings: [][][2]i32, points: [][2]i32, rows: []Parking_Row) -> Error {
	rings, points, rows := rings, points, rows
	FURTHEST :: 1 << 28 // prevents overflow
	last: [2]int
	take :: proc(bytes: ^[]u8, from: [2]int) -> (v: [2]i32, err: Error) {
		for &axis, i in v {
			step := _take_between(bytes, -1 << 30, 1 << 30) or_return
			if abs(from[i] + step) > FURTHEST { return {}, .Corrupt }
			axis = i32(from[i] + step)
		}
		return
	}
	for &lot in lots {
		lot.surface = Road_Surface(_take_between(bytes, 0, int(max(Road_Surface))) or_return)
		ring_count := _take_between(bytes, 1, len(rings)) or_return
		row_count  := _take_between(bytes, 0, len(rows)) or_return
		lot.rings, rings = rings[:ring_count], rings[ring_count:]
		lot.rows,  rows  = rows[:row_count], rows[row_count:]
		for &ring in lot.rings {
			count := _take_between(bytes, 3, len(points)) or_return
			ring, points = points[:count], points[count:]
			for &p in ring { p = take(bytes, last) or_return; last = {int(p.x), int(p.y)} }
		}
		for &row in lot.rows {
			row.at    = take(bytes, last) or_return
			row.along = take(bytes, 0) or_return
			row.depth = take(bytes, 0) or_return
			row.count = u16(_take_between(bytes, 1, MOST_SPACES) or_return)
			row.use   = Parking_Use(_take_between(bytes, 0, int(max(Parking_Use))) or_return)
			last = {int(row.at.x), int(row.at.y)}
		}
	}
	return nil if len(rings) == 0 && len(points) == 0 && len(rows) == 0 && len(bytes) == 0 else .Corrupt
}

parking_delete :: proc(lots: []Parking_Lot, allocator := context.allocator) {
	if len(lots) == 0 { return }
	free(raw_data(lots[0].rings[0]), allocator)
	free(raw_data(lots[0].rings), allocator)
	free(raw_data(lots[0].rows), allocator)
	delete(lots, allocator)
}

// Optional layer. Free the result with `parking_delete`.
@(require_results)
region_read_parking :: proc(region: Region, tile: Tile, allocator := context.allocator) -> (lots: []Parking_Lot, err: Error) {
	compressed := _region_read_layer(region, tile, .Parking) or_return
	return parking_decompress(compressed, allocator)
}
