package truenorth

import "airports"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "terrain"

/*
Parking lots. Their pavement uses the grid of the airport aprons, see pavement.odin, and their markings that of the taxiways, see markings.odin. Unpaved
lots have no markings.
*/
parking_into_tile :: proc(lots: []terrain.Parking_Lot, steps: matrix[2, 2]f64, m: ^Road_Map) {
	context.allocator = context.temp_allocator
	flat :: proc(steps: matrix[2, 2]f64, p: [2]i32) -> [2]f64 { return steps * linalg.array_cast(p, f64) }

	outlines := make([]Outline, len(lots))
	for lot, i in lots {
		o := &outlines[i]
		o.surface, o.is_lot = lot.surface, true
		rings := make([][][2]f64, len(lot.rings))
		for &ring, r in rings {
			ring = make([][2]f64, len(lot.rings[r]))
			for &p, j in ring { p = flat(steps, lot.rings[r][j]) }
		}
		outline_set(o, rings)
	}
	for o, i in outlines {
		pieces := outline_pieces(outlines, i)
		longest := outline_longest(o)
		append(&m.aprons, Apron_Outline{o.surface, true, math.atan2(longest.y, longest.x), pieces})
	}
	if !m.marked { return }
	for lot in lots {
		if lot.surface > .Paving { continue }
		for row in lot.rows {
			at, along, depth := flat(steps, row.at), flat(steps, row.along), flat(steps, row.depth)
			length := linalg.length(along)
			if length < 0.5 { continue }
			if linalg.cross(along, depth) < 0 { at, along = at + along, -along } // the shader requires the depth on the left
			append(&m.markings, Flat_Marking{
				from = at,
				to   = at + along,
				bend = linalg.cross(along, depth) / length,
				kind = .Spaces,
				text = {transmute(u32)f32(linalg.dot(along, depth) / length), u32(row.count) | u32(row.use) << 16},
			})
		}
	}
}

// A polygon, with its bounds.
Outline :: struct {
	using flat: Apron_Outline,
	low, high:  [2]f64,
}

// From the outer ring, followed by holes.
outline_set :: proc(o: ^Outline, rings: [][][2]f64) {
	o.low, o.high = math.inf_f64(1), math.inf_f64(-1)
	all := make([dynamic]Flat_Border, context.temp_allocator)
	for points, r in rings {
		area := 0.0
		for a, c in points {
			b := points[(c + 1) % len(points)]
			area += a.x * b.y - b.x * a.y
			o.low, o.high = linalg.min(o.low, a), linalg.max(o.high, a)
		}
		if (area < 0) == (r == 0) { slice.reverse(points) } // enforce the winding order, reversed for holes
		for a, c in points { if b := points[(c + 1) % len(points)]; a != b { append(&all, Flat_Border{from = a, to = b}) } }
	}
	o.borders = all[:]
}

outline_longest :: proc(o: Outline) -> (step: [2]f64) {
	for b in o.borders { if linalg.length(b.to - b.from) > linalg.length(step) { step = b.to - b.from } }
	return
}

/*
Polygons are often adjacent or overlapping. Edges are antialiased, so shared ones would show as a line of grass. Edges are therefore split at their
intersections, and each segment is tested for another polygon of the same surface on its opposite side.
*/
outline_pieces :: proc(outlines: []Outline, index: int) -> []Flat_Border {
	o      := outlines[index]
	pieces := make([dynamic]Flat_Border, context.temp_allocator)
	for border in o.borders {
		step    := border.to - border.from
		length  := linalg.length(step)
		outward := [2]f64{step.y, -step.x} / length
		cuts    := make([dynamic]f64, context.temp_allocator)
		append(&cuts, 0, 1)
		low, high := linalg.min(border.from, border.to) - 0.5, linalg.max(border.from, border.to) + 0.5
		near    := make([dynamic]Outline, context.temp_allocator)
		for other, j in outlines {
			if index == j || other.surface != o.surface || other.low.x > high.x || other.high.x < low.x || other.low.y > high.y || other.high.y < low.y { continue }
			append(&near, other)
			for b in other.borders {
				// Includes both proper intersections and touching end points.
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
			if n := len(pieces); n > 0 && before > 0 && pieces[n - 1].inner == inner {
				pieces[n - 1].to = border.from + step * cut
			} else {
				append(&pieces, Flat_Border{border.from + step * before, border.from + step * cut, inner})
			}
			before = cut
		}
	}
	return pieces[:]
}

apron_surface :: proc(surface: airports.Surface) -> terrain.Road_Surface { return .Concrete if surface == .Concrete else .Asphalt }
