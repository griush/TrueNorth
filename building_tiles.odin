package fsim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "buildings"
import "roads"
import "terrain"

/*
Turns the buildings of a tile into triangles, on the loader threads. Every building is a box with the shape of its outline. Its walls stand
on the ground, and go a bit into it. Nobody mapped what is on top of them, so we make that up: small houses that are rectangles get a pitched
roof, and large flat ones a small box in the middle, for the stairs and the elevator.

The tile is divided in the same blocks as the ground. In each, large buildings come first, so what is far away only needs the start of the list.
*/
Building_Blocks :: struct {
	covered, buildings, corners, indices, lights: int, // where they are in the bytes that go to the graphics card. `covered` is -1 if it has none.
	count:  int, // of buildings. There can also be only lamps.
	blocks: [4 * QUADRANT_BLOCKS]Building_Block,
}

Building_Block :: struct {
	around: Sphere,
	first:  int,                  // in the indices
	first_light, light_count: int, // Light_Point
	ends:   [BUILDING_SIZES]int,  // of those that have at least `building_size(i)`
}

BUILDING_SIZES :: 24
building_size :: proc(i: int) -> f64 { return 2 * math.pow(1.25, f64(i)) } // m, up to 340

// The last of those sizes that isn't more than this one.
building_size_below :: proc(size: f64) -> int {
	return clamp(int(math.log2(max(size, 1) / 2) / math.log2(f64(1.25))), 0, BUILDING_SIZES - 1)
}

// These must match buildings.slang.
Building_Data :: struct {
	center:      [2]f32, // in quads
	floor, roof: f32,    // m above the sea
	size:        f32,    // m, the higher one of its height and the side of a square that is as large
	color:       u32,    // as in terrain.Building, and then 8 random bits
	use:         u32,    // terrain.Building_Use: 8 bits, and then for hangars what `hangar_doors` returns
}

Building_Corner :: struct {
	from_center: [2]i16, // in steps of BUILDING_STEP quads
	building:    u32, // the highest 12 bits are how much higher the roof is here, in steps of 10 cm
}
BUILDING_STEP :: 1.0 / 256 // the same as the steps in the files

@(private="file") RISE_SHIFT :: 20

// Which places have a building on top, for trees. A bit for each, in rows. As in forest.slang.
COVERED      :: 1024 // per side of the tile: 4.8 m each
COVERED_FREE :: 2.5  // m, around buildings

// `bytes` is nil if there are none.
building_tile_make :: proc(
	tile: terrain.Tile, all: []terrain.Building, header: terrain.Header, heights: ^terrain.Heights, around: ^[4 * QUADRANT_BLOCKS]Sphere,
	lamps: []Block_Light, pavements: []Pavement, allocator := context.allocator,
) -> (bytes: []u8, out: ^Building_Blocks) {
	if len(all) == 0 && len(lamps) == 0 { return }
	context.allocator = context.temp_allocator
	QUADS_PER_STEP :: f64(terrain.QUADS) / terrain.ROAD_STEPS
	axes    := terrain.road_axes(tile) // from steps to meters
	spacing := terrain.level_spacing(tile.level)

	// First, everything that decides where they go in the list.
	Item :: struct { index, block: int, center: [2]f64, size, radius: f64 }
	items := make([dynamic]Item, 0, len(all))
	corner_count, index_count := 0, 0
	for b, i in all {
		outline := make([]buildings.Point, b.ends[0])
		for &p, j in outline { p = linalg.array_cast(b.corners[j], f64) }
		item := Item{index = i, center = buildings.point_inside(outline) * QUADS_PER_STEP}
		item.block = block_at(item.center)
		item.size  = max(math.sqrt(abs(buildings.area(outline) * linalg.determinant(axes))), f64(b.height) / 10)
		for p in outline { item.radius = max(item.radius, linalg.length(axes * (p - item.center / QUADS_PER_STEP))) }
		item.radius += f64(b.height) / 10
		append(&items, item)
		corner_count += len(b.corners)
		index_count  += 9 * len(b.corners) + 6 * len(b.ends) + 30
	}
	slice.sort_by(items[:], proc(a, b: Item) -> bool { return a.block < b.block if a.block != b.block else a.size > b.size if a.size != b.size else a.index < b.index })

	out = new(Building_Blocks, allocator)
	out.count = len(items)
	data    := make([]Building_Data, len(items))
	corners := make([dynamic]Building_Corner, 0, corner_count + 4 * len(items))
	indices := make([dynamic]u32, 0, index_count)
	lights  := make([dynamic]Block_Light)
	append(&lights, ..lamps)
	covered: []u8
	if tile.level == UNIT_LEVEL && len(all) > 0 { covered = make([]u8, COVERED * COVERED / 8) }

	paved: Road_Map // what is around hangars
	for b in all {
		if b.use != .Hangar { continue }
		paved.to_meters = axes * (terrain.ROAD_STEPS / terrain.QUADS)
		pavement_into_tile(pavements, tile, &paved)
		break
	}

	sizes: [BUILDING_SIZES]f64
	for &s, i in sizes { s = building_size(i) }
	block := -1
	for item, i in items {
		for block < item.block {
			block += 1
			out.blocks[block] = {around = around[block], first = len(indices), ends = len(indices)}
		}
		b     := all[item.index]
		here  := &out.blocks[block]
		here.around.radius = max(here.around.radius, around[block].radius + item.radius)

		// The floor is at the lowest place of the ground below it. On a hill, the other side must still come out of the ground.
		low, high := math.inf_f64(1), math.inf_f64(-1)
		first := u32(len(corners))
		for c in b.corners {
			at := linalg.array_cast(c, f64) * QUADS_PER_STEP
			height := terrain.height_in_tile(header, heights, linalg.clamp(at, 0, terrain.QUADS))
			if !math.is_nan(height) { low, high = min(low, height), max(high, height) }
			from := linalg.clamp((at - item.center) / BUILDING_STEP, f64(min(i16)), f64(max(i16)))
			append(&corners, Building_Corner{{i16(math.round(from.x)), i16(math.round(from.y))}, u32(i)})
		}
		if low > high { low, high = 0, 0 }
		LEAST_ABOVE :: 2.5 // m
		random := u32(item.index + 1) * 0x9E3779B1
		data[i] = {
			center = linalg.array_cast(item.center, f32),
			floor  = f32(low - spacing * 0.15),
			roof   = f32(max(low + f64(b.height) / 10, high + LEAST_ABOVE)),
			size   = f32(item.size),
			color  = u32(b.color.r) | u32(b.color.g) << 8 | u32(b.color.b) << 16 | random & 0xFF000000,
			use    = u32(b.use),
		}

		// Two vertices for each corner: one at the floor, and the next one at the roof.
		start := u32(0)
		for end in b.ends {
			for c in start..<end {
				a, n := (first + c) * 2, (first + (c + 1 if c + 1 < end else start)) * 2
				append(&indices, a, n, a + 1, a + 1, n, n + 1)
			}
			start = end
		}
		switch {
		case b.use == .Hangar:
			doors, wall := hangar_doors(b, axes, paved)
			data[i].use |= doors
			if wall >= 0 {
				rise, higher := hangar_roof(&corners, &indices, first, axes, wall, f64(b.height) / 10, random, doors >> 16 & 1 != 0)
				data[i].roof -= rise
				data[i].use  |= u32(clamp(higher / 0.4, 0, 15)) << 28
			} else {
				for c in buildings.triangulate(b.corners, b.ends) { append(&indices, (first + c) * 2 + 1) }
			}
		case building_has_pitch(b, axes, random):
			rise := building_pitch(&corners, &indices, first, axes)
			data[i].roof -= rise // what is known is the height of its top
		case:
			for c in buildings.triangulate(b.corners, b.ends) { append(&indices, (first + c) * 2 + 1) }
			if building_has_stairs(b, item.size) { building_stairs(&corners, &indices, first, i, item.size, axes) }
		}
		for &end, s in here.ends { if s == 0 || item.size >= sizes[s] { end = len(indices) } }

		if covered != nil { building_cover(covered, b, axes) }

		// A tower can be many parts on top of each other. Only the highest one has a light.
		if b.height >= TOWER_HEIGHT * 10 {
			highest := true
			for other in items {
				h := all[other.index].height
				if h < b.height || h == b.height && other.index >= item.index { continue }
				if linalg.length(axes * ((other.center - item.center) / QUADS_PER_STEP)) < 50 { highest = false; break }
			}
			if highest {
				ABOVE :: 7 // m, over the roof and what is on it
				append(&lights, Block_Light{{data[i].center, data[i].roof + ABOVE, u32(Light_Kind.Tower) | random >> 24 << 8}, block})
			}
		}
	}
	for block + 1 < len(out.blocks) {
		block += 1
		out.blocks[block] = {around = around[block], first = len(indices), ends = len(indices)}
	}

	slice.stable_sort_by(lights[:], proc(a, b: Block_Light) -> bool { return a.block < b.block })
	points := make([]Light_Point, len(lights))
	for light, i in lights {
		points[i] = light
		b := &out.blocks[light.block]
		if b.light_count == 0 { b.first_light = i }
		b.light_count += 1
	}

	size := 0
	add  :: proc(size: ^int, bytes: int) -> int { defer size^ += bytes; return size^ }
	out.covered   = add(&size, len(covered)) if covered != nil else -1
	out.buildings = add(&size, slice.size(data))
	out.corners   = add(&size, slice.size(corners[:]))
	out.indices   = add(&size, slice.size(indices[:]))
	out.lights    = add(&size, slice.size(points))
	bytes = make([]u8, mem.align_forward_int(size, 8), allocator) // roads come after it in the same memory, and need that
	copy(bytes, covered)
	copy(bytes[out.buildings:], slice.to_bytes(data))
	copy(bytes[out.corners:],   slice.to_bytes(corners[:]))
	copy(bytes[out.indices:],   slice.to_bytes(indices[:]))
	copy(bytes[out.lights:],    slice.to_bytes(points))
	return
}

@(private="file")
building_cover :: proc(covered: []u8, b: terrain.Building, axes: matrix[2, 2]f64) {
	CELL :: terrain.ROAD_STEPS / COVERED // steps
	outline := b.corners[:b.ends[0]]
	low, high := outline[0], outline[0]
	for c in outline { low, high = linalg.min(low, c), linalg.max(high, c) }
	reach := i32(COVERED_FREE / math.sqrt(abs(linalg.determinant(axes)))) // steps
	from  := linalg.max((low - reach) / CELL, 0)
	to    := linalg.min((high + reach) / CELL, COVERED - 1)
	for y in from.y..=to.y {
		for x in from.x..=to.x {
			at     := (linalg.array_cast([2]i32{x, y}, f64) + 0.5) * CELL
			inside := false
			near   := false
			for c, i in outline {
				p, q := linalg.array_cast(c, f64), linalg.array_cast(outline[(i + 1) % len(outline)], f64)
				if (p.y > at.y) != (q.y > at.y) && at.x < p.x + (q.x - p.x) * (at.y - p.y) / (q.y - p.y) { inside = !inside }
				step  := q - p
				along := clamp(linalg.dot(at - p, step) / max(linalg.dot(step, step), 1), 0, 1)
				near ||= linalg.length(at - p - step * along) < f64(reach) + CELL / 2
			}
			if inside || near { covered[y * COVERED / 8 + x / 8] |= 1 << uint(x % 8) }
		}
	}
}

// Is it about a rectangle, as wide as a normal house?
@(private="file")
building_has_pitch :: proc(b: terrain.Building, axes: matrix[2, 2]f64, random: u32) -> bool {
	if len(b.corners) != 4 || b.height > 110 || random >> 16 & 7 == 0 { return false }
	#partial switch b.use {
	case .Unknown, .House, .Apartments, .Shed, .Church:
	case: return false
	}
	if !building_is_rectangle(b, axes) { return false }
	a := linalg.length(axes * linalg.array_cast(b.corners[1] - b.corners[0], f64))
	c := linalg.length(axes * linalg.array_cast(b.corners[2] - b.corners[1], f64))
	return min(a, c) > 3 && min(a, c) < 14 && max(a, c) < 30
}

@(private="file")
building_is_rectangle :: proc(b: terrain.Building, axes: matrix[2, 2]f64) -> bool {
	if len(b.corners) != 4 { return false }
	for i in 0..<4 {
		s    := axes * linalg.array_cast(b.corners[(i + 1) % 4] - b.corners[i], f64)
		next := axes * linalg.array_cast(b.corners[(i + 2) % 4] - b.corners[(i + 1) % 4], f64)
		if abs(linalg.dot(s, next)) > 0.2 * linalg.length(s) * linalg.length(next) { return false } // not a right angle
	}
	return true
}

/*
Hangars have large doors on the side where planes come from, so towards the closest taxiway or apron. Long and narrow ones are a row of small
hangars, with doors on both sides. The bits are for shaders/buildings.slang:

	8 to 15   the direction out of the wall with doors, in quads of the tile, in 256 steps
	16        on the opposite wall too
	17 to 27  how long that wall is, in steps of 20 cm
	28 to 31  how much higher the doors go than the walls, below an arch, in steps of 40 cm

`wall` is the number of its first corner, or -1 if it isn't a rectangle.
*/
@(private="file")
hangar_doors :: proc(b: terrain.Building, axes: matrix[2, 2]f64, paved: Road_Map) -> (bits: u32, wall: int) {
	outline := b.corners[:b.ends[0]]
	left    := 1.0 if linalg.determinant(axes) > 0 else -1.0 // some tiles are mirrored
	side :: proc(outline: [][2]i32, axes: matrix[2, 2]f64, i: int) -> [2]f64 {
		return axes * linalg.array_cast(outline[(i + 1) % len(outline)] - outline[i], f64)
	}
	longest, shortest := 0.0, math.inf_f64(1)
	for _, i in outline {
		length  := linalg.length(side(outline, axes, i))
		longest  = max(longest, length)
		shortest = min(shortest, length)
	}
	rectangle := building_is_rectangle(b, axes)
	is_row    := rectangle && longest > 2.5 * shortest && shortest < 30
	best := math.inf_f64(1)
	for c, i in outline {
		along  := side(outline, axes, i)
		length := linalg.length(along)
		if length < longest * (0.95 if is_row else 0.55) { continue }
		along  /= length
		outward := [2]f64{along.y, -along.x} * left
		at      := axes * linalg.array_cast(c, f64) + along * length / 2 + outward * 8
		to_apron, to_taxiway := 200.0, 200.0
		for apron in paved.aprons {
			if apron_has(apron, at) { to_apron = 0 }
			for border in apron.borders { to_apron = min(to_apron, roads.arc_distance({border.from, border.to, 0}, at)) }
		}
		for line in paved.lines { for arc in line.arcs { to_taxiway = min(to_taxiway, roads.arc_distance(arc, at)) } }
		// The longest one if everything else is the same.
		score := min(to_apron, to_taxiway) + 0.2 * to_taxiway - 0.05 * length
		if score >= best { continue }
		best = score
		wall = i
		in_quads := linalg.inverse(axes) * outward
		angle    := math.atan2(in_quads.y, in_quads.x)
		bits      = u32(int(math.round(angle / math.TAU * 256)) & 255) << 8 | u32(is_row) << 16 | u32(min(length * 5, 2047)) << 17
	}
	if !rectangle { wall = -1 }
	return
}

/*
Most are either an arch or have two flat sides. The doors are at the end of it, so that they can be higher, except in long hangars. Returns how
high that is above the walls, in meters, and how much higher doors can be.
*/
@(private="file")
hangar_roof :: proc(
	corners: ^[dynamic]Building_Corner, indices: ^[dynamic]u32, first: u32, axes: matrix[2, 2]f64, doors: int, height: f64, random: u32, is_row: bool,
) -> (above, doors_higher: f32) {
	at :: proc(corner: Building_Corner) -> [2]f64 { return linalg.array_cast(corner.from_center, f64) }
	c := (^[4]Building_Corner)(&corners[first])^
	length :: proc(axes: matrix[2, 2]f64, a, b: Building_Corner) -> f64 { return linalg.length(axes * (at(b) - at(a))) * BUILDING_STEP * terrain.ROAD_STEPS / terrain.QUADS }
	// The roof goes up and down along the first wall and the third one.
	turn  := doors
	width := length(axes, c[turn], c[(turn + 1) % 4])
	other := length(axes, c[(turn + 1) % 4], c[(turn + 2) % 4])
	if width > 1.6 * other { turn, width = (turn + 1) % 4, other }
	is_arch := !is_row && width > 14 && width < 75 && random >> 12 & 3 != 0
	rise    := min(width * (0.24 if is_arch else 0.1), height * (0.45 if is_arch else 0.3))
	parts   := 12 if is_arch else 2

	n: [4]u32
	for &v, i in n { v = (u32(turn) + u32(i)) % 4 }
	points := u32(len(corners))
	for i in 1..<parts {
		t := f64(i) / f64(parts)
		// An arch is a part of a circle. This is how high it is, compared to its middle.
		high := 1 - abs(2 * t - 1)
		if is_arch {
			radius := (width * width / 4 + rise * rise) / (2 * rise)
			x      := (t - 0.5) * width
			high    = (math.sqrt(radius * radius - x * x) - radius + rise) / rise
		}
		for side in 0..<2 {
			a, b := at(c[n[0 if side == 0 else 3]]), at(c[n[1 if side == 0 else 2]])
			place := math.lerp(a, b, t)
			append(corners, Building_Corner{{i16(math.round(place.x)), i16(math.round(place.y))}, c[0].building | u32(math.round(rise * high * 10)) << RISE_SHIFT})
		}
	}
	// The top of the wall, or of the roof, after this many parts.
	top :: proc(n: [4]u32, first, points: u32, parts, i, side: int) -> u32 {
		if i == 0 { return (first + n[0 if side == 0 else 3]) * 2 + 1 }
		if i == parts { return (first + n[1 if side == 0 else 2]) * 2 + 1 }
		return (points + u32(i - 1) * 2 + u32(side)) * 2 + 1
	}
	for i in 0..<parts {
		a, b := top(n, first, points, parts, i, 0), top(n, first, points, parts, i + 1, 0)
		d, e := top(n, first, points, parts, i, 1), top(n, first, points, parts, i + 1, 1)
		append(indices, a, b, e, a, e, d)
		if i == 0 { continue }
		// The walls below it, at both ends.
		start, end := top(n, first, points, parts, 0, 0), top(n, first, points, parts, 0, 1)
		append(indices, start, b, a, end, d, e)
	}
	return f32(math.round(rise * 10) / 10), f32(rise * 0.24) if turn == doors else 0
}

// Two sides that go up to a line in the middle, over the longest direction. Returns how high that is above the walls, in meters.
@(private="file")
building_pitch :: proc(corners: ^[dynamic]Building_Corner, indices: ^[dynamic]u32, first: u32, axes: matrix[2, 2]f64) -> f32 {
	at :: proc(corner: Building_Corner) -> [2]f64 { return linalg.array_cast(corner.from_center, f64) }
	c := (^[4]Building_Corner)(&corners[first])^
	// Turn it, so that the first wall is a short one.
	turn := u32(0)
	if linalg.length(axes * (at(c[1]) - at(c[0]))) > linalg.length(axes * (at(c[2]) - at(c[1]))) { turn = 1 }
	n: [4]u32
	for &v, i in n { v = (turn + u32(i)) % 4 }
	rise := min(linalg.length(axes * (at(c[n[1]]) - at(c[n[0]]))) * 0.25, 3) // half as much as half of its width: 27 degrees
	tenths := u32(rise * 10)
	for side in 0..<2 {
		middle := (at(c[n[side * 2]]) + at(c[n[side * 2 + 1]])) / 2
		append(corners, Building_Corner{{i16(middle.x), i16(middle.y)}, c[0].building | tenths << RISE_SHIFT})
	}
	v: [6]u32 // the walls, and then the ends of the ridge
	for i in 0..<4 { v[i] = (first + n[i]) * 2 + 1 }
	v[4], v[5] = (first + 4) * 2 + 1, (first + 5) * 2 + 1
	append(indices, v[0], v[1], v[4], v[2], v[3], v[5]) // the walls below it, on the short sides
	append(indices, v[1], v[2], v[5], v[1], v[5], v[4])
	append(indices, v[3], v[0], v[4], v[3], v[4], v[5])
	return f32(tenths) / 10
}

@(private="file")
building_has_stairs :: proc(b: terrain.Building, size: f64) -> bool {
	#partial switch b.use {
	case .Unknown, .Apartments, .Office, .Public, .Shop: return b.height >= 90 && size > 13 && len(b.ends) == 1
	}
	return false
}

// In the same direction as the longest wall.
@(private="file")
building_stairs :: proc(corners: ^[dynamic]Building_Corner, indices: ^[dynamic]u32, outline: u32, building: int, size: f64, axes: matrix[2, 2]f64) {
	first := u32(len(corners))
	along: [2]f64
	for i in outline..<first {
		next := i + 1 if i + 1 < first else outline
		wall := axes * linalg.array_cast([2]i32{i32(corners[next].from_center.x), i32(corners[next].from_center.y)} - [2]i32{i32(corners[i].from_center.x), i32(corners[i].from_center.y)}, f64)
		if linalg.length(wall) > linalg.length(along) { along = wall }
	}
	if along == 0 { return }
	along   = linalg.normalize(along)
	across := [2]f64{-along.y, along.x}
	half   := clamp(size * 0.12, 1.8, 6)
	back   := linalg.inverse(axes)
	tenths := u32(clamp(half * 12, 25, 60))
	for sign in ([4][2]f64{{-1, -0.7}, {1, -0.7}, {1, 0.7}, {-1, 0.7}}) {
		at := back * ((along * sign.x + across * sign.y) * half)
		append(corners, Building_Corner{{i16(at.x), i16(at.y)}, u32(building) | tenths << RISE_SHIFT})
	}
	for i in u32(0)..<4 {
		a, n := (first + i) * 2, (first + (i + 1) % 4) * 2
		append(indices, a, n, a + 1, a + 1, n, n + 1)
	}
	append(indices, first * 2 + 1, first * 2 + 3, first * 2 + 5, first * 2 + 1, first * 2 + 5, first * 2 + 7)
}
