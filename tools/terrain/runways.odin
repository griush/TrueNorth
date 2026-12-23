package terrain_tool

import "../../airports"
import "../../earth"
import "../../terrain"
import "core:math"
import "core:math/linalg"

/*
The satellite saw runways as bumpy ground: it's off by a meter here and there, and saw trees and buildings next to
them. This calculates how high a runway really could be, and then makes the terrain follow it.
*/

@(private="file") STEP       :: 25.0  // m between heights
@(private="file") SMOOTH     :: 800.0 // m. Bumps shorter than this disappear, and longer ones stay, as real runways have those too.
@(private="file") OUTLIER    :: 1.0   // m. What is further off than this counts less: a tree, not a hill.
@(private="file") LOWEST     :: 1.0   // m above the sea

/*
Fills in the heights of all runways, and returns their shapes.

All runways of an airport are calculated together, as they must be at the same height where they cross. We look for the
heights where the sum of three things is as small as possible: how far they are from the terrain, how much the runway bends,
and how different two runways are where they cross. All of those squared, which leaves a system of linear equations.
*/
runways_fit :: proc(source: Source, list: []airports.Airport) -> []airports.Shape {
	shapes: [dynamic]airports.Shape
	for &airport in list {
		first := len(shapes)
		total := 0
		starts := make([]int, len(airport.runways), context.temp_allocator) // of each runway in the unknowns
		for &r, i in airport.runways {
			count := clamp(int(math.round(airports.runway_length(r) / STEP)) + 1, 4, airports.MAX_HEIGHTS)
			r.heights = make([]f64, count)
			starts[i] = total
			total    += count
			append(&shapes, airports.shape_make(r))
		}
		own := shapes[first:]

		// What the terrain says. NaN in the sea.
		measured := make([]f64, total, context.temp_allocator)
		for s, i in own {
			for k in 0..<len(s.heights) {
				place  := airports.from_runway(s, {f64(k) / f64(len(s.heights) - 1) * s.length, 0})
				height := source_height(source, place, 20)
				measured[starts[i] + k] = height if height != 0 else math.nan_f64()
			}
		}

		matrix_ := make([]f64, total * total, context.temp_allocator)
		right   := make([]f64, total, context.temp_allocator)
		result  := make([]f64, total, context.temp_allocator)
		ROUNDS  :: 4 // each knows better which measurements are wrong
		for round in 0..<ROUNDS {
			for &m in matrix_ { m = 0 }
			for &v in right { v = 0 }
			for m, i in measured {
				if math.is_nan(m) {
					add(matrix_, right, total, {i}, {1}, LOWEST * 2, 1e-4) // on a pier, for example
					continue
				}
				weight := 1.0
				if round > 0 { weight = 1 / (1 + math.pow((m - result[i]) / OUTLIER, 2)) }
				add(matrix_, right, total, {i}, {1}, m, weight)
			}
			for s, i in own {
				step  := s.length / f64(len(s.heights) - 1)
				bends := math.pow(SMOOTH / (math.TAU * step), 4)
				for k in starts[i] + 1..<starts[i] + len(s.heights) - 1 {
					add(matrix_, right, total, {k - 1, k, k + 1}, {1, -2, 1}, 0, bends)
				}
				for other, j in own[:i] {
					a, b := crossing(s, other) or_continue
					a_index, a_part := place_in(s, a)
					b_index, b_part := place_in(other, b)
					a_index += starts[i]
					b_index += starts[j]
					add(matrix_, right, total, {a_index, a_index + 1, b_index, b_index + 1}, {1 - a_part, a_part, b_part - 1, -b_part}, 0, 1e5)

					// Both are level where they overlap, or there would be a step at the edges.
					sin := abs(linalg.dot(s.along, other.across))
					cos := abs(linalg.dot(s.along, other.along))
					level :: proc(m, right: []f64, n: int, s: airports.Shape, first: int, along, reach: f64, index: int, part: f64) {
						step := s.length / f64(len(s.heights) - 1)
						for k in 0..<len(s.heights) {
							if abs(f64(k) * step - along) > min(reach, 150) + step { continue }
							add(m, right, n, {first + k, index, index + 1}, {1, part - 1, -part}, 0, 1e4)
						}
					}
					level(matrix_, right, total, s,     starts[i], a, (other.half_width + s.half_width * cos) / sin, b_index, b_part)
					level(matrix_, right, total, other, starts[j], b, (s.half_width + other.half_width * cos) / sin, a_index, a_part)
				}
			}
			solve(matrix_, right, result)
		}
		for s, i in own {
			// Like max(height, LOWEST), but without a sudden bend.
			for &h, k in s.heights {
				above := result[starts[i] + k] - LOWEST
				h = LOWEST + (above + math.sqrt(above * above + 1)) / 2
			}
		}
		free_all(context.temp_allocator)
	}
	return shapes[:]
}

// Adds weight * (sum of factors * unknowns - value)² to what must be as small as possible.
@(private="file")
add :: proc(m, right: []f64, n: int, indices: []int, factors: []f64, value, weight: f64) {
	for i, a in indices {
		for j, b in indices { m[i * n + j] += weight * factors[a] * factors[b] }
		right[i] += weight * factors[a] * value
	}
}

// Which two heights are around this place, and how close it is to the second.
@(private="file")
place_in :: proc(s: airports.Shape, along: f64) -> (index: int, part: f64) {
	x := clamp(along / s.length, 0, 1) * f64(len(s.heights) - 1)
	index = min(int(x), len(s.heights) - 2)
	return index, x - f64(index)
}

// Where two center lines cross, along each. Also if they nearly do, as their edges can touch.
@(private="file")
crossing :: proc(a, b: airports.Shape) -> (along_a, along_b: f64, ok: bool) {
	start := airports.to_runway(a, b.start)
	turn  := [2]f64{linalg.dot(b.along, a.along), linalg.dot(b.along, a.across)}
	if abs(turn.y) < 0.05 { return } // parallel
	along_b = -start.y / turn.y
	along_a = start.x + turn.x * along_b
	margin := (a.half_width + b.half_width) / abs(turn.y) + 10
	ok = along_a > -margin && along_a < a.length + margin && along_b > -margin && along_b < b.length + margin
	return clamp(along_a, 0, a.length), clamp(along_b, 0, b.length), ok
}

// Solves m * result = right, for a symmetric matrix ("Cholesky"). Most of it is 0 far from the diagonal, which it skips.
@(private="file")
solve :: proc(m, right, result: []f64) {
	n := len(right)
	first := make([]int, n, context.temp_allocator) // column in each row that isn't 0
	for i in 0..<n {
		for m[i * n + first[i]] == 0 && first[i] < i { first[i] += 1 }
		for j in first[i]..=i {
			sum := m[i * n + j]
			for k in max(first[i], first[j])..<j { sum -= m[i * n + k] * m[j * n + k] }
			m[i * n + j] = math.sqrt(sum) if i == j else sum / m[j * n + j]
		}
	}
	for i in 0..<n {
		sum := right[i]
		for k in first[i]..<i { sum -= m[i * n + k] * result[k] }
		result[i] = sum / m[i * n + i]
	}
	for i := n - 1; i >= 0; i -= 1 {
		result[i] /= m[i * n + i]
		for k in first[i]..<i { result[k] -= m[i * n + k] * result[i] }
	}
}

// Tiles with less detail are only used from so far away that nobody sees runways.
@(private="file") FIRST_LEVEL :: 8

/*
Puts the terrain of a tile at the height of the runways in it, and grass around them.

A height counts for everything until the next one, so what is close to a runway must be level too: further on coarse tiles.
Beyond that it changes gradually to the real terrain, over a longer distance if the difference is large.
*/
runways_into_tile :: proc(runways: []airports.Shape, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) {
	if tile.level < FIRST_LEVEL { return }
	spacing := terrain.level_spacing(tile.level)
	level   := spacing * 1.5 + airports.SLOPE_WIDTH // around the runway
	SLOPE   :: 12.0  // m for every meter of difference
	NEAREST :: 60.0  // m
	FURTHEST:: 400.0

	near   := make([dynamic]airports.Shape, context.temp_allocator)
	center := earth.position(terrain.tile_location(tile, terrain.QUADS / 2))
	for s in runways {
		reach := s.length / 2 + s.half_width + level + FURTHEST + spacing * terrain.QUADS * 0.8
		if linalg.distance(center, s.start + s.along * s.length / 2) < reach { append(&near, s) }
	}
	if len(near) == 0 { return }

	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			sample   := &out.heights[terrain.sample_index(x, y)]
			before   := terrain.sample_to_height(header, sample^)
			if math.is_nan(before) { continue }
			position := earth.position(terrain.tile_location(tile, {f64(x), f64(y)}))
			most, sum, weights: f64
			for s in near {
				place   := airports.to_runway(s, position)
				outside := airports.distance_outside(s, place)
				if outside > level + FURTHEST { continue }
				height  := airports.height_along(s, place.x) - airports.ABOVE_TERRAIN
				fade    := clamp(abs(height - before) * SLOPE, NEAREST, FURTHEST)
				amount  := 1 - math.smoothstep(level, level + fade, outside)
				if before == 0 && outside > level { amount = 0 } // the sea stays
				// Between two runways, the closest counts most.
				weight  := amount / math.pow(outside + 1, 2)
				sum     += weight * height
				weights += weight
				most     = max(most, amount)
			}
			if weights > 0 { sample^ = terrain.height_to_sample(header, math.lerp(before, sum / weights, most)) }
		}
	}

	if !out.has_cover { return }
	GRASS :: 40.0 // m, on both sides
	for y in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
		for x in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
			position := earth.position(terrain.tile_location(tile, [2]f64{f64(x), f64(y)} / 2))
			for s in near {
				outside := airports.distance_outside(s, airports.to_runway(s, position))
				type    := &out.cover[terrain.cover_index(x, y)]
				if outside < spacing || outside < GRASS && type^ != .Water && type^ != .Unknown { type^ = .Grass }
			}
		}
	}
}
