package pack

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file")
torus :: proc(across, around: int) -> Piece {
	points  := make([][3]f32, across * around, context.temp_allocator)
	corners := make([dynamic]Corner, context.temp_allocator)
	normals := make([][3]f32, len(points), context.temp_allocator)
	for &p, i in points {
		a, b := f32(i % across) / f32(across) * math.TAU, f32(i / across) / f32(around) * math.TAU
		// With bumps, as a smooth surface would be too simple.
		small     := 1 + 0.1 * math.sin(a * 7) * math.sin(b * 5)
		normals[i] = {math.cos(a) * math.cos(b), math.cos(a) * math.sin(b), math.sin(a)}
		p          = [3]f32{math.cos(b), math.sin(b), 0} * 3 + normals[i] * small
	}
	for y in 0..<around {
		for x in 0..<across {
			i := [4]u32{u32(y * across + x), u32(y * across + (x + 1) % across), u32((y + 1) % around * across + x), u32((y + 1) % around * across + (x + 1) % across)}
			for k in ([6]int{0, 2, 1, 1, 2, 3}) { append(&corners, Corner{i[k], normals[i[k]], 0, 1, 0}) }
		}
	}
	return {0, points, corners[:]}
}

// Any selection by projected error must be a closed surface: each edge belongs to two triangles, with opposite directions.
@(test)
test_clusters_are_closed :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	defer free_all(context.temp_allocator)
	piece := torus(96, 160)
	mesh  := _clusters_make({piece}, 0)
	last  := max(int)
	for level in 0..<10 {
		// Views from different directions, with a tolerance that increases with the distance.
		eye      := [3]f32{f32(level) - 4, 5 - f32(level), 3} * 10
		accuracy := math.pow(f32(3), f32(level)) * 2e-6
		if level == 0 { accuracy = 0 }
		shown :: proc(e: Cluster_Error, eye: [3]f32, accuracy: f32) -> bool { // the error is visible
			return e.error > max(linalg.distance(e.center, eye) - e.radius, 0.1) * accuracy
		}
		edges := make(map[[2]u32]int)
		count := 0
		for c in mesh.clusters {
			if shown(c.own, eye, accuracy) || !shown(c.parent, eye, accuracy) { continue }
			count += len(c.triangles)
			testing.expect(t, len(c.triangles) <= MOST_TRIANGLES)
			for triangle in c.triangles { for corner, k in triangle { edges[{corner.point, triangle[(k + 1) % 3].point}] += 1 } }
		}
		open := 0
		for edge, n in edges { if edges[edge.yx] != n { open += 1 } }
		testing.expect_value(t, open, 0)
		if level == 0 { testing.expect_value(t, count, 2 * 96 * 160) }
		testing.expect(t, count > 0 && count <= last)
		last = count
	}
	testing.expect(t, last < 100)
	for c in mesh.clusters { testing.expect(t, c.parent.error >= c.own.error) }
}
