/*
Outlines of buildings: a "ring" is a list of corners, where the last one is connected to the first. Everything here is flat, in any unit.
*/
package buildings

import "core:math"
import "core:math/linalg"

Point :: [2]f64

// Positive if the corners go around it to the left, and negative if they go to the right.
area :: proc(ring: []Point) -> (sum: f64) {
	if len(ring) == 0 { return }
	// Relative to a corner, as far away from 0 the numbers would be too large to be exact.
	for p, i in ring { sum += linalg.cross(p - ring[0], ring[(i + 1) % len(ring)] - ring[0]) / 2 }
	return
}

// The place where it would balance on a needle. For an L or U shape, that can be outside of it.
center :: proc(ring: []Point) -> Point {
	sum: Point
	size := area(ring)
	if size == 0 { return ring[0] }
	for p, i in ring {
		a, b := p - ring[0], ring[(i + 1) % len(ring)] - ring[0]
		sum += (a + b) * linalg.cross(a, b) / 6
	}
	return ring[0] + sum / size
}

// A line from the point to the right crosses the outline an odd number of times if it starts inside.
inside :: proc(ring: []Point, at: Point) -> (result: bool) {
	for p, i in ring {
		q := ring[(i + 1) % len(ring)]
		if (p.y > at.y) != (q.y > at.y) && at.x < p.x + (q.x - p.x) * (at.y - p.y) / (q.y - p.y) { result = !result }
	}
	return
}

// Its center, or if that is outside, the middle of the widest part at half its height.
point_inside :: proc(ring: []Point) -> Point {
	middle := center(ring)
	if inside(ring, middle) { return middle }
	low, high := bounds(ring)
	y := (low.y + high.y) / 2
	crossings := make([dynamic]f64, context.temp_allocator)
	for p, i in ring {
		q := ring[(i + 1) % len(ring)]
		if (p.y > y) != (q.y > y) { append(&crossings, p.x + (q.x - p.x) * (y - p.y) / (q.y - p.y)) }
	}
	widest := 0.0
	for a in crossings {
		// The next one to the right.
		b := math.inf_f64(1)
		for c in crossings { if c > a { b = min(b, c) } }
		at := Point{(a + b) / 2, y}
		if b - a > widest && !math.is_inf(b) && inside(ring, at) { middle, widest = at, b - a }
	}
	return middle
}

bounds :: proc(ring: []Point) -> (low, high: Point) {
	low, high = math.inf_f64(1), math.inf_f64(-1)
	for p in ring { low, high = linalg.min(low, p), linalg.max(high, p) }
	return
}

/*
Leaves out corners that nobody would miss: afterwards, all of them are at most `tolerance` away from the new outline. This is the same
Douglas-Peucker as for roads: keep the corner that is furthest from a straight line, and then do the same for the parts on both sides of it.

It returns nil if nothing is left, which happens to buildings that are about as small as the tolerance.
*/
@(require_results)
simplify :: proc(ring: []Point, tolerance: f64, allocator := context.allocator) -> []Point {
	if len(ring) < 3 { return nil }
	// Start with two corners that are far apart, as those are surely real ones.
	furthest :: proc(ring: []Point, from: Point) -> (index: int) {
		for p, i in ring { if linalg.distance(p, from) > linalg.distance(ring[index], from) { index = i } }
		return
	}
	a := furthest(ring, center(ring))
	b := furthest(ring, ring[a])
	if a == b { return nil }

	split :: proc(ring: []Point, first, last: int, tolerance: f64, keep: []bool) { // `last` can be past the end, and starts again there
		n := len(ring)
		from, to := ring[first % n], ring[last % n]
		step     := to - from
		most     := tolerance
		worst    := -1
		for i in first + 1..<last {
			p     := ring[i % n] - from
			along := clamp(linalg.dot(p, step) / max(linalg.dot(step, step), 1e-12), 0, 1)
			away  := linalg.length(p - step * along)
			if away > most { most, worst = away, i }
		}
		if worst < 0 { return }
		keep[worst % n] = true
		split(ring, first, worst, tolerance, keep)
		split(ring, worst, last, tolerance, keep)
	}
	keep := make([]bool, len(ring), context.temp_allocator)
	keep[a], keep[b] = true, true
	split(ring, a, b if b > a else b + len(ring), tolerance, keep)
	split(ring, b, a if a > b else a + len(ring), tolerance, keep)

	count := 0
	for k in keep { count += int(k) }
	if count < 3 { return nil }
	result := make([dynamic]Point, 0, count, allocator)
	for p, i in ring { if keep[i] { append(&result, p) } }
	return result[:]
}
