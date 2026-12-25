package roads

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file")
curve_distance :: proc(knots: []Knot, p: [2]f64) -> f64 {
	best := math.inf_f64(1)
	for k, i in knots[:len(knots) - 1] { best = min(best, arc_distance({k.at, knots[i + 1].at, k.bend}, p)) }
	return best
}

// The largest change of direction where two arcs meet, in degrees.
@(private="file")
sharpest :: proc(knots: []Knot) -> (most: f64) {
	for i in 1..<len(knots) - 1 {
		arrives := angle_between({1, 0}, knots[i].at - knots[i - 1].at) + 2 * math.atan(knots[i - 1].bend)
		leaves  := angle_between({1, 0}, knots[i + 1].at - knots[i].at) - 2 * math.atan(knots[i].bend)
		most = max(most, abs(math.to_degrees(math.remainder(arrives - leaves, math.TAU))))
	}
	return
}

@(test)
arcs :: proc(t: ^testing.T) {
	quarter := Arc{{1, 0}, {0, 1}, math.tan(f64(math.PI) / 8)} // around (0, 0)
	testing.expect(t, abs(arc_length(quarter) - math.PI / 2) < 1e-9)
	for part in 0..=10 {
		angle := f64(part) / 10 * math.PI / 2
		testing.expect(t, linalg.distance(arc_point(quarter, f64(part) / 10), [2]f64{math.cos(angle), math.sin(angle)}) < 1e-9)
	}
	testing.expect(t, abs(arc_distance(quarter, {3, 3}) - (math.sqrt(f64(18)) - 1)) < 1e-9)
	testing.expect(t, abs(arc_distance(quarter, {0, 0}) - 1) < 1e-9)
	testing.expect(t, abs(arc_distance(quarter, {1, -2}) - 2) < 1e-9)
	testing.expect(t, abs(arc_distance({{0, 0}, {10, 0}, 0}, {5, 2}) - 2) < 1e-9)
	right := Arc{{0, 1}, {1, 0}, -quarter.bend}
	testing.expect(t, abs(arc_distance(right, {3, 3}) - (math.sqrt(f64(18)) - 1)) < 1e-9)
}

@(test)
circle_needs_few_arcs :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	RADIUS :: 20
	points: [33]Point
	for &p, i in points {
		s, c := math.sincos(f64(i % 32) / 32 * math.TAU)
		p.at = {c, s} * RADIUS
	}
	points[0].fixed, points[32].fixed = true, true
	knots := fit(points[:], 0.5, closed = true)
	defer delete(knots)
	testing.expectf(t, len(knots) <= 6, "%d knots", len(knots))
	testing.expect(t, sharpest(knots) < 4.1)
	for p in points { testing.expect(t, curve_distance(knots, p.at) < 0.2) }
	for k, i in knots[:len(knots) - 1] {
		testing.expect(t, abs(linalg.length(arc_point({k.at, knots[i + 1].at, k.bend}, 0.3)) - RADIUS) < 0.3)
	}
}

@(test)
straight_road_and_corner :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	knots := fit([]Point{{at = {0, 0}}, {at = {50, 0.1}}, {at = {100, 0}}, {at = {150, -0.1}}, {at = {200, 0}}, {at = {200, 100}}}, 0.5)
	defer delete(knots)
	testing.expectf(t, len(knots) <= 5, "%d knots", len(knots))
	testing.expect(t, sharpest(knots) < 4.1)
	testing.expect(t, curve_distance(knots, {200, 0}) < 3) // it goes around the corner
	testing.expect(t, curve_distance(knots, {190, 0}) < 0.5 && curve_distance(knots, {200, 10}) < 0.5)
	testing.expect(t, curve_distance(knots, {100, 0}) < 0.5)
}

@(test)
mountain_road :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	// Curves to both sides that get sharper, with points every 8 m as people draw them, on a map where a meter is 1.35 units.
	SCALE :: 1.35
	points: [dynamic]Point
	defer delete(points)
	at, angle := [2]f64{}, 0.0
	for i in 0..<300 {
		append(&points, Point{at, i == 100})
		angle += math.sin(f64(i) * 0.12) * (0.02 + f64(i) * 0.0008)
		at += {math.cos(angle), math.sin(angle)} * 8 * SCALE
	}
	knots := fit(points[:], 0.5, SCALE)
	defer delete(knots)
	testing.expectf(t, len(knots) < 170, "%d knots", len(knots))
	testing.expectf(t, sharpest(knots) < 4.1, "%f degrees", sharpest(knots))
	for p in points { testing.expectf(t, curve_distance(knots, p.at) < 0.8 * SCALE, "%f", curve_distance(knots, p.at)) }
	found := false
	for k in knots { if k.source == 100 { found = k.at == points[100].at } }
	testing.expect(t, found)
}

@(test)
strange_roads :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for points in ([][]Point{
		{}, {{}}, {{at = {1, 1}}, {at = {1, 1}}}, {{at = {0, 0}}, {at = {10, 0}}, {at = {0, 0}}}, {{{0, 0}, true}, {{0.1, 0}, true}, {{0, 0}, true}},
		{{at = {0, 0}}, {at = {0.2, 0}}, {at = {0, 0.2}}, {at = {5, 5}}, {at = {5, 5.4}}, {at = {5, 0}}},
	}) {
		knots := fit(points, 0.5, closed = len(points) > 0 && points[0].at == points[len(points) - 1].at)
		defer delete(knots)
		for k in knots { testing.expect(t, !math.is_nan(k.at.x + k.at.y + k.bend) && abs(k.bend) < 100) }
	}
}
