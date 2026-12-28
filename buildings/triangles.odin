package buildings

/*
Polygon triangulation by ear clipping, for flat roofs. An ear is a vertex whose neighbors can be connected by an interior diagonal. Every simple
polygon has at least one, and clipping it leaves a smaller simple polygon.

Holes are first connected to the outer ring by bridge edges, which results in a single ring that traverses each bridge twice.

`corners` contains the outer ring, counterclockwise, followed by the holes, clockwise. `ends` contains the end offset of each ring. Returns 3
indices per triangle, counterclockwise. Self-intersecting input produces an approximate result, but always terminates.
*/
@(require_results)
triangulate :: proc(corners: [][2]i32, ends: []u32, allocator := context.allocator) -> []u32 {
	outline := make([dynamic]u32, 0, len(corners) + 2 * len(ends), context.temp_allocator)
	for i in 0..<ends[0] { append(&outline, i) }

	// Holes from right to left, so that each bridge only meets rings that are already connected.
	Yard :: struct { first, end, rightmost: u32 }
	yards := make([dynamic]Yard, 0, len(ends), context.temp_allocator)
	for end, i in ends[1:] {
		yard := Yard{ends[i], end, ends[i]}
		for c in yard.first..<yard.end { if corners[c].x > corners[yard.rightmost].x { yard.rightmost = c } }
		at := 0
		for at < len(yards) && corners[yards[at].rightmost].x >= corners[yard.rightmost].x { at += 1 }
		inject_at(&yards, at, yard)
	}
	for yard in yards {
		bridge, found := find_bridge(corners, outline[:], corners[yard.rightmost])
		if !found { continue } // not inside the outer ring, so ignored
		added := make([dynamic]u32, 0, yard.end - yard.first + 2, context.temp_allocator)
		size  := yard.end - yard.first
		for i in 0..=size { append(&added, yard.first + (yard.rightmost - yard.first + i) % size) }
		append(&added, outline[bridge])
		inject_at(&outline, bridge + 1, ..added[:])
	}

	n := len(outline)
	if n < 3 { return nil }
	triangles := make([dynamic]u32, 0, (n - 2) * 3, allocator)
	next, last := make([]int, n, context.temp_allocator), make([]int, n, context.temp_allocator)
	for i in 0..<n { next[i], last[i] = (i + 1) % n, (i + n - 1) % n }
	at, tried := 0, 0
	for left := n; left > 2; {
		a, b, c := outline[last[at]], outline[at], outline[next[at]]
		turn    := cross(corners[a], corners[b], corners[c])
		// No ear found in a full pass, so the polygon is self-intersecting. Clip any vertex, to guarantee termination.
		if turn == 0 || tried > left || turn > 0 && is_ear(corners, outline[:], next, last, at) {
			if turn > 0 { append(&triangles, a, b, c) }
			next[last[at]], last[next[at]] = next[at], last[at]
			left -= 1
			tried = 0
			at    = next[next[at]] // skips one vertex, to avoid a fan of sliver triangles
			continue
		}
		at     = next[at]
		tried += 1
	}
	return triangles[:]
}

// Twice the signed area. Positive for a left turn at `b`.
@(private="file")
cross :: proc(a, b, c: [2]i32) -> i64 {
	return (i64(b.x) - i64(a.x)) * (i64(c.y) - i64(a.y)) - (i64(b.y) - i64(a.y)) * (i64(c.x) - i64(a.x))
}

@(private="file")
is_ear :: proc(corners: [][2]i32, outline: []u32, next, last: []int, at: int) -> bool {
	a, b, c := last[at], at, next[at]
	p, q, r := corners[outline[a]], corners[outline[b]], corners[outline[c]]
	for i := next[c]; i != a; i = next[i] {
		s := corners[outline[i]]
		if s == p || s == q || s == r { continue } // coincident vertices of a bridge
		if cross(p, q, s) >= 0 && cross(q, r, s) >= 0 && cross(r, p, s) >= 0 { return false }
	}
	return true
}

// The vertex of the outer ring that is visible from the rightmost vertex of a hole, as the bridge end point.
@(private="file")
find_bridge :: proc(corners: [][2]i32, outline: []u32, from: [2]i32) -> (bridge: int, found: bool) {
	// Cast a horizontal ray to the nearest edge.
	x := max(f64)
	for a, i in outline {
		j    := (i + 1) % len(outline)
		p, q := corners[a], corners[outline[j]]
		if p.y > from.y || q.y < from.y || p.y == q.y { continue } // only upward edges, which have the interior on their left
		hit := f64(p.x) + f64(from.y - p.y) / f64(q.y - p.y) * f64(q.x - p.x)
		if hit >= f64(from.x) && hit < x {
			x, found = hit, true
			bridge = i if p.x > q.x else j
		}
	}
	if !found { return }

	// The rightmost end point of that edge. If other vertices occlude it, the one with the smallest angle to the ray.
	wall  := corners[outline[bridge]]
	best  := max(f64)
	low   := [2]f64{f64(from.x), f64(from.y)}
	slope := abs(f64(wall.y) - low.y) / max(f64(wall.x) - low.x, 1e-9)
	for a, i in outline {
		p := corners[a]
		if i == bridge || p.x < from.x || p.x > wall.x || (p.y > from.y) != (wall.y > from.y) && p.y != from.y { continue }
		// Inside the triangle of hole vertex, intersection and end point.
		if wall.y != from.y {
			edge := x + (f64(p.y) - low.y) / (f64(wall.y) - low.y) * (f64(wall.x) - x)
			if f64(p.x) > edge || abs(f64(p.y) - low.y) > slope * (f64(p.x) - low.x) + 1e-9 { continue }
		} else if p.y != from.y { continue }
		flat := abs(f64(p.y) - low.y) / max(f64(p.x) - low.x, 1e-9)
		// Bridge vertices are duplicated: select the copy whose interior angle contains the hole.
		if flat < best && sees(corners, outline, i, from) { best, bridge = flat, i }
	}
	if best == max(f64) && !sees(corners, outline, bridge, from) {
		for a, i in outline { if corners[a] == wall && sees(corners, outline, i, from) { return i, true } }
	}
	return
}

// Whether a point lies within the interior angle at this vertex.
@(private="file")
sees :: proc(corners: [][2]i32, outline: []u32, at: int, point: [2]i32) -> bool {
	n := len(outline)
	a, b, c := corners[outline[(at + n - 1) % n]], corners[outline[at]], corners[outline[(at + 1) % n]]
	if cross(a, b, c) >= 0 { return cross(a, b, point) >= 0 && cross(b, c, point) >= 0 }
	return cross(a, b, point) >= 0 || cross(b, c, point) >= 0
}
