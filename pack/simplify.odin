package pack

import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:slice"

/*
Fewer triangles for the same shape, as nobody sees the details of something that is far away.

This removes one point at a time: it moves to one of its neighbors, and the triangles between those two disappear. What matters is the order. Each
point remembers the planes of all triangles that it was a part of. How far it would end up from those, squared, says how much the shape changes, and
the cheapest one goes first. A sum of squared distances to any number of planes fits in 10 numbers, a "quadric". By Garland and Heckbert, 1997.

Points only move to where another one was, so the images on the triangles stay right without calculating anything new. Scans of real things are
different: there, nearly each triangle has its own piece of the image. When only such borders are left, we allow that they no longer match exactly.
*/
@(private)
_simplify :: proc(piece: Piece, triangles: int) -> Piece {
	Triangle  :: [3]Corner
	Candidate :: struct { cost: f32, from, to: u32 }

	points  := piece.points
	all     := slice.clone(slice.reinterpret([]Triangle, piece.corners))
	count   := len(all)
	if count <= triangles { return piece }

	starts  := make([]u32, len(points) + 1)
	around  := make([]u32, count * 3) // the triangles around each point, from `starts` of that point
	planes  := make([]Quadric, len(points))
	locked  := make([]bool, len(points))
	costs   := make([dynamic]Candidate, 0, count * 3)
	defer { delete(starts); delete(around); delete(planes); delete(locked); delete(costs) }

	// How many triangles have both of these points.
	shared :: proc(all: []Triangle, around: []u32, from, to: u32) -> (n: int) {
		for t in around {
			for c in all[t] { if c.point == to { n += 1 } }
		}
		return
	}

	patience := f32(1.5) // how much worse than expected the last one of a pass can be
	stretch  := false    // see `_collapse`
	for pass := 0; count > triangles; pass += 1 {
		// Which triangles are around each point.
		slice.zero(starts)
		for t in all[:count] { for c in t { starts[c.point + 1] += 1 } }
		for i in 1..<len(starts) { starts[i] += starts[i - 1] }
		for t, i in all[:count] {
			for c in t {
				around[starts[c.point]] = u32(i)
				starts[c.point] += 1
			}
		}
		#reverse for &s, i in starts { s = starts[i - 1] if i > 0 else 0 }

		if pass == 0 {
			for t in all[:count] {
				a, b, c := points[t[0].point], points[t[1].point], points[t[2].point]
				normal  := linalg.cross(b - a, c - a) // as long as twice the area, so large triangles count more
				area    := linalg.length(normal)
				if area < 1e-12 { continue }
				normal /= area
				q := plane_quadric(normal, a, area)
				for corner, k in t {
					planes[corner.point] += q
					// At an open edge, such as that of a leaf, nothing else holds the outline.
					next := t[(k + 1) % 3].point
					if shared(all[:count], around[starts[corner.point]:starts[corner.point + 1]], corner.point, next) == 1 {
						edge := points[next] - points[corner.point]
						size := linalg.length(edge)
						if size < 1e-9 { continue }
						wall := plane_quadric(linalg.normalize(linalg.cross(edge, normal)), points[next], size * size * 2)
						planes[corner.point] += wall
						planes[next]         += wall
					}
				}
			}
		}

		clear(&costs)
		for t in all[:count] {
			for corner, k in t {
				a, b := corner.point, t[(k + 1) % 3].point
				n    := shared(all[:count], around[starts[a]:starts[a + 1]], a, b)
				if n > 2 { continue }
				if n == 2 && a > b { continue } // the other triangle does this one
				q := planes[a] + planes[b]
				append(&costs, Candidate{f32(quadric_at(q, points[b])), a, b}, Candidate{f32(quadric_at(q, points[a])), b, a})
			}
		}
		slice.sort_by(costs[:], proc(a, b: Candidate) -> bool {
			return a.cost < b.cost if a.cost != b.cost else a.from < b.from if a.from != b.from else a.to < b.to
		})
		if len(costs) == 0 { break }

		// Each point only once per pass, so towards the end of the list there are bad ones. Leave those for the next pass, with new costs.
		wanted  := (count - triangles + 1) / 2
		highest := costs[min(wanted, len(costs) - 1)].cost * patience
		slice.zero(locked)
		removed := 0
		for c in costs {
			if removed >= count - triangles || (c.cost > highest && removed > 0) { break }
			if locked[c.from] || locked[c.to] { continue }
			ring := around[starts[c.from]:starts[c.from + 1]]
			gone := _collapse(all, points, ring, c.from, c.to, stretch) or_continue
			planes[c.to] += planes[c.from]
			locked[c.from], locked[c.to] = true, true
			removed += gone
		}
		if removed == 0 && stretch && patience > 1e6 { break }
		if removed < count / 50 {
			if patience > 10 { stretch = true }
			patience *= 4
		}

		kept := 0
		for t in all[:count] {
			if t[0].point == t[1].point { continue } // how `_collapse` marks them
			all[kept] = t
			kept += 1
		}
		count = _drop_flat(all[:kept])
	}
	return {piece.material, points, slice.reinterpret([]Corner, all[:count])}
}

// A thin branch ends up flat: two triangles with the same points, one for each side. Without those, it gets shorter and disappears into the
// thicker one that it grows from. If they stayed, a tree would be only those at the end. Returns how many triangles are left, at the start of `all`.
@(private="file")
_drop_flat :: proc(all: [][3]Corner) -> (count: int) {
	key :: proc(t: [3]Corner) -> [3]u32 {
		k := [3]u32{t[0].point, t[1].point, t[2].point}
		slice.sort(k[:])
		return k
	}
	// Which way around: whether the points are in the same order as in the key.
	forward :: proc(t: [3]Corner, k: [3]u32) -> int {
		for c, i in t { if c.point == k[0] { return 1 if t[(i + 1) % 3].point == k[1] else -1 } }
		return 0
	}
	sides := make(map[[3]u32]int, len(all))
	defer delete(sides)
	for t in all {
		k := key(t)
		sides[k] += forward(t, k)
	}
	for t in all {
		k    := key(t)
		left := &sides[k]
		side := forward(t, k)
		if left^ * side <= 0 { continue } // it has another side
		left^ -= side
		all[count] = t
		count += 1
	}
	return
}

// Moves the point `from` to `to`, unless that would break something. `ring` are the triangles around it. With `stretch`, a triangle can use the
// part of the image that is next to its own.
@(private="file")
_collapse :: proc(all: [][3]Corner, points: [][3]f32, ring: []u32, from, to: u32, stretch: bool) -> (removed: int, ok: bool) {
	find :: proc(t: [3]Corner, point: u32) -> int {
		for c, k in t { if c.point == point { return k } }
		return -1
	}
	// What a corner at `from` becomes. Where the image has a seam, points have several places in it, and each must go along its own side.
	Move :: struct { from, to: Corner }
	moves: [dynamic; 8]Move
	others, open := 0, 0
	for t in ring {
		a, b := find(all[t], from), find(all[t], to)
		if a < 0 { continue }
		others += 1
		if b < 0 { continue }
		if len(moves) == cap(moves) { return }
		append(&moves, Move{all[t][a], all[t][b]})
	}
	if len(moves) == 0 { return }
	for t in ring {
		a := find(all[t], from)
		if a < 0 { continue }
		for step in 1..=2 {
			other, count := all[t][(a + step) % 3].point, 0
			for u in ring { if find(all[u], from) >= 0 && find(all[u], other) >= 0 { count += 1 } }
			if count == 1 { open += 1 }
		}
	}
	if open > 0 && len(moves) != 1 { return } // it's on an open edge, but wouldn't move along it, so the outline would shrink
	if others <= len(moves) && open == 0 { return } // nothing would be left of it

	changed: [dynamic; 64][3]Corner
	for t in ring {
		triangle := all[t]
		a := find(triangle, from)
		if a < 0 || find(triangle, to) >= 0 { continue }
		if len(changed) == cap(changed) { return }
		best := math.inf_f32(-1)
		moved := triangle
		for m in moves {
			if m.from.uv != triangle[a].uv { continue }
			if same := linalg.dot(m.from.normal, triangle[a].normal); same > best { best, moved[a] = same, m.to }
		}
		if best == math.inf_f32(-1) {
			if !stretch { return }
			moved[a] = _corner_at(points, triangle, to)
		}

		normal :: proc(points: [][3]f32, t: [3]Corner) -> [3]f32 {
			return linalg.cross(points[t[1].point] - points[t[0].point], points[t[2].point] - points[t[0].point])
		}
		before, after := normal(points, triangle), normal(points, moved)
		if linalg.dot(before, after) <= 0.2 * linalg.length(before) * linalg.length(after) { return } // it would turn over
		append(&changed, moved)
	}
	n := 0
	for t in ring {
		if find(all[t], from) < 0 { continue }
		if find(all[t], to) >= 0 {
			all[t][1].point = all[t][0].point
			all[t][2].point = all[t][0].point
			removed += 1
		} else {
			all[t] = changed[n]
			n += 1
		}
	}
	return removed, true
}

// What a corner of this triangle would be if the point was a part of it: the same image goes on.
@(private="file")
_corner_at :: proc(points: [][3]f32, t: [3]Corner, point: u32) -> Corner {
	a := points[t[0].point]
	u, v, p := points[t[1].point] - a, points[t[2].point] - a, points[point] - a
	uu, uv, vv := linalg.dot(u, u), linalg.dot(u, v), linalg.dot(v, v)
	pu, pv     := linalg.dot(p, u), linalg.dot(p, v)
	area := uu * vv - uv * uv
	if area <= 1e-12 * uu * vv { return {point, t[0].normal, t[0].uv} }
	// Thin triangles would go very far.
	x, y := clamp((pu * vv - pv * uv) / area, -2, 3), clamp((pv * uu - pu * uv) / area, -2, 3)
	return {
		point  = point,
		normal = t[0].normal + (t[1].normal - t[0].normal) * x + (t[2].normal - t[0].normal) * y,
		uv     = t[0].uv + (t[1].uv - t[0].uv) * x + (t[2].uv - t[0].uv) * y,
	}
}

// Sums of a², ab, ac, ad, b², bc, bd, c², cd and d² of planes ax + by + cz + d = 0.
@(private="file") Quadric :: [10]f64

@(private="file")
plane_quadric :: proc(normal, point: [3]f32, weight: f32) -> Quadric {
	a, b, c := f64(normal.x), f64(normal.y), f64(normal.z)
	d := -(a * f64(point.x) + b * f64(point.y) + c * f64(point.z))
	return Quadric{a * a, a * b, a * c, a * d, b * b, b * c, b * d, c * c, c * d, d * d} * f64(weight)
}

@(private="file")
quadric_at :: proc(q: Quadric, p: [3]f32) -> f64 {
	x, y, z := f64(p.x), f64(p.y), f64(p.z)
	return max(q[0] * x * x + 2 * q[1] * x * y + 2 * q[2] * x * z + 2 * q[3] * x + q[4] * y * y + 2 * q[5] * y * z + 2 * q[6] * y +
	           q[7] * z * z + 2 * q[8] * z + q[9], 0)
}

@(private="file")
Island :: struct {
	first, count: int, // triangles
	area:         f32,
	order:        f32, // for `_simplify_leaves`
}

// Sorts the triangles so that those that are connected come after each other: one branch, or one leaf.
@(private="file")
_islands :: proc(piece: Piece) -> (sorted: Piece, islands: []Island) {
	root :: proc(parents: []u32, i: u32) -> u32 {
		i := i
		for parents[i] != i {
			parents[i] = parents[parents[i]]
			i = parents[i]
		}
		return i
	}
	parents := make([]u32, len(piece.points))
	defer delete(parents)
	for &p, i in parents { p = u32(i) }
	for t := 0; t < len(piece.corners); t += 3 {
		a := root(parents, piece.corners[t].point)
		for k in 1..=2 { parents[root(parents, piece.corners[t + k].point)] = a }
	}

	list    := make([dynamic]Island)
	numbers := make(map[u32]int)
	defer delete(numbers)
	for t := 0; t < len(piece.corners); t += 3 {
		r := root(parents, piece.corners[t].point)
		n, found := numbers[r]
		if !found {
			n = len(list)
			numbers[r] = n
			append(&list, Island{})
		}
		list[n].count += 1
		list[n].area  += _area(piece, t)
	}
	first := 0
	for &i in list {
		i.first = first
		first  += i.count
		i.count = 0
	}
	corners := make([]Corner, len(piece.corners))
	for t := 0; t < len(piece.corners); t += 3 {
		i := &list[numbers[root(parents, piece.corners[t].point)]]
		copy(corners[(i.first + i.count) * 3:], piece.corners[t:][:3])
		i.count += 1
	}
	return {piece.material, piece.points, corners}, list[:]
}

// Of the triangle that starts at `corner`.
@(private)
_area :: proc(piece: Piece, corner: int) -> f32 {
	a, b, c := piece.points[piece.corners[corner].point], piece.points[piece.corners[corner + 1].point], piece.points[piece.corners[corner + 2].point]
	return linalg.length(linalg.cross(b - a, c - a)) / 2
}

@(private="file")
_pick :: proc(piece: Piece, islands: []Island) -> Piece {
	corners := make([dynamic]Corner)
	for i in islands { append(&corners, ..piece.corners[i.first * 3:][:i.count * 3]) }
	return {piece.material, piece.points, corners[:]}
}

// Trunks and branches: without the smallest branches, as each needs some triangles, and then with simpler shapes.
@(private)
_simplify_solid :: proc(piece: Piece, triangles: int) -> Piece {
	LEAST :: 16 // for a branch
	if len(piece.corners) / 3 <= triangles { return piece }
	sorted, islands := _islands(piece)
	slice.sort_by(islands, proc(a, b: Island) -> bool { return a.area > b.area if a.area != b.area else a.first < b.first })
	return _simplify(_pick(sorted, islands[:min(max(triangles / LEAST, 1), len(islands))]), triangles)
}

// Leaves: flat cards with an image of many needles or leaves. Leave some out, and make the others larger, so that the tree looks as full as before.
@(private)
_simplify_leaves :: proc(piece: Piece, triangles: int) -> Piece {
	LEAST   :: 4 // for a card
	LARGEST :: 4 // times
	if len(piece.corners) / 3 <= triangles { return piece }
	sorted, islands := _islands(piece)

	// Thin stems have many triangles, and nobody sees them.
	density :: proc(i: Island) -> f32 { return i.area / f32(i.count) }
	slice.sort_by(islands, proc(a, b: Island) -> bool { return density(a) > density(b) if density(a) != density(b) else a.first < b.first })
	least := density(islands[len(islands) / 2]) * 0.1
	for density(islands[len(islands) - 1]) < least { islands = islands[:len(islands) - 1] }

	// Which ones stay is random, but one with twice the area is twice as likely to. Then they still are where most of the leaves were.
	state := rand.create(1) // always the same tree
	context.random_generator = rand.default_random_generator(&state)
	for &i in islands { i.order = math.ln(max(rand.float32(), 1e-9)) / max(i.area, 1e-9) }
	slice.sort_by(islands, proc(a, b: Island) -> bool { return a.order > b.order if a.order != b.order else a.first < b.first })
	before, after: f32
	for i in islands { before += i.area }
	simple := _simplify(_pick(sorted, islands[:min(len(islands), max(triangles / LEAST, 1))]), triangles)
	for t := 0; t < len(simple.corners); t += 3 { after += _area(simple, t) }
	larger := min(math.sqrt(before / max(after, 1e-9)), LARGEST)

	// From the middle of each.
	parts: []Island
	simple, parts = _islands(simple)
	points := slice.clone(simple.points)
	for p in parts {
		corners := simple.corners[p.first * 3:][:p.count * 3]
		middle: [3]f32
		for c in corners { middle += points[c.point] / f32(len(corners)) }
		for c in corners { points[c.point] = middle + (simple.points[c.point] - middle) * larger }
	}
	simple.points = points
	return simple
}
