package generator

import "../buildings"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

/*
Surface parking lots from OpenStreetMap. Mapped data always takes precedence, and only what is missing is made up:

1. Mapped spaces (amenity=parking_space) are used as they are. Without a capacity tag on the lot, they are considered complete.
2. Remaining spaces are placed in rows on both sides of the mapped aisles.
3. Lots without aisles, or where rows along them don't reach the tagged capacity, get rows with aisles in between, in the direction and position that
   fit the most. Narrow lots have a single row, accessed from the road.

The space size varies within the usual range to reach the tagged capacity, and excess spaces are removed. Without a tag, the lot is filled.

Garages, rooftops and carports are excluded, as well as grass, which is indistinguishable from the ground.
*/
Parking :: map[terrain.Tile][dynamic]terrain.Parking_Lot

Parking_Tags :: struct {
	type:        enum { Lot, Space, Inside }, // Inside is a garage, to exclude its spaces
	surface:     terrain.Road_Surface,
	has_surface: bool,
	orientation: Orientation,
	use:         terrain.Parking_Use, // of spaces
	capacity:    i32, // -1 if not tagged, as for the next one
	disabled:    i32,
}

Orientation :: enum u8 { Unknown, Perpendicular, Diagonal, Parallel }

parking_tags :: proc(tags: []Osm_Tag) -> (info: Parking_Tags, wanted: bool) {
	info.capacity, info.disabled = -1, -1
	is_grass: bool
	for tag in tags {
		value := tag.value
		switch tag.key {
		case "amenity":
			switch value {
			case "parking":       wanted = true
			case "parking_space": wanted = true; info.type = .Space if info.type == .Lot else info.type
			case:                 return {}, false
			}
		case "type": if value == "site" { return {}, false } // its members are mapped individually
		case "parking":
			switch value {
			case "underground", "multi-storey", "rooftop", "carports", "sheds", "garage", "garages", "garage_boxes", "no": info.type = .Inside
			}
		case "building", "indoor", "covered":                 if value != "no" { info.type = .Inside }
		case "location":                                      if value == "underground" || value == "indoor" || value == "roof" { info.type = .Inside }
		case "level":                                         if value != "0" { info.type = .Inside }
		case "layer":                                         if strings.has_prefix(value, "-") { info.type = .Inside }
		case "surface":           info.surface, info.has_surface, is_grass = road_surface(value), true, value == "grass"
		case "capacity":          info.capacity = parking_count(value)
		case "capacity:disabled": info.disabled = 0 if value == "no" else parking_count(value)
		case "parking_space":     if value == "disabled" { info.use = .Disabled }
		case "disabled":          if value == "designated" || value == "yes" { info.use = .Disabled }
		case "orientation":
			switch value {
			case "perpendicular": info.orientation = .Perpendicular
			case "diagonal":      info.orientation = .Diagonal
			case "parallel":      info.orientation = .Parallel
			}
		}
	}
	if !wanted || is_grass && info.type != .Inside { return {}, false }
	return info, true
}

@(private="file")
parking_count :: proc(value: string) -> i32 {
	number, ok := strconv.parse_int(strings.trim_space(value), 10)
	return i32(number) if ok && number >= 0 && number < 100_000 else -1
}

// ---- Layout, in meters relative to the lot

@(private) Point :: buildings.Point

@(private)
Line :: struct {
	from, to: Point,
	half:     f64, // width to keep clear
}

@(private)
Lot :: struct {
	id:      i64,
	tags:    Parking_Tags,
	origin:  Point, // projected, see `to_map`
	scale:   f64,   // projected units per meter
	rings:   [][]Point,
	low, high: Point,
	size:    f64, // m²
	ways:    [dynamic]int,
	aisles:  [dynamic][]Point,
	streets: [dynamic]Line,    // other roads
	walls:   [dynamic][]Point, // footprints of buildings
	spaces:  [dynamic]Row,     // mapped
	rows:    [dynamic]Row,     // all of them
	accuracy: Accuracy,
}

// How far the surroundings are trusted. Reduced for lots where the tagged capacity doesn't fit, as widths and outlines are often inaccurate.
@(private)
Accuracy :: enum { Full, Lot_Only, Rough }

@(private)
Row :: struct {
	at, along, depth: Point, // see terrain.Parking_Row
	count: int,
	use:   terrain.Parking_Use,
}

// Dimensions of a space.
@(private="file")
Space :: struct {
	pitch: f64, // m along the row
	depth: Point, // along the row, and across
}

@(private="file") USUAL_WIDTH :: 2.5
@(private="file") WIDEST      :: 3.0
@(private="file") NARROWEST   :: 2.2
@(private="file") LENGTH      :: 5.0
@(private="file") SHORTEST    :: 4.5
@(private="file") CAR_WIDTH   :: 2.2 // of spaces parallel to the road, which have a length of 5.5 m
@(private="file") AISLE       :: 5.0 // m, clear width in front of a row
@(private="file") MARGIN      :: 0.2 // m, tolerance for overlaps
@(private="file") OVERHANG    :: 0.7 // m, tolerance with Accuracy.Rough
@(private="file") NARROW      :: LENGTH + AISLE - 0.5 // m. Lots below this width have no aisle.
@(private="file") PER_DISABLED :: 40 // one accessible space per 40, the legal minimum in Spain

@(private="file")
space_of :: proc(orientation: Orientation, width, length: f64) -> Space {
	switch orientation {
	case .Parallel: return {length + 0.5, {0, min(width, CAR_WIDTH)}}
	case .Diagonal:
		ANGLE :: 60 * math.RAD_PER_DEG
		return {width / math.sin(f64(ANGLE)), {length * math.cos(f64(ANGLE)), length * math.sin(f64(ANGLE))}}
	case .Unknown, .Perpendicular:
	}
	return {width, {0, length}}
}

// Position in units of both edges of a parallelogram.
@(private="file")
to_unit :: proc(row: Row) -> matrix[2, 2]f64 {
	return linalg.inverse(matrix[2, 2]f64{row.along.x, row.depth.x, row.along.y, row.depth.y})
}

// Whether a segment intersects the inside of the parallelogram, reduced by `margin` in its units.
@(private="file")
segment_hits :: proc(unit: matrix[2, 2]f64, at, from, to: Point, margin: [2]f64) -> bool {
	a, b := unit * (from - at), unit * (to - at)
	low, high := 0.0, 1.0
	for axis in 0..<2 {
		step := b[axis] - a[axis]
		if abs(step) < 1e-9 {
			if a[axis] <= margin[axis] || a[axis] >= 1 - margin[axis] { return false }
			continue
		}
		t0, t1 := (margin[axis] - a[axis]) / step, (1 - margin[axis] - a[axis]) / step
		low, high = max(low, min(t0, t1)), min(high, max(t0, t1))
	}
	return low < high
}

@(private="file")
corners_of :: proc(row: Row) -> [4]Point { return {row.at, row.at + row.along, row.at + row.along + row.depth, row.at + row.depth} }

@(private="file")
overlap :: proc(a, b: Row, margin: f64) -> bool {
	for pair in ([2][2]Row{{a, b}, {b, a}}) {
		unit := to_unit(pair[0])
		low, high: Point = math.inf_f64(1), math.inf_f64(-1)
		for c in corners_of(pair[1]) {
			p := unit * (c - pair[0].at)
			low, high = linalg.min(low, p), linalg.max(high, p)
		}
		around := [2]f64{margin / max(linalg.length(pair[0].along), 0.1), margin / max(linalg.length(pair[0].depth), 0.1)}
		if low.x >= 1 - around.x || low.y >= 1 - around.y || high.x <= around.x || high.y <= around.y { return false }
	}
	return true
}

@(private="file")
to_line :: proc(l: Line, p: Point) -> f64 {
	step := l.to - l.from
	return linalg.distance(p, l.from + step * clamp(linalg.dot(p - l.from, step) / max(linalg.dot(step, step), 1e-9), 0, 1))
}

// Whether a rectangle is inside the lot and free of buildings, streets and spaces. Aisles are only an obstacle for spaces.
@(private="file")
is_free :: proc(lot: ^Lot, row: Row, rows: []Row, for_space: bool) -> bool {
	unit   := to_unit(row)
	middle := row.at + (row.along + row.depth) / 2
	// Most obstacles are far away, so the distance to a circle around the rectangle is tested first.
	circle :: proc(row: Row) -> f64 { return (linalg.length(row.along) + linalg.length(row.depth)) / 2 }
	radius := circle(row)
	hits :: proc(row: Row, unit: matrix[2, 2]f64, middle: Point, radius: f64, ring: []Point, margin: [2]f64) -> bool {
		for p, i in ring {
			q := ring[(i + 1) % len(ring)]
			if to_line({p, q, 0}, middle) < radius && segment_hits(unit, row.at, p, q, margin) { return true }
		}
		return false
	}
	within := OVERHANG if lot.accuracy == .Rough else MARGIN
	margin := linalg.min([2]f64{within / linalg.length(row.along), within / linalg.length(row.depth)}, 0.45)
	for ring, r in lot.rings {
		if buildings.inside(ring, middle) != (r == 0) || hits(row, unit, middle, radius, ring, margin) { return false }
	}
	near :: proc(row: Row, unit: matrix[2, 2]f64, middle: Point, radius: f64, margin: [2]f64, line: Line) -> bool {
		if to_line(line, middle) > radius + line.half { return false }
		if segment_hits(unit, row.at, line.from, line.to, margin) { return true }
		for c in corners_of(row) { if to_line(line, c) < line.half - MARGIN { return true } }
		return false
	}
	margin = {MARGIN / linalg.length(row.along), MARGIN / linalg.length(row.depth)}
	if lot.accuracy == .Full {
		for wall in lot.walls {
			if buildings.inside(wall, middle) || hits(row, unit, middle, radius, wall, margin) { return false }
		}
		for street in lot.streets { if near(row, unit, middle, radius, margin, street) { return false } }
	}
	if for_space {
		half := AISLE / 2 if lot.accuracy != .Rough else 1.5
		for aisle in lot.aisles {
			for p, i in aisle[:len(aisle) - 1] { if near(row, unit, middle, radius, margin, {p, aisle[i + 1], half}) { return false } }
		}
	}
	for other in rows {
		if linalg.distance(middle, other.at + (other.along + other.depth) / 2) < radius + circle(other) && overlap(row, other, MARGIN) { return false }
	}
	return true
}

/*
Adds all spaces that fit on the line from `from` to `to`, on its left side. With `access`, they also require a free aisle on its right side. After an
obstacle, the row continues at a multiple of `step`.
*/
@(private="file")
fill_line :: proc(lot: ^Lot, rows: ^[dynamic]Row, from, to: Point, space: Space, access: bool, least: int, step: f64) -> (added: int) {
	length := linalg.distance(from, to)
	if length < space.pitch { return }
	along   := (to - from) / length
	left    := Point{-along.y, along.x}
	depth   := along * space.depth.x + left * space.depth.y
	before  := len(rows)
	current: Row
	finish :: proc(rows: ^[dynamic]Row, row: ^Row, least: int, added: ^int) {
		if row.count >= least { append(rows, row^); added^ += row.count }
		row^ = {}
	}
	for t := 0.0; t + space.pitch <= length + MARGIN; {
		one := Row{from + along * t, along * space.pitch, depth, 1, .Any}
		ok  := is_free(lot, one, rows[:before], true)
		if ok && access { ok = is_free(lot, {one.at, one.along, -left * AISLE, 1, .Any}, rows[:before], false) }
		if !ok {
			finish(rows, &current, least, &added)
			t += step
			continue
		}
		if current.count == 0 { current = one } else { current.along += one.along; current.count += 1 }
		t += space.pitch
	}
	finish(rows, &current, least, &added)
	return
}

@(private)
total :: proc(rows: []Row) -> (count: int) { for r in rows { count += r.count }; return }

// Rows on both sides of the mapped aisles.
@(private="file")
fill_aisles :: proc(lot: ^Lot, space: Space) -> [dynamic]Row {
	rows := make([dynamic]Row, context.temp_allocator)
	append(&rows, ..lot.spaces[:])
	lines := make([dynamic]Line, context.temp_allocator)
	for aisle in lot.aisles { for p, i in aisle[:len(aisle) - 1] { append(&lines, Line{p, aisle[i + 1], 0}, Line{aisle[i + 1], p, 0}) } }
	slice.stable_sort_by(lines[:], proc(a, b: Line) -> bool { return linalg.distance(a.from, a.to) > linalg.distance(b.from, b.to) + 0.01 })
	for line in lines {
		// Rows are directly on the aisle, or against the boundary if that is close behind.
		STEP  :: 0.25
		STEPS :: 10
		left   := linalg.normalize0(line.to - line.from).yx * {-1, 1}
		count  := len(rows)
		counts: [STEPS + 1]int
		for &n, i in counts {
			out := left * (AISLE / 2 + f64(i) * STEP)
			n    = fill_line(lot, &rows, line.from + out, line.to + out, space, false, 2, space.pitch / 5)
			resize(&rows, count)
		}
		best := 0
		for n, i in counts { if n > counts[best] || n == counts[best] && counts[STEPS] < n { best = i } }
		out := left * (AISLE / 2 + f64(best) * STEP)
		fill_line(lot, &rows, line.from + out, line.to + out, space, false, 2, space.pitch / 5)
	}
	return rows
}

// Rows with aisles in between, in the free part of the lot.
@(private="file")
fill_open :: proc(lot: ^Lot, before: []Row, space: Space) -> [dynamic]Row {
	best  := make([dynamic]Row, context.temp_allocator)
	most  := -1
	ring  := lot.rings[0]
	edge: Point
	for p, i in ring { if step := ring[(i + 1) % len(ring)] - p; linalg.length(step) > linalg.length(edge) { edge = step } }
	along := linalg.normalize0(edge)
	for turned in 0..<2 {
		if turned == 1 { along = {-along.y, along.x} }
		across := Point{-along.y, along.x}
		low, high: Point = math.inf_f64(1), math.inf_f64(-1)
		for p in ring {
			at := Point{linalg.dot(p, along), linalg.dot(p, across)}
			low, high = linalg.min(low, at), linalg.max(high, at)
		}
		deep   := space.depth.y
		module := 2 * deep + AISLE
		for phase := 0.0; phase < module; phase += 0.5 {
			rows := make([dynamic]Row, context.temp_allocator)
			append(&rows, ..before)
			place :: proc(along, across: Point, x, y: f64) -> Point { return along * x + across * y }
			// Position of the aisle of each module, with a row on either side.
			for y := low.y + deep - phase; y < high.y; y += module {
				for side in 0..<2 {
					from, to := place(along, across, high.x, y), place(along, across, low.x, y) // the row is below the aisle
					edge_y   := y - deep
					if side == 1 {
						from, to = place(along, across, low.x, y + AISLE), place(along, across, high.x, y + AISLE)
						edge_y   = y + AISLE + deep
					}
					first       := len(rows)
					is_interior := edge_y > low.y + 1.5 && edge_y < high.y - 1.5
					if is_interior && side == 0 { from = place(along, across, low.x + math.floor((high.x - low.x) / space.pitch) * space.pitch, y) } // aligned with the row behind
					fill_line(lot, &rows, from, to, space, true, 1, space.pitch if is_interior else space.pitch / 5)
					// Connects the aisles at both ends of interior rows.
					if !is_interior { continue }
					ends := int(math.ceil(AISLE / space.pitch))
					for i := first; i < len(rows); {
						row := &rows[i]
						if row.count <= 2 * ends + 1 { i += 1; continue }
						one := row.along / f64(row.count)
						row.at    += one * f64(ends)
						row.count -= 2 * ends
						row.along  = one * f64(row.count)
						i += 1
					}
				}
			}
			if n := total(rows[:]); n > most { best, most = rows, n }
		}
	}
	return best
}

// A single row along the boundary, longest edges first. For narrow and curved lots at a road.
@(private="file")
fill_edges :: proc(lot: ^Lot, before: []Row, space: Space) -> [dynamic]Row {
	rows := make([dynamic]Row, context.temp_allocator)
	append(&rows, ..before)
	ring  := buildings.simplify(lot.rings[0], 0.4, context.temp_allocator)
	left  := buildings.area(ring) > 0
	lines := make([dynamic]Line, context.temp_allocator)
	for p, i in ring {
		q := ring[(i + 1) % len(ring)]
		append(&lines, Line{p, q, 0} if left else Line{q, p, 0})
	}
	slice.stable_sort_by(lines[:], proc(a, b: Line) -> bool { return linalg.distance(a.from, a.to) > linalg.distance(b.from, b.to) + 0.01 })
	for line in lines { fill_line(lot, &rows, line.from, line.to, space, false, 1, space.pitch / 5) }
	return rows
}

@(private)
lay_out :: proc(lot: ^Lot) {
	append(&lot.rows, ..lot.spaces[:])
	mapped := total(lot.spaces[:])
	target := int(lot.tags.capacity) - mapped if lot.tags.capacity >= 0 else -1
	if target == 0 || target < 0 && (mapped > 0 || lot.tags.capacity >= 0) { return }

	around: f64
	for p, i in lot.rings[0] { around += linalg.distance(p, lot.rings[0][(i + 1) % len(lot.rings[0])]) }
	wide      := 2 * lot.size / around // of a long rectangle
	wide      += 2 * wide * wide / around // first-order correction for the ends
	is_narrow := wide < NARROW && len(lot.aisles) == 0

	orientations: []Orientation = {lot.tags.orientation}
	if lot.tags.orientation == .Unknown {
		if !is_narrow { orientations = {.Perpendicular} }
		else if target > 0 { orientations = {.Perpendicular, .Parallel} }
		else { orientations = {.Perpendicular if wide > 3.8 else .Parallel} }
	}

	best: [dynamic]Row
	best_score := max(int)
	for accuracy in Accuracy {
		// Only if nothing else reaches the capacity, or fits at all.
		if accuracy > .Full && (best_score < 1000 if target > 0 else best_score < 0) { break }
		lot.accuracy = accuracy
		for orientation in orientations {
			// Without a tagged capacity, the usual size. Otherwise the widest that is sufficient.
			for width := WIDEST if target > 0 else USUAL_WIDTH; width >= (NARROWEST if target > 0 else USUAL_WIDTH) - 0.01; width -= 0.1 {
				length := LENGTH if width > NARROWEST + 0.15 else SHORTEST
				if is_narrow && orientation != .Parallel { length = clamp(wide - 0.3, 3.8, LENGTH) }
				space := space_of(orientation, clamp(wide - 0.3, 1.8, width) if is_narrow && orientation == .Parallel else width, length)
				rows: [dynamic]Row
				if is_narrow { rows = fill_edges(lot, lot.spaces[:], space) } else {
					if len(lot.aisles) > 0 { rows = fill_aisles(lot, space) } else { rows = make([dynamic]Row, context.temp_allocator); append(&rows, ..lot.spaces[:]) }
					if len(lot.aisles) == 0 || total(rows[:]) - mapped < target { rows = fill_open(lot, rows[:], space) }
					if accuracy == .Rough && total(rows[:]) - mapped < target { rows = fill_edges(lot, rows[:], space) }
				}
				// Too few is worse than too many, which can be removed.
				count := total(rows[:]) - mapped
				score := -count if target < 0 else (target - count) * 1000 if count < target else count - target
				if score < best_score { best, best_score = rows, score }
				if target > 0 && count >= target { break }
			}
		}
	}
	made := make([dynamic]Row, context.temp_allocator)
	if len(best) > len(lot.spaces) { append(&made, ..best[len(lot.spaces):]) }

	// Removes the excess, starting with the shortest rows.
	slice.stable_sort_by(made[:], proc(a, b: Row) -> bool { return a.count > b.count })
	for excess := total(made[:]) - target if target >= 0 else 0; excess > 0 && len(made) > 0; {
		row  := &made[len(made) - 1]
		some := min(excess, row.count)
		row.along *= f64(row.count - some) / f64(row.count)
		row.count -= some
		excess    -= some
		if row.count == 0 { pop(&made) }
	}

	// Accessible spaces, at the start of the longest row.
	disabled := int(lot.tags.disabled) if lot.tags.disabled >= 0 else (total(made[:]) + mapped) / PER_DISABLED
	for s in lot.spaces { if s.use == .Disabled { disabled -= s.count } }
	if disabled > 0 && len(made) > 0 {
		row  := made[0]
		some := min(disabled, row.count)
		one  := row.along / f64(row.count)
		made[0].count = some
		made[0].along = one * f64(some)
		made[0].use   = .Disabled
		if some < row.count { append(&made, Row{row.at + made[0].along, one * f64(row.count - some), row.depth, row.count - some, .Any}) }
	}
	append(&lot.rows, ..made[:])
}

// A mapped space, or several side by side.
@(private)
row_of_space :: proc(outline: []Point, tags: Parking_Tags) -> Row {
	count := clamp(int(tags.capacity), 1, 1000)
	ring  := buildings.simplify(outline, 0.15, context.temp_allocator)
	sides: [2]Point // edges from the first corner
	at: Point
	if len(ring) == 4 {
		at    = ring[0]
		sides = {ring[1] - ring[0], ring[3] - ring[0]}
	} else {
		longest: Point
		for p, i in ring { if step := ring[(i + 1) % len(ring)] - p; linalg.length(step) > linalg.length(longest) { longest = step } }
		along  := linalg.normalize0(longest)
		across := Point{-along.y, along.x}
		low, high: Point = math.inf_f64(1), math.inf_f64(-1)
		for p in ring {
			q := Point{linalg.dot(p, along), linalg.dot(p, across)}
			low, high = linalg.min(low, q), linalg.max(high, q)
		}
		at    = along * low.x + across * low.y
		sides = {along * (high.x - low.x), across * (high.y - low.y)}
	}
	wrong :: proc(side: Point, count: int) -> f64 { return abs(linalg.length(side) / f64(count) - USUAL_WIDTH) }
	if wrong(sides[1], count) < wrong(sides[0], count) { sides = sides.yx }
	use := tags.use
	if tags.disabled > 0 { use = .Disabled }
	return {at, sides[0], sides[1], count, use}
}

// Douglas-Peucker for a polyline.
@(private="file")
simplify_line :: proc(points: []Point, tolerance: f64, out: ^[dynamic]Point) { // without the last point
	worst, index := tolerance, 0
	for p, i in points { if away := to_line({points[0], points[len(points) - 1], 0}, p); away > worst { worst, index = away, i } }
	if index == 0 { append(out, points[0]); return }
	simplify_line(points[:index + 1], tolerance, out)
	simplify_line(points[index:], tolerance, out)
}

// ---- Loading

parking_load :: proc(area: terrain.Area, files: []Osm_File, roads: Road_Ways, outlines: []Outline, pitches: []Pitch, max_level: u8) -> (parking: Parking, ok: bool) {
	rings: [dynamic]Osm_Ring(Parking_Tags)
	for &file in files { osm_rings(&file, &rings, parking_tags, only_near = true) or_return }
	slice.sort_by(rings[:], proc(a, b: Osm_Ring(Parking_Tags)) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	unique := slice.unique_proc(rings[:], proc(a, b: Osm_Ring(Parking_Tags)) -> bool { return a.id == b.id && a.order == b.order })

	lots: [dynamic]Lot
	SQUARE :: 300.0 // projected units
	squares: map[[2]int][dynamic]int // lots by position
	inside: map[[2]int][dynamic]int  // garages, as indices into `unique`
	defer { delete(squares); delete(inside) }
	square_range :: proc(low, high: Point) -> (from, to: [2]int) {
		return linalg.array_cast(linalg.floor(low / SQUARE), int), linalg.array_cast(linalg.floor(high / SQUARE), int)
	}
	put :: proc(squares: ^map[[2]int][dynamic]int, points: []Point, index: int) {
		from, to := square_range(buildings.bounds(points))
		for y in from.y..=to.y {
			for x in from.x..=to.x {
				if ([2]int{x, y}) not_in squares { squares[{x, y}] = {} }
				append(&squares[{x, y}], index)
			}
		}
	}
	southwest, northeast := to_map({area.west, area.south}), to_map({area.east, area.north})
	in_area :: proc(points: []Point, a, b: Point) -> bool {
		low, high := buildings.bounds(points)
		return low.x < b.x && high.x > a.x && low.y < b.y && high.y > a.y
	}
	add_lot :: proc(lots: ^[dynamic]Lot, ring: Osm_Ring(Parking_Tags)) {
		lot := Lot{id = ring.id, tags = ring.kind, origin = ring.points[0], scale = map_scale(ring.points[0])}
		lot.rings = make([][]Point, 1 + len(ring.holes))
		for &r, i in lot.rings { r = to_lot(lot, ring.points if i == 0 else ring.holes[i - 1]) }
		lot.low, lot.high = buildings.bounds(lot.rings[0])
		for r, i in lot.rings { lot.size += abs(buildings.area(r)) * (1 if i == 0 else -1) }
		append(lots, lot)
	}
	to_lot :: proc(lot: Lot, points: []Point) -> []Point {
		local := make([]Point, len(points))
		for &p, i in local { p = (points[i] - lot.origin) / lot.scale }
		return local
	}
	MOST :: 2_000_000.0 // m²
	for ring, i in unique {
		if ring.kind.type == .Space || !in_area(ring.points, southwest, northeast) { continue }
		if ring.kind.type == .Inside { put(&inside, ring.points, i); continue }
		add_lot(&lots, ring)
		if size := lots[len(lots) - 1].size; size < 8 || size > MOST { pop(&lots); continue }
		put(&squares, ring.points, len(lots) - 1)
	}
	mapped_lots := len(lots)
	for ring in unique {
		if ring.kind.type != .Space || !in_area(ring.points, southwest, northeast) { continue }
		middle := buildings.point_inside(ring.points)
		square := linalg.array_cast(linalg.floor(middle / SQUARE), int)
		is_inside, found := false, false
		for i in inside[square] { is_inside ||= buildings.inside(unique[i].points, middle) }
		if is_inside { continue }
		for i in squares[square] {
			lot := &lots[i]
			if i >= mapped_lots || !buildings.inside(lot.rings[0], (middle - lot.origin) / lot.scale) { continue }
			append(&lot.spaces, row_of_space(to_lot(lot^, ring.points), ring.kind))
			found = true
			break
		}
		if found { continue }
		// Without an enclosing lot, it has its own pavement.
		add_lot(&lots, ring)
		append(&lots[len(lots) - 1].spaces, row_of_space(lots[len(lots) - 1].rings[0], ring.kind))
	}

	// What is on or near each lot.
	for way, w in roads.ways {
		if .Tunnel in way.info.flags || .Bridge in way.info.flags || way.info.class == .Taxiway { continue }
		for node, i in way.nodes[:max(len(way.nodes) - 1, 0)] {
			a, b := roads.places[node], roads.places[way.nodes[i + 1]]
			from, to := square_range(linalg.min(a, b) - 20, linalg.max(a, b) + 20)
			for y in from.y..=to.y {
				for x in from.x..=to.x {
					for l in squares[{x, y}] {
						lot := &lots[l]
						if len(lot.ways) == 0 || lot.ways[len(lot.ways) - 1] != w { append(&lot.ways, w) }
					}
				}
			}
		}
	}
	for b in outlines {
		if b.tags.use == .Roof || b.tags.part || len(b.rings) == 0 { continue }
		from, to := square_range(b.low, b.high)
		for y in from.y..=to.y {
			for x in from.x..=to.x {
				for l in squares[{x, y}] {
					lot := &lots[l]
					low, high := (b.low - lot.origin) / lot.scale, (b.high - lot.origin) / lot.scale
					if low.x > lot.high.x || low.y > lot.high.y || high.x < lot.low.x || high.y < lot.low.y { continue }
					known := false
					for wall in lot.walls { known ||= wall[0] == (b.rings[0][0] - lot.origin) / lot.scale }
					if !known { append(&lot.walls, to_lot(lot^, b.rings[0])) }
				}
			}
		}
	}

	Job :: struct { lots: []Lot, roads: Road_Ways, max_level: u8, parking: Parking, mutex: sync.Mutex }
	job := Job{lots = lots[:], roads = roads, max_level = max_level}
	parallel(len(lots), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		lot := &job.lots[index]
		roads_of_lot(lot, job.roads)
		lay_out(lot)
	})
	// Not parallel, for a deterministic order.
	for lot in lots { lot_into_tiles(lot, max_level, &parking) }
	fields: [dynamic]Lot
	for pitch in pitches {
		if in_area(pitch.points, southwest, northeast) { add_lot(&fields, {pitch.id, pitch.order, {surface = pitch.kind.surface}, pitch.points, pitch.holes}) }
	}
	for field in fields { lot_into_tiles(field, max_level, &parking) }

	spaces, mapped, tagged: int
	for lot in lots {
		n := total(lot.rows[:])
		m := total(lot.spaces[:])
		spaces += n
		mapped += m
		if lot.tags.capacity >= 0 { tagged += n - m }
	}
	fmt.printfln("%d parking lots with %d spaces: %d mapped, %d by tagged capacity, %d estimated", len(lots), spaces, mapped, tagged, spaces - mapped - tagged)
	return parking, true
}

// Sorts the nearby roads into aisles, which are part of the lot, and streets that cross it.
@(private="file")
roads_of_lot :: proc(lot: ^Lot, roads: Road_Ways) {
	surface: Maybe(terrain.Road_Surface)
	for w in lot.ways {
		way  := roads.ways[w]
		line := make([dynamic]Point, context.temp_allocator)
		for node in way.nodes { append(&line, (roads.places[node] - lot.origin) / lot.scale) }
		if way.info.class != .Service {
			for p, i in line[:len(line) - 1] {
				if q := line[i + 1]; line_near(lot^, p, q, 10) { append(&lot.streets, Line{p, q, max(f64(way.info.width) / 8 - 0.5, 1)}) }
			}
			continue
		}
		simple := make([dynamic]Point)
		simplify_line(line[:], 0.5, &simple)
		append(&simple, line[len(line) - 1])
		// Only the part inside, as others at the boundary are access roads, and don't have spaces of this lot.
		inside: f64
		for p, i in simple[:len(simple) - 1] {
			q     := simple[i + 1]
			steps := int(linalg.distance(p, q) / 2) + 1
			for s in 0..<steps { if is_inside(lot^, math.lerp(p, q, (f64(s) + 0.5) / f64(steps))) { inside += linalg.distance(p, q) / f64(steps) } }
		}
		if inside < 5 { continue }
		append(&lot.aisles, simple[:])
		if way.info.surface != .Asphalt { surface = way.info.surface }
	}
	if !lot.tags.has_surface { lot.tags.surface = surface.? or_else .Asphalt }
}

@(private="file")
is_inside :: proc(lot: Lot, at: Point) -> bool {
	for ring, i in lot.rings { if buildings.inside(ring, at) != (i == 0) { return false } }
	return true
}

@(private="file")
line_near :: proc(lot: Lot, a, b: Point, space: f64) -> bool {
	low, high := linalg.min(a, b) - space, linalg.max(a, b) + space
	return low.x < lot.high.x && low.y < lot.high.y && high.x > lot.low.x && high.y > lot.low.y
}

@(private="file")
lot_into_tiles :: proc(lot: Lot, max_level: u8, parking: ^Parking) {
	for level := min(max_level, terrain.ROADS_LEVEL); level >= terrain.ROADS_MIN_LEVEL; level -= 1 {
		if lot.size < terrain.PARKING_FROM[level] { break }
		done := make([dynamic]terrain.Tile, context.temp_allocator)
		for corner in ([4]Point{lot.low, lot.high, {lot.low.x, lot.high.y}, {lot.high.x, lot.low.y}}) {
			tile, _ := terrain.tile_at(from_map(lot.origin + corner * lot.scale), level)
			if slice.contains(done[:], tile) { continue }
			append(&done, tile)
			place :: proc(lot: Lot, tile: terrain.Tile, p: Point) -> [2]i32 {
				at := terrain.tile_sample(tile, from_map(lot.origin + p * lot.scale)) * (terrain.ROAD_STEPS / terrain.QUADS)
				return linalg.array_cast(linalg.round(at), i32)
			}
			out := terrain.Parking_Lot{surface = lot.tags.surface, rings = make([][][2]i32, len(lot.rings))}
			for &ring, i in out.rings {
				ring = make([][2]i32, len(lot.rings[i]))
				for &p, j in ring { p = place(lot, tile, lot.rings[i][j]) }
			}
			if level == terrain.ROADS_LEVEL {
				out.rows = make([]terrain.Parking_Row, len(lot.rows))
				for &r, i in out.rows {
					from := lot.rows[i]
					at   := place(lot, tile, from.at)
					r     = {at, place(lot, tile, from.at + from.along) - at, place(lot, tile, from.at + from.depth) - at, u16(from.count), from.use}
				}
			}
			if tile not_in parking^ { parking[tile] = {} }
			append(&parking[tile], out)
		}
	}
}
