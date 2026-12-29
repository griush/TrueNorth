package pack

import "core:math"
import "core:math/linalg"
import "core:slice"

/*
Continuous LOD for solid meshes, following Nanite (Karis et al., 2021).

The mesh is divided into clusters of up to 128 triangles. Groups of adjacent clusters are then simplified together to half of their triangles, with
the vertices on the group boundary fixed, and divided into clusters again. This repeats until one small cluster per remaining material is left. The result is a
directed acyclic graph: at any point of the surface, detail can be selected independently, without cracks, as the boundary of a group is identical before
and after its simplification.

All materials share one graph, but each cluster has a single one.

Every cluster stores the geometric error of its own simplification, and that of the group which replaces it. The renderer draws the clusters whose own
error is invisible, but that of the replacement is not. This test is local, so it needs no traversal. See shaders/props.slang.
*/
Cluster :: struct #packed {
	center:         [3]f32, // bounding sphere, for culling
	radius:         f32,
	own, parent:    Cluster_Error,
	part:           u32, // index into the parts of the model, for the material and UV range
	first_vertex:   u32,
	first_triangle: u32,
	counts:         u32, // vertices, and triangles << 16
}

// The sphere contains the surface that the error applies to, and those of all finer levels, so the projected error increases with every level.
Cluster_Error :: struct #packed {
	center: [3]f32,
	radius: f32,
	error:  f32, // m
}

MOST_TRIANGLES :: 128 // per cluster
MOST_VERTICES  :: 256 // likewise. Triangles store 8-bit indices.
NO_PARENT      :: 1e30 // error above the coarsest level

@(private="file") Triangle :: [3]Corner

// Clusters that aren't part of a group yet.
@(private="file")
Active :: struct {
	triangles: []Triangle,
	own:       Cluster_Error,
}

@(private)
Cluster_Mesh :: struct {
	points:    [][3]f32,
	clusters:  []struct { triangles: []Triangle, own, parent: Cluster_Error },
}

// `finest` is the size of details in meters that are omitted entirely.
@(private)
_clusters_make :: proc(pieces: []Piece, finest: f32) -> Cluster_Mesh {
	// Vertices are shared across pieces.
	points: [dynamic][3]f32
	all:    [dynamic]Triangle
	known := make(map[[3]f32]u32)
	defer delete(known)
	for piece in pieces {
		for t := 0; t < len(piece.corners); t += 3 {
			triangle: Triangle
			for &c, k in triangle {
				c = piece.corners[t + k]
				c.material = piece.material
				p := piece.points[c.point]
				number, found := known[p]
				if !found {
					number = u32(len(points))
					append(&points, p)
					known[p] = number
				}
				c.point = number
			}
			if triangle[0].point != triangle[1].point && triangle[1].point != triangle[2].point && triangle[0].point != triangle[2].point { append(&all, triangle) }
		}
	}
	result: [dynamic]type_of(Cluster_Mesh{}.clusters[0])
	if len(all) == 0 { return {points[:], nil} }
	start := all[:]
	if finest > 0 { start, _ = _reduce(points[:], start, nil, 0, finest) }

	GROUP  :: 8  // clusters
	LEAST  :: 12 // triangles of the coarsest level
	active: [dynamic]Active
	split_triangles(points[:], start, {}, &active)
	for &a in active { a.own = sphere_of(points[:], a.triangles) }
	owner := make([]int, len(points)) // group + 1, or -1 on the boundary between groups
	defer delete(owner)
	for len(active) > 0 {
		groups := group_clusters(points[:], active[:], GROUP)
		slice.zero(owner)
		for group, g in groups { for index in group { for t in active[index].triangles { 
			for c in t { if owner[c.point] == 0 { owner[c.point] = g + 1 } else if owner[c.point] != g + 1 { owner[c.point] = -1 } }
		} } }

		next: [dynamic]Active
		progress := false
		for group in groups {
			merged: [dynamic]Triangle
			for index in group { append(&merged, ..active[index].triangles) }
			reduced: []Triangle
			worse: f32
			if len(merged) > LEAST { reduced, worse = _reduce(points[:], merged[:], owner, max(len(merged) / 2, LEAST / 2), math.INF_F32) }
			if reduced == nil || len(reduced) * 20 > len(merged) * 17 {
				for index in group { append(&next, active[index]) } // again with other boundaries
				continue
			}
			progress = true
			parent: Cluster_Error
			for index, k in group {
				a := active[index]
				parent = merge_spheres(parent, a.own) if k > 0 else a.own
				parent = merge_spheres(parent, sphere_of(points[:], a.triangles))
			}
			for index in group { parent.error = max(parent.error, active[index].own.error) }
			parent.error += worse
			for index in group { append(&result, type_of(result[0]){active[index].triangles, active[index].own, parent}) }
			split_triangles(points[:], reduced, parent, &next)
		}
		if !progress {
			for a in next { append(&result, type_of(result[0]){a.triangles, a.own, {a.own.center, a.own.radius, NO_PARENT}}) }
			break
		}
		active = next
	}
	return {points[:], result[:]}
}

/*
Divides clusters into groups of up to `most`. Pairs with the most vertices in common are joined first. The boundaries that were fixed in the previous
round have the most vertices, so they become interior, and can be simplified. Separate components are joined by proximity.
*/
@(private="file")
group_clusters :: proc(points: [][3]f32, active: []Active, most: int) -> [][]int {
	root :: proc(parents: []int, i: int) -> int {
		i := i
		for parents[i] != i { parents[i] = parents[parents[i]]; i = parents[i] }
		return i
	}
	parents, sizes := make([]int, len(active)), make([]int, len(active))
	users  := make(map[u32][dynamic; 8]int) // clusters per vertex
	common := make(map[[2]int]int)
	defer { delete(parents); delete(sizes); delete(users); delete(common) }
	for a, i in active {
		parents[i], sizes[i] = i, 1
		for t in a.triangles {
			for c in t {
				list := users[c.point]
				if slice.contains(list[:], i) || len(list) == cap(list) { continue }
				for other in list { common[{other, i}] += 1 }
				append(&list, i)
				users[c.point] = list
			}
		}
	}
	Pair :: struct { count: int, a, b: int }
	pairs := make([dynamic]Pair, 0, len(common))
	defer delete(pairs)
	for pair, count in common { append(&pairs, Pair{count, pair.x, pair.y}) }
	slice.sort_by(pairs[:], proc(a, b: Pair) -> bool { return a.count > b.count if a.count != b.count else a.a < b.a if a.a != b.a else a.b < b.b })
	for p in pairs {
		a, b := root(parents, p.a), root(parents, p.b)
		if a == b || sizes[a] + sizes[b] > most { continue }
		parents[b] = a
		sizes[a]  += sizes[b]
	}

	// Along a space-filling curve.
	low, high: [3]f32 = math.INF_F32, -math.INF_F32
	for a in active { low, high = linalg.min(low, a.own.center), linalg.max(high, a.own.center) }
	Item :: struct { key: u64, index: int }
	order := make([dynamic]Item)
	defer delete(order)
	for a, i in active { if root(parents, i) == i { append(&order, Item{curve_key(sphere_of(points, a.triangles).center, low, high), i}) } }
	slice.sort_by(order[:], proc(a, b: Item) -> bool { return a.key < b.key if a.key != b.key else a.index < b.index })
	for i in 1..<len(order) {
		a, b := root(parents, order[i - 1].index), order[i].index
		if sizes[a] + sizes[b] > most { continue }
		parents[b] = a
		sizes[a]  += sizes[b]
	}

	numbers := make([]int, len(active)) // group of each root, plus 1
	defer delete(numbers)
	groups := make([dynamic][dynamic]int)
	for _, i in active {
		number := &numbers[root(parents, i)]
		if number^ == 0 {
			append(&groups, [dynamic]int{})
			number^ = len(groups)
		}
		append(&groups[number^ - 1], i)
	}
	result := make([][]int, len(groups))
	for g, i in groups { result[i] = g[:] }
	return result
}

// Recursive median split, into full clusters where possible.
@(private="file")
split_triangles :: proc(points: [][3]f32, all: []Triangle, own: Cluster_Error, out: ^[dynamic]Active) {
	if len(all) == 0 { return }
	for t in all[1:] {
		if t[0].material == all[0][0].material { continue }
		parts: [2][dynamic]Triangle
		for u in all { append(&parts[int(u[0].material != all[0][0].material)], u) }
		for part in parts { split_triangles(points, part[:], own, out) }
		return
	}
	if len(all) <= MOST_TRIANGLES && corner_count(all) <= MOST_VERTICES {
		append(out, Active{all, own})
		return
	}
	middle :: proc(points: [][3]f32, t: Triangle) -> [3]f32 { return (points[t[0].point] + points[t[1].point] + points[t[2].point]) / 3 }
	low, high: [3]f32 = math.INF_F32, -math.INF_F32
	for t in all { low, high = linalg.min(low, middle(points, t)), linalg.max(high, middle(points, t)) }
	size := high - low
	axis := 0 if size.x >= size.y && size.x >= size.z else 1 if size.y >= size.z else 2
	Item :: struct { at: f32, index: int }
	order := make([]Item, len(all))
	defer delete(order)
	for t, i in all { order[i] = {middle(points, t)[axis], i} }
	slice.sort_by(order, proc(a, b: Item) -> bool { return a.at < b.at if a.at != b.at else a.index < b.index })
	sorted := make([]Triangle, len(all))
	for item, i in order { sorted[i] = all[item.index] }
	half := len(all) / 2
	if len(all) > MOST_TRIANGLES { half = max((len(all) + MOST_TRIANGLES - 1) / MOST_TRIANGLES / 2, 1) * MOST_TRIANGLES }
	split_triangles(points, sorted[:half], own, out)
	split_triangles(points, sorted[half:], own, out)
}

@(private="file")
corner_count :: proc(all: []Triangle) -> int {
	known := make(map[Corner]struct{}, len(all) * 3)
	defer delete(known)
	for t in all { for c in t { known[c] = {} } }
	return len(known)
}

@(private)
sphere_of :: proc(points: [][3]f32, all: [][3]Corner) -> (s: Cluster_Error) {
	low, high: [3]f32 = math.INF_F32, -math.INF_F32
	for t in all { for c in t { low, high = linalg.min(low, points[c.point]), linalg.max(high, points[c.point]) } }
	s.center = (low + high) / 2
	for t in all { for c in t { s.radius = max(s.radius, linalg.distance(s.center, points[c.point])) } }
	return
}

@(private="file")
merge_spheres :: proc(a, b: Cluster_Error) -> Cluster_Error {
	away := linalg.distance(a.center, b.center)
	if away + b.radius <= a.radius { return a }
	if away + a.radius <= b.radius { return b }
	radius := (away + a.radius + b.radius) / 2
	return {a.center + (b.center - a.center) * ((radius - a.radius) / away), radius * 1.0001, a.error}
}

// Morton order.
@(private="file")
curve_key :: proc(p, low, high: [3]f32) -> (key: u64) {
	at := linalg.max(p - low, [3]f32{}) / max(high.x - low.x, high.y - low.y, high.z - low.z, 1e-6) * 1023
	at  = linalg.min(at, [3]f32{1023, 1023, 1023})
	for bit in uint(0)..<10 { for axis in uint(0)..<3 { key |= u64(u32(at[axis]) >> bit & 1) << (bit * 3 + axis) } }
	return
}

/*
Simplifies to about `target` triangles, or until the error would exceed `most`. Returns the error in meters. Vertices with a negative `owner` don't move.
Same principle as `_simplify`, but the error is a distance. Separate components are removed once the error exceeds the distance of their surface to that of the larger ones, such as
the height of a flange or a bolt above the surface it is mounted on.
*/
@(private)
_reduce :: proc(points: [][3]f32, triangles: []Triangle, owner: []int, target: int, most: f32) -> (result: []Triangle, error: f32) {
	Candidate :: struct { cost: f32, from, to: u32 }
	// Compact numbering, as the group is a small part of the mesh.
	local: [dynamic][3]f32
	fixed: [dynamic]bool
	back:  [dynamic]u32
	names := make(map[u32]u32)
	all   := make([]Triangle, len(triangles))
	defer { delete(local); delete(fixed); delete(back); delete(names) }
	for t, i in triangles {
		all[i] = t
		for &c in all[i] {
			number, found := names[c.point]
			if !found {
				number = u32(len(local))
				names[c.point] = number
				append(&local, points[c.point])
				append(&fixed, owner != nil && owner[c.point] < 0)
				append(&back, c.point)
			}
			c.point = number
		}
	}
	count   := len(all)
	n       := len(local)
	starts  := make([]u32, n + 1)
	around  := make([]u32, count * 3)
	// Of the adjacent faces, and of the open edges. Separate, as the error is a mean: large faces would hide a shift of the edge.
	planes, walls         := make([]Quadric, n), make([]Quadric, n)
	weights, wall_weights := make([]f64, n), make([]f64, n)
	locked  := make([]bool, n)
	parents := make([]u32, n)
	costs   := make([dynamic]Candidate, 0, count * 3)
	defer { delete(starts); delete(around); delete(planes); delete(walls); delete(weights); delete(wall_weights); delete(locked); delete(parents); delete(costs) }

	adjacency :: proc(all: []Triangle, starts, around: []u32) {
		slice.zero(starts)
		for t in all { for c in t { starts[c.point + 1] += 1 } }
		for i in 1..<len(starts) { starts[i] += starts[i - 1] }
		for t, i in all { for c in t { around[starts[c.point]] = u32(i); starts[c.point] += 1 } }
		#reverse for &s, i in starts { s = starts[i - 1] if i > 0 else 0 }
	}
	shared :: proc(all: []Triangle, around: []u32, to: u32) -> (n: int) {
		for t in around { for c in all[t] { if c.point == to { n += 1 } } }
		return
	}
	root :: proc(parents: []u32, i: u32) -> u32 {
		i := i
		for parents[i] != i { parents[i] = parents[parents[i]]; i = parents[i] }
		return i
	}

	adjacency(all, starts, around)
	size: f32
	for t in all {
		a, b, c := local[t[0].point], local[t[1].point], local[t[2].point]
		normal  := linalg.cross(b - a, c - a)
		area    := linalg.length(normal)
		size     = max(size, linalg.distance(a, local[0]))
		if area < 1e-12 { continue }
		normal /= area
		q := plane_quadric(normal, a, area)
		for corner, k in t {
			planes[corner.point]  += q
			weights[corner.point] += f64(area)
			next := t[(k + 1) % 3].point
			if shared(all, around[starts[corner.point]:starts[corner.point + 1]], next) != 1 { continue }
			edge   := local[next] - local[corner.point]
			length := linalg.length(edge)
			if length < 1e-9 { continue }
			wall := plane_quadric(linalg.normalize(linalg.cross(edge, normal)), local[next], length * length)
			for p in ([2]u32{corner.point, next}) { walls[p] += wall; wall_weights[p] += f64(length * length) }
		}
	}

	// Cost of removing each component. Computed once, as components only shrink.
	removal := component_costs(local[:], all, parents, owner != nil)
	defer delete(removal)
	limit   := min(max(size * 1e-3, 1e-5), most)
	stretch := false
	for count > target {
		before := count
		// Separate components.
		{
			Part :: struct { low, high: [3]f32, count: int, fixed: bool }
			for &p, i in parents { p = u32(i) }
			for t in all[:count] { for k in 1..=2 { parents[root(parents, t[k].point)] = root(parents, t[0].point) } }
			parts := make(map[u32]Part)
			defer delete(parts)
			for t in all[:count] {
				r := root(parents, t[0].point)
				part := parts[r] or_else Part{math.INF_F32, -math.INF_F32, 0, false}
				for c in t {
					part.low, part.high = linalg.min(part.low, local[c.point]), linalg.max(part.high, local[c.point])
					part.fixed ||= fixed[c.point]
				}
				part.count += 1
				parts[r] = part
			}
			kept := 0
			for t in all[:count] {
				part := parts[root(parents, t[0].point)]
				cost := min(linalg.distance(part.low, part.high), removal[t[0].point])
				if !part.fixed && cost <= limit && (part.count < count || len(parts) > 1) {
					error = max(error, cost)
					continue
				}
				all[kept] = t
				kept += 1
			}
			if kept > 0 { count = kept }
		}

		adjacency(all[:count], starts, around)
		clear(&costs)
		for t in all[:count] {
			for corner, k in t {
				a, b := corner.point, t[(k + 1) % 3].point
				uses := shared(all[:count], around[starts[a]:starts[a + 1]], b)
				if uses > 2 || uses == 2 && a > b { continue }
				for pair in ([2][2]u32{{a, b}, {b, a}}) {
					if fixed[pair[0]] { continue }
					from, to := pair[0], local[pair[1]]
					cost     := f32(math.sqrt(max(quadric_at(planes[from], to) / max(weights[from], 1e-30), quadric_at(walls[from], to) / max(wall_weights[from], 1e-30))))
					if cost <= limit { append(&costs, Candidate{cost, pair[0], pair[1]}) }
				}
			}
		}
		slice.sort_by(costs[:], proc(a, b: Candidate) -> bool {
			return a.cost < b.cost if a.cost != b.cost else a.from < b.from if a.from != b.from else a.to < b.to
		})
		slice.zero(locked)
		removed := 0
		for c in costs {
			if count - removed <= target { break }
			if locked[c.from] || locked[c.to] { continue }
			ring := around[starts[c.from]:starts[c.from + 1]]
			gone := _collapse(all, local[:], ring, c.from, c.to, stretch) or_continue
			planes[c.to]  += planes[c.from]
			weights[c.to] += weights[c.from]
			walls[c.to]   += walls[c.from]
			wall_weights[c.to] += wall_weights[c.from]
			error = max(error, c.cost)
			// The attributes of all neighbors were read, so none of them may change in this pass.
			locked[c.from], locked[c.to] = true, true
			removed += gone
		}
		kept := 0
		for t in all[:count] {
			if t[0].point == t[1].point { continue }
			all[kept] = t
			kept += 1
		}
		count = _drop_flat(all[:kept])
		if count == 0 { return nil, 0 }

		if before - count < max(before / 50, 1) {
			if limit >= most || limit > size * 4 { break }
			if limit > size * 0.02 { stretch = true }
			limit = min(limit * 1.6, most)
		}
	}
	for &t in all[:count] { for &c in t { c.point = back[c.point] } }
	return all[:count], error
}

@(private="file") GAP :: 3 // a gap is at least twice as wide as the distance to its edges, and more visible than a shifted surface

// Per vertex, the error of removing its component: the largest distance of its surface to those with a larger area, scaled by GAP.
@(private="file")
component_costs :: proc(points: [][3]f32, all: []Triangle, parents: []u32, measured: bool) -> []f32 {
	root :: proc(parents: []u32, i: u32) -> u32 {
		i := i
		for parents[i] != i { parents[i] = parents[parents[i]]; i = parents[i] }
		return i
	}
	costs := make([]f32, len(points))
	for &c in costs { c = math.INF_F32 }
	if !measured { return costs }
	for &p, i in parents { p = u32(i) }
	for t in all { for k in 1..=2 { parents[root(parents, t[k].point)] = root(parents, t[0].point) } }

	Component :: struct { triangles: [dynamic]Triangle, area: f32, root: u32 }
	index := make(map[u32]int)
	list  := make([dynamic]Component)
	defer { for c in list { delete(c.triangles) }; delete(list); delete(index) }
	for t in all {
		r := root(parents, t[0].point)
		if r not_in index {
			index[r] = len(list)
			append(&list, Component{root = r})
		}
		c := &list[index[r]]
		append(&c.triangles, t)
		a := points[t[0].point]
		c.area += linalg.length(linalg.cross(points[t[1].point] - a, points[t[2].point] - a)) / 2
	}
	slice.sort_by(list[:], proc(a, b: Component) -> bool { return a.area > b.area if a.area != b.area else a.root < b.root })
	most := make([]f32, len(points)) // per root
	defer delete(most)
	for c, i in list {
		if i == 0 { most[c.root] = math.INF_F32; continue }
		// Only components that remain at this cost count, as chains would otherwise be removed together. Increased until that is the case.
		cost: f32
		for {
			worst: f32
			for t in c.triangles {
				corners := [3][3]f32{points[t[0].point], points[t[1].point], points[t[2].point]}
				// Includes the inside of large triangles, as their corners can touch other components.
				SAMPLES :: [7][3]f32{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}, {0.5, 0.5, 0}, {0, 0.5, 0.5}, {0.5, 0, 0.5}, {1.0 / 3, 1.0 / 3, 1.0 / 3}}
				for w in SAMPLES {
					p := corners[0] * w.x + corners[1] * w.y + corners[2] * w.z
					nearest := math.INF_F32
					search: for other in list[:i] {
						if most[other.root] <= cost { continue }
						for u in other.triangles {
							nearest = min(nearest, triangle_distance(p, points[u[0].point], points[u[1].point], points[u[2].point]))
							if nearest <= worst { break search } // no longer relevant
						}
					}
					worst = max(worst, nearest)
				}
			}
			if worst * GAP <= cost { break }
			cost = worst * GAP
		}
		most[c.root] = cost
	}
	for &c, i in costs { c = most[root(parents, u32(i))] }
	return costs
}

// Ericson, Real-Time Collision Detection.
@(private="file")
triangle_distance :: proc(p, a, b, c: [3]f32) -> f32 {
	ab, ac, ap := b - a, c - a, p - a
	d1, d2 := linalg.dot(ab, ap), linalg.dot(ac, ap)
	if d1 <= 0 && d2 <= 0 { return linalg.length(ap) }
	bp := p - b
	d3, d4 := linalg.dot(ab, bp), linalg.dot(ac, bp)
	if d3 >= 0 && d4 <= d3 { return linalg.length(bp) }
	vc := d1 * d4 - d3 * d2
	if vc <= 0 && d1 >= 0 && d3 <= 0 { return linalg.distance(p, a + ab * (d1 / max(d1 - d3, 1e-20))) }
	cp := p - c
	d5, d6 := linalg.dot(ab, cp), linalg.dot(ac, cp)
	if d6 >= 0 && d5 <= d6 { return linalg.length(cp) }
	vb := d5 * d2 - d1 * d6
	if vb <= 0 && d2 >= 0 && d6 <= 0 { return linalg.distance(p, a + ac * (d2 / max(d2 - d6, 1e-20))) }
	va := d3 * d6 - d5 * d4
	if va <= 0 && d4 - d3 >= 0 && d5 - d6 >= 0 { return linalg.distance(p, b + (c - b) * ((d4 - d3) / max((d4 - d3) + (d5 - d6), 1e-20))) }
	total := max(va + vb + vc, 1e-30)
	return linalg.distance(p, a + ab * (vb / total) + ac * (vc / total))
}

// Serializes a solid model. All materials share the vertex and triangle sections.
@(private)
_solid_model_make :: proc(model: Source_Model, materials: map[int]u32, options: Import_Options) -> []u8 {
	low, high: [3]f32 = math.INF_F32, -math.INF_F32
	order: [dynamic]int // materials
	for p in model.pieces {
		if !slice.contains(order[:], p.material) { append(&order, p.material) }
		for c in p.corners { low, high = linalg.min(low, p.points[c.point]), linalg.max(high, p.points[c.point]) }
	}
	header := Model_Header{low = low, size = linalg.max(high - low, [3]f32{1e-3, 1e-3, 1e-3})}

	vertices:  [dynamic]Vertex
	triangles: [dynamic]u32
	parts:     [dynamic]Part
	clusters:  [dynamic]Cluster
	uv_start :: proc(t: [3]Corner) -> [2]f32 { // textures wrap, so UVs are reduced to a small range
		return {math.floor(min(t[0].uv.x, t[1].uv.x, t[2].uv.x)), math.floor(min(t[0].uv.y, t[1].uv.y, t[2].uv.y))}
	}
	mesh := _clusters_make(model.pieces, options.finest)
	for material in order {
		uv_low, uv_high := [2]f32{math.INF_F32, math.INF_F32}, [2]f32{-math.INF_F32, -math.INF_F32}
		for c in mesh.clusters {
			for t in c.triangles {
				if t[0].material != material { continue }
				for k in t { uv_low, uv_high = linalg.min(uv_low, k.uv - uv_start(t)), linalg.max(uv_high, k.uv - uv_start(t)) }
			}
		}
		if uv_low.x > uv_high.x { uv_low, uv_high = 0, 1 }
		part := Part{material = materials[material], uv_low = uv_low, uv_size = linalg.max(uv_high - uv_low, [2]f32{1e-6, 1e-6})}
		for c in mesh.clusters {
			if c.triangles[0][0].material != material { continue }
			around  := sphere_of(mesh.points, c.triangles)
			cluster := Cluster{
				center = around.center, radius = around.radius, own = c.own, parent = c.parent,
				part = u32(len(parts)), first_vertex = u32(len(vertices)), first_triangle = u32(len(triangles)),
			}
			known := make(map[Vertex]u32)
			defer delete(known)
			for t in c.triangles {
				packed: u32
				for corner, k in t {
					vertex := Vertex{open = max(u16)}
					normal := corner.normal / max(linalg.length(corner.normal), 1e-9)
					if linalg.length(normal) < 0.5 { normal = {0, 0, 1} }
					vertex.normal = fold_direction(normal)
					for n, i in (mesh.points[corner.point] - low) / header.size         { vertex.position[i] = fraction(n) }
					for n, i in (corner.uv - uv_start(t) - part.uv_low) / part.uv_size { vertex.uv[i] = fraction(n) }
					number, found := known[vertex]
					if !found {
						number = u32(len(known))
						known[vertex] = number
						append(&vertices, vertex)
					}
					packed |= number << (8 * uint(k))
				}
				append(&triangles, packed)
			}
			cluster.counts = u32(len(known)) | u32(len(c.triangles)) << 16
			append(&clusters, cluster)
		}
		append(&parts, part)
	}
	// Sorted, so that distant instances only test the start of the list.
	slice.stable_sort_by(clusters[:], proc(a, b: Cluster) -> bool { return a.parent.error > b.parent.error })
	return _model_bytes(header, vertices[:], nil, nil, parts[:], clusters[:], triangles[:], context.allocator)
}
