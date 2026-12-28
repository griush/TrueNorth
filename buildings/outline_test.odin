package buildings

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file", rodata)
U_SHAPE := []Point{{0, 0}, {30, 0}, {30, 20}, {20, 20}, {20, 5}, {10, 5}, {10, 20}, {0, 20}}

@(test)
sizes_and_places :: proc(t: ^testing.T) {
	square := []Point{{100, 100}, {110, 100}, {110, 120}, {100, 120}}
	testing.expect_value(t, area(square), 200)
	testing.expect(t, linalg.distance(center(square), Point{105, 110}) < 1e-9)
	backwards := []Point{square[3], square[2], square[1], square[0]}
	testing.expect_value(t, area(backwards), -200)
	testing.expect(t, linalg.distance(center(backwards), Point{105, 110}) < 1e-9)

	testing.expect_value(t, area(U_SHAPE), 450)
	testing.expect(t, inside(U_SHAPE, {5, 15}) && inside(U_SHAPE, {25, 15}) && !inside(U_SHAPE, {15, 15}) && !inside(U_SHAPE, {40, 1}))
	testing.expect(t, inside(U_SHAPE, point_inside(U_SHAPE)))
}

@(test)
far_from_zero :: proc(t: ^testing.T) {
	// Large coordinates, as in a global projection in meters.
	moved := make([]Point, len(U_SHAPE), context.temp_allocator)
	for &p, i in moved { p = U_SHAPE[i] + {239_000, 5_070_000} }
	testing.expect(t, abs(area(moved) - 450) < 1e-6)
	testing.expect(t, linalg.distance(center(moved) - {239_000, 5_070_000}, center(U_SHAPE)) < 1e-6)
}

@(test)
simple_outlines :: proc(t: ^testing.T) {
	// Collinear vertices, and one slightly displaced wall.
	ring := []Point{{0, 0}, {5, 0.1}, {10, 0}, {10, 4}, {10, 10}, {0, 10}, {0.05, 3}}
	result := simplify(ring, 0.3, context.temp_allocator)
	testing.expect_value(t, len(result), 4)
	testing.expect(t, area(result) == 100)

	// Circular outlines remain round, independently of the vertex count.
	circle: [200]Point
	for &p, i in circle { p = {math.cos(math.TAU * f64(i) / 200), math.sin(math.TAU * f64(i) / 200)} * 20 }
	result = simplify(circle[:], 0.3, context.temp_allocator)
	testing.expect(t, len(result) >= 12 && len(result) <= 40)
	testing.expect(t, abs(area(result) / area(circle[:]) - 1) < 0.03)

	testing.expect(t, simplify(ring, 50, context.temp_allocator) == nil)
	testing.expect(t, simplify({{0, 0}, {1, 0}}, 0.1, context.temp_allocator) == nil)
	testing.expect(t, simplify({{1, 1}, {1, 1}, {1, 1}}, 0.1, context.temp_allocator) == nil)
}
