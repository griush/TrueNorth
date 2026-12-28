/*
Building footprints. A ring is a closed polygon, given as a list of vertices with an implicit closing edge. All operations are planar and
unit-independent.
*/
package buildings

import "core:math"
import "core:math/linalg"

Point :: [2]f64

// Signed area: positive if counterclockwise.
area :: proc(ring: []Point) -> (sum: f64) {
	if len(ring) == 0 { return }
	// Relative to a vertex, to avoid cancellation at large coordinates.
	for p, i in ring { sum += linalg.cross(p - ring[0], ring[(i + 1) % len(ring)] - ring[0]) / 2 }
	return
}

// Centroid. Can be outside of concave shapes.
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

// Even-odd rule with a horizontal ray.
inside :: proc(ring: []Point, at: Point) -> (result: bool) {
	for p, i in ring {
		q := ring[(i + 1) % len(ring)]
		if (p.y > at.y) != (q.y > at.y) && at.x < p.x + (q.x - p.x) * (at.y - p.y) / (q.y - p.y) { result = !result }
	}
	return
}

// The centroid if it is inside, or the midpoint of the widest interior span at mid-height.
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
		// Next crossing to the right.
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
Douglas-Peucker simplification: the result deviates from the original by at most `tolerance`.

Returns nil if the result is degenerate, which occurs for buildings near the size of the tolerance.
*/
@(require_results)
simplify :: proc(ring: []Point, tolerance: f64, allocator := context.allocator) -> []Point {
	if len(ring) < 3 { return nil }
	// Initialized with two distant vertices.
	furthest :: proc(ring: []Point, from: Point) -> (index: int) {
		for p, i in ring { if linalg.distance(p, from) > linalg.distance(ring[index], from) { index = i } }
		return
	}
	a := furthest(ring, center(ring))
	b := furthest(ring, ring[a])
	if a == b { return nil }

	split :: proc(ring: []Point, first, last: int, tolerance: f64, keep: []bool) { // `last` can exceed the length, and wraps around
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
