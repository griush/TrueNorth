package fsim

import "airports"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "roads"
import "terrain"

/*
Taxiways and aprons for the graphics card. Taxiways are drawn as roads, see road_tiles.odin. Aprons are outlines, and in the same grid of squares
we store which borders are close, and if the middle of the square is on an apron. Then a pixel only has to count how many borders there are
between it and the middle.
*/
Pavement :: struct { // of one airport
	center:   [3]f64,
	radius:   f64,    // m, for all of it
	taxiways: []airports.Taxiway, // in what `airports.parse` returned
	aprons:   []Apron_Borders,
	markings: []Marking,
	lights:   []Airport_Light,
}

Apron_Borders :: struct {
	concrete: bool,
	longest:  [2]earth.Location, // its longest side: the slabs of concrete are parallel to it
	borders:  []Apron_Border,    // the apron is to their left
}

Apron_Border :: struct {
	from, to: earth.Location,
	inner:    bool, // there is another apron on the other side, so nobody must see it
}

// The same on a flat map, in meters.
Apron_Outline :: struct {
	concrete: bool,
	angle:    f64, // radians, of the longest side
	borders:  []Flat_Border,
}

Flat_Border :: struct {
	from, to: [2]f64,
	inner:    bool,
}

// These two must match shaders/common/pavement.slang. After Apron_Grid come its borders, and then its lists.
Apron_Grid :: struct {
	borders: gpu.Address,
	lists:   gpu.Address,
	starts:  [ROAD_GRID * ROAD_GRID + 1]u32,
	middles: [ROAD_GRID * ROAD_GRID]u32, // how many aprons of asphalt the middle of the square is on: 8 bits, the same for concrete, and the angle in 256 steps
}

Gpu_Border :: struct {
	from, to: [2]f32,
	kind:     u32, // 1 is concrete, 2 inner
}

pavement_make :: proc(airport: airports.Airport) -> (p: Pavement) {
	p.center   = earth.position(airport.location)
	p.taxiways = airport.taxiways
	p.markings = markings_make(airport)
	for t in airport.taxiways { for point in t.points { p.radius = max(p.radius, linalg.distance(p.center, earth.position(point.location))) } }

	// On a flat map around the airport.
	Outline :: struct {
		using flat: Apron_Outline,
		low, high:  [2]f64,
	}
	axes     := earth.axes(p.center)
	outlines := make([]Outline, len(airport.aprons), context.temp_allocator)
	for apron, i in airport.aprons {
		o := &outlines[i]
		o.low, o.high = math.inf_f64(1), math.inf_f64(-1)
		o.concrete = apron.surface == .Concrete
		all := make([dynamic]Flat_Border, context.temp_allocator)
		for ring, r in apron.rings {
			points := make([][2]f64, len(ring), context.temp_allocator)
			area   := 0.0
			for corner, c in ring {
				from := earth.position(corner) - p.center
				p.radius  = max(p.radius, linalg.length(from))
				points[c] = {linalg.dot(from, axes.east), linalg.dot(from, axes.north)}
				o.low     = linalg.min(o.low, points[c])
				o.high    = linalg.max(o.high, points[c])
			}
			for a, c in points {
				b := points[(c + 1) % len(points)]
				area += a.x * b.y - b.x * a.y
			}
			if (area < 0) == (r == 0) { slice.reverse(points) } // the apron must be to the left, also next to a hole
			for a, c in points { if b := points[(c + 1) % len(points)]; a != b { append(&all, Flat_Border{from = a, to = b}) } }
		}
		o.borders = all[:]
	}

	/*
	Aprons often touch or overlap. Pixels fade at borders, so between two aprons there would be a line of grass. So cut borders where they meet
	others, and then find out for each piece if there is another apron on its other side.
	*/
	p.aprons = make([]Apron_Borders, len(outlines))
	for o, i in outlines {
		pieces := make([dynamic]Apron_Border)
		longest: Flat_Border
		for border in o.borders {
			step   := border.to - border.from
			length := linalg.length(step)
			if length > linalg.distance(longest.from, longest.to) { longest = border }
			outward := [2]f64{step.y, -step.x} / length
			cuts    := make([dynamic]f64, context.temp_allocator)
			append(&cuts, 0, 1)
			low, high := linalg.min(border.from, border.to) - 0.5, linalg.max(border.from, border.to) + 0.5
			near    := make([dynamic]Outline, context.temp_allocator)
			for other, j in outlines {
				if i == j || other.concrete != o.concrete || other.low.x > high.x || other.high.x < low.x || other.low.y > high.y || other.high.y < low.y { continue }
				append(&near, other)
				for b in other.borders {
					// Where it goes through ours, and also where it only touches it with its end.
					from, to := linalg.dot(b.from - border.from, outward), linalg.dot(b.to - border.from, outward)
					if from * to < 0 { append(&cuts, linalg.dot(math.lerp(b.from, b.to, from / (from - to)) - border.from, step) / (length * length)) }
					if abs(from) < 0.1 { append(&cuts, linalg.dot(b.from - border.from, step) / (length * length)) }
				}
			}
			slice.sort(cuts[:])
			before := 0.0
			for cut in cuts {
				if cut <= before || cut > 1 || (cut - before) * length < 0.05 && cut < 1 { continue }
				side  := border.from + step * (before + cut) / 2 + outward * 0.1
				inner := false
				for other in near { inner ||= winding(other.borders, side) > 0 }
				place :: proc(p: Pavement, axes: earth.Axes, at: [2]f64) -> earth.Location {
					l := earth.location(p.center + axes.east * at.x + axes.north * at.y)
					l.height = 0
					return l
				}
				if n := len(pieces); n > 0 && before > 0 && pieces[n - 1].inner == inner {
					pieces[n - 1].to = place(p, axes, border.from + step * cut)
				} else {
					append(&pieces, Apron_Border{place(p, axes, border.from + step * before), place(p, axes, border.from + step * cut), inner})
				}
				before = cut
			}
		}
		to_place :: proc(p: Pavement, axes: earth.Axes, at: [2]f64) -> earth.Location { return earth.location(p.center + axes.east * at.x + axes.north * at.y) }
		p.aprons[i] = {o.concrete, {to_place(p, axes, longest.from), to_place(p, axes, longest.to)}, pieces[:]}
	}
	p.lights = airport_lights_make(airport, p.aprons)
	for l in p.lights { p.radius = max(p.radius, linalg.distance(p.center, earth.position(l.location))) }
	return
}

pavement_destroy :: proc(p: Pavement) {
	for a in p.aprons { delete(a.borders) }
	delete(p.aprons)
	delete(p.markings)
	delete(p.lights)
}

apron_has :: proc(apron: Apron_Outline, at: [2]f64) -> bool { return winding(apron.borders, at) > 0 }

// How many times these borders go around a place, counted to the left.
winding :: proc(borders: []Flat_Border, at: [2]f64) -> (count: int) {
	for b in borders {
		if (b.from.y > at.y) == (b.to.y > at.y) { continue }
		if at.x < b.from.x + (b.to.x - b.from.x) * (at.y - b.from.y) / (b.to.y - b.from.y) { count += 1 if b.to.y > b.from.y else -1 }
	}
	return
}

/*
Adds what is between `low` and `high` to a map. `place` puts a location on it, in meters.
*/
pavement_into_map :: proc(p: Pavement, m: ^Road_Map, low, high: [2]f64, data: rawptr, place: proc(data: rawptr, l: earth.Location) -> [2]f64) {
	context.allocator = context.temp_allocator
	for t in p.taxiways {
		if t.width == 0 { continue } // only a line
		kind := terrain.Road_Kind{class = .Taxiway, width = u8(math.round(t.width * 4)), lanes = 1}
		switch t.surface {
		case .Asphalt:       kind.surface = .Asphalt
		case .Concrete:      kind.surface = .Concrete
		case .Gravel:        kind.surface = .Gravel
		case .Grass, .Dirt:  kind.surface = .Dirt
		}
		points := make([][2]f64, len(t.points))
		for &at, i in points { at = place(data, t.points[i].location) }
		reach := t.width / 2 + TAXIWAY_SIDES + m.extra
		along := 0.0
		start := 0.0
		first := -1
		for i in 0..<len(points) {
			touches := false
			if i < len(points) - 1 {
				arc    := roads.Arc{points[i], points[i + 1], t.points[i].bend}
				around := reach + abs(arc.bend) * linalg.distance(arc.from, arc.to) / 2
				a, b   := linalg.min(arc.from, arc.to) - around, linalg.max(arc.from, arc.to) + around
				touches = a.x < high.x && b.x > low.x && a.y < high.y && b.y > low.y
				if touches && first < 0 { first, start = i, along }
				along  += roads.arc_length(arc)
			}
			if touches || first < 0 { continue }
			line := Road_Line{kind = kind, start = start, arcs = make([]roads.Arc, i - first), junctions = make([]bool, i - first + 1)}
			for &arc, j in line.arcs { arc = {points[first + j], points[first + j + 1], t.points[first + j].bend} }
			for &junction, j in line.junctions { junction = first + j == 0 || first + j == len(points) - 1 }
			append(&m.lines, line)
			first = -1
		}
	}
	for apron in p.aprons {
		outline := Apron_Outline{concrete = apron.concrete, borders = make([]Flat_Border, len(apron.borders))}
		a, b: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
		for &border, i in outline.borders {
			from := apron.borders[i]
			border = {place(data, from.from), place(data, from.to), from.inner}
			a = linalg.min(a, border.from)
			b = linalg.max(b, border.from)
		}
		if a.x > high.x || b.x < low.x || a.y > high.y || b.y < low.y { continue }
		side := place(data, apron.longest[1]) - place(data, apron.longest[0])
		outline.angle = math.atan2(side.y, side.x)
		append(&m.aprons, outline)
	}
	if !m.marked { return }
	for mark in p.markings {
		flat   := Flat_Marking{place(data, mark.from), place(data, mark.to), mark.bend, mark.kind, mark.text}
		around := 3 + abs(mark.bend) * linalg.distance(flat.from, flat.to) / 2
		a, b   := linalg.min(flat.from, flat.to) - around, linalg.max(flat.from, flat.to) + around
		if a.x < high.x && b.x > low.x && a.y < high.y && b.y > low.y { append(&m.markings, flat) }
	}
}

pavement_into_tile :: proc(pavements: []Pavement, tile: terrain.Tile, m: ^Road_Map) {
	Data   :: struct { tile: terrain.Tile, to_meters: matrix[2, 2]f64 }
	data   := Data{tile, m.to_meters}
	size   := terrain.level_spacing(tile.level) * terrain.QUADS
	center := earth.position(terrain.tile_location(tile, terrain.QUADS / 2))
	low, high: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
	for corner in ([4][2]f64{{0, 0}, {1, 0}, {0, 1}, {1, 1}}) {
		low  = linalg.min(low, m.to_meters * (corner * terrain.QUADS))
		high = linalg.max(high, m.to_meters * (corner * terrain.QUADS))
	}
	for p in pavements {
		if linalg.distance(p.center, center) > p.radius + size { continue }
		pavement_into_map(p, m, low, high, &data, proc(data: rawptr, l: earth.Location) -> [2]f64 {
			data := (^Data)(data)
			return data.to_meters * terrain.tile_sample(data.tile, l)
		})
	}
}

/*
The strip of grass next to a runway is a mesh above the terrain, so it needs its own map of the taxiways that go through it. This one is a square
around the runway: x is across, from its left, and y along. Nil if there is nothing next to it.
*/
pavement_for_runway :: proc(p: Pavement, shape: airports.Shape) -> []u8 {
	Data :: struct { shape: airports.Shape, corner: [2]f64 }
	size := runway_map_size(shape)
	data := Data{shape, runway_map_corner(shape)}
	m    := Road_Map{to_meters = {size / terrain.QUADS, 0, 0, size / terrain.QUADS}}
	m.lines.allocator, m.aprons.allocator, m.markings.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
	m.marked = true
	strip := shape.half_width + airports.SLOPE_WIDTH
	pavement_into_map(p, &m, {-data.corner.x - strip, 0}, {-data.corner.x + strip, size}, &data, proc(data: rawptr, l: earth.Location) -> [2]f64 {
		data := (^Data)(data)
		return airports.to_runway(data.shape, earth.position(l)).yx - data.corner
	})
	return road_map_pack(m)
}

// m, of the side of that square, and where it starts: across and along the runway.
runway_map_size   :: proc(shape: airports.Shape) -> f64 { return shape.length + 2 * (airports.SLOPE_WIDTH + 2) }
runway_map_corner :: proc(shape: airports.Shape) -> [2]f64 { return {-runway_map_size(shape) / 2, -airports.SLOPE_WIDTH - 2} }

/*
The bytes of an Apron_Grid, with addresses that start at 0. Nil if there are no aprons. `to_taxiway` is how many meters it is from the middle of each
square to the closest taxiway, and `close` is the same for aprons. Gaps between them are paved if they are at most `gap` wide.
*/
apron_grid_make :: proc(m: Road_Map, to_square: matrix[2, 2]f64, size: f64, to_taxiway: []f32, gap: f32) -> (bytes: []u8, close: []f32) {
	if len(m.aprons) == 0 { return }
	context.allocator = context.temp_allocator
	entries := make([dynamic]Grid_Entry)
	borders := make([dynamic]Gpu_Border)
	counts  := make([][2]int, ROAD_GRID * ROAD_GRID) // of asphalt and concrete
	middles := make([]u32, ROAD_GRID * ROAD_GRID)
	near    := (1 + m.extra) / size + 0.01             // squares
	reach   := (TAXIWAY_SIDES + m.extra) / size + 0.01
	close    = make([]f32, ROAD_GRID * ROAD_GRID)
	for &c in close { c = max(f32) }
	left    := 1 if linalg.determinant(to_square) > 0 else -1 // some tiles are mirrored

	for apron in m.aprons {
		if len(borders) + len(apron.borders) > int(max(u16)) { break }
		// How many borders are to the right of the middle of each square, counted at the last square that they are to the right of.
		changes := make([]int, ROAD_GRID * ROAD_GRID)
		for b in apron.borders {
			from, to := to_square * b.from, to_square * b.to
			low  := linalg.min(from, to)
			high := linalg.max(from, to)
			for y in max(int(math.ceil(low.y - 0.5)), 0)..=min(int(math.floor(high.y - 0.5)), ROAD_GRID - 1) {
				middle := f64(y) + 0.5
				if (from.y > middle) == (to.y > middle) { continue }
				x := int(math.ceil(from.x + (to.x - from.x) * (middle - from.y) / (to.y - from.y) - 0.5)) - 1
				if x >= 0 { changes[y * ROAD_GRID + min(x, ROAD_GRID - 1)] += left if to.y > from.y else -left }
			}
			if high.x < -reach || high.y < -reach || low.x > ROAD_GRID + reach || low.y > ROAD_GRID + reach { continue }
			step := to - from
			for y in max(int(math.floor(low.y - reach)), 0)..=min(int(math.floor(high.y + reach)), ROAD_GRID - 1) {
				for x in max(int(math.floor(low.x - reach)), 0)..=min(int(math.floor(high.x + reach)), ROAD_GRID - 1) {
					middle  := [2]f64{f64(x), f64(y)} + 0.5
					closest := from + step * clamp(linalg.dot(middle - from, step) / max(linalg.dot(step, step), 1e-12), 0, 1)
					away    := linalg.distance(middle, closest)
					square  := u32(y * ROAD_GRID + x)
					// As for taxiways: only if we see it in the square, or if it can have a gap.
					is_gap := !b.inner && max(f32((away - 0.75) * size), 0) + max(to_taxiway[square] - f32(0.75 * size), 0) < gap
					if away < 0.7072 + near || is_gap { append(&entries, Grid_Entry{square, u16(len(borders))}) }
					close[square] = min(close[square], f32(away * size))
				}
			}
			append(&borders, Gpu_Border{linalg.array_cast(b.from, f32), linalg.array_cast(b.to, f32), u32(apron.concrete) | u32(b.inner) << 1})
		}
		angle := u32(int(math.round(apron.angle / math.TAU * 256)) & 255)
		for y in 0..<ROAD_GRID {
			count := 0
			#reverse for change, x in changes[y * ROAD_GRID:][:ROAD_GRID] {
				count += change
				if count == 0 { continue }
				counts[y * ROAD_GRID + x][int(apron.concrete)] += count
				middles[y * ROAD_GRID + x] = angle << 16
				close[y * ROAD_GRID + x] = 0
			}
		}
		// The slabs of a square where only a corner is on the apron.
		for e in entries { if middles[e.square] == 0 { middles[e.square] = angle << 16 } }
	}

	bytes = make([]u8, mem.align_forward_int(size_of(Apron_Grid) + len(borders) * size_of(Gpu_Border) + len(entries) * size_of(u16), 8))
	out   := (^Apron_Grid)(raw_data(bytes))
	out.borders = size_of(Apron_Grid)
	out.lists   = out.borders + gpu.Address(len(borders) * size_of(Gpu_Border))
	copy(bytes[out.borders:], slice.to_bytes(borders[:]))
	for &middle, i in out.middles { middle = middles[i] | u32(clamp(counts[i][0], 0, 255)) | u32(clamp(counts[i][1], 0, 255)) << 8 }
	grid_lists(entries[:], out.starts[:], slice.reinterpret([]u16, bytes[out.lists:][:len(entries) * size_of(u16)]))
	return
}
