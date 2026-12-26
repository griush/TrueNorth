package buildings

import "core:math/rand"
import "core:testing"

// The triangles must cover the roof exactly, and nothing else.
@(private="file")
check :: proc(t: ^testing.T, corners: [][2]i32, ends: []u32, loc := #caller_location) {
	wanted, covered: f64
	first := u32(0)
	for end in ends {
		ring := make([]Point, end - first, context.temp_allocator)
		for &p, i in ring { p = {f64(corners[int(first) + i].x), f64(corners[int(first) + i].y)} }
		wanted += area(ring)
		first = end
	}
	triangles := triangulate(corners, ends, context.temp_allocator)
	for i := 0; i < len(triangles); i += 3 {
		p: [3]Point
		for &q, j in p { q = {f64(corners[triangles[i + j]].x), f64(corners[triangles[i + j]].y)} }
		size := area(p[:])
		testing.expect(t, size > 0, loc = loc)
		covered += size
	}
	testing.expectf(t, abs(covered - wanted) < 0.5, "%v instead of %v", covered, wanted, loc = loc)
}

@(test)
roofs :: proc(t: ^testing.T) {
	check(t, {{0, 0}, {30, 0}, {30, 20}, {20, 20}, {20, 5}, {10, 5}, {10, 20}, {0, 20}}, {8})
	check(t, {{0, 0}, {5, 0}, {10, 0}, {10, 10}, {0, 10}}, {5}) // a corner in a straight wall
	// A block with one courtyard, and one with three.
	check(t, {{0, 0}, {30, 0}, {30, 30}, {0, 30}, {10, 10}, {10, 20}, {20, 20}, {20, 10}}, {4, 8})
	check(t, {
		{0, 0}, {60, 0}, {60, 30}, {0, 30},
		{5, 10}, {5, 20}, {15, 20}, {15, 10},
		{25, 10}, {25, 20}, {35, 20}, {35, 10},
		{45, 10}, {45, 20}, {55, 20}, {55, 10},
	}, {4, 8, 12, 16})
}

@(test)
random_roofs :: proc(t: ^testing.T) {
	// Stairs of a random height in all four directions, around a grid of courtyards.
	state := rand.create(1)
	context.random_generator = rand.default_random_generator(&state)
	for _ in 0..<200 {
		corners := make([dynamic][2]i32, context.temp_allocator)
		ends    := make([dynamic]u32, context.temp_allocator)
		STEPS :: 10
		for i in i32(0)..<STEPS { h := -rand.int31_max(50); append(&corners, [2]i32{i * 100, h}, [2]i32{i * 100 + 90, h}) }
		for i in i32(0)..<STEPS { h := 1000 + rand.int31_max(50); append(&corners, [2]i32{h, i * 100}, [2]i32{h, i * 100 + 90}) }
		for i in i32(0)..<STEPS { h := 1000 + rand.int31_max(50); append(&corners, [2]i32{990 - i * 100, h}, [2]i32{900 - i * 100, h}) }
		append(&ends, u32(len(corners)))
		for y in i32(0)..<4 {
			for x in i32(0)..<4 {
				if rand.int31_max(3) == 0 { continue }
				low := [2]i32{x * 240 + 20 + rand.int31_max(50), y * 240 + 20 + rand.int31_max(50)}
				append(&corners, low, low + {rand.int31_max(20), 100}, low + {100, 100 + rand.int31_max(20)}, low + {120, 0})
				append(&ends, u32(len(corners)))
			}
		}
		check(t, corners[:], ends[:])
	}
}
