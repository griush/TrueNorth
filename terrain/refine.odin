package terrain

import "core:math"

// More detail than there is in a file, by drawing smooth curves through its points. For the coast, see Block_Detail in ground.odin.

// What a tile looks like in a file, with the shore in steps of its own spacing.
Layers :: struct {
	heights: Heights,
	shore:   Shore,
	cover:   Cover_Map,
}

/*
Makes `tile` out of `from`, a larger one that it is a part of. The heights get smaller steps, or we would see those as terraces, so
they have a header of their own. `shore` is in meters.
*/
refine :: proc(
	header: Header, from: ^Layers, from_tile, tile: Tile,
	heights: ^Heights, shore: ^[STRIDE * STRIDE]f32, cover: ^Cover_Map,
) -> (fine: Header) {
	levels  := tile.level - from_tile.level
	corner  := [2]f32{f32(tile.x - (from_tile.x << levels)), f32(tile.y - (from_tile.y << levels))} * QUADS
	size    := f32(u32(1) << levels) // of one of its quads, in ours
	spacing := level_spacing(from_tile.level)

	// Land has to end at its own height, and not go down to 0 over the last 19 m, or there would be no cliffs. So for this, the land
	// goes on a bit into the sea: at the height of what is around it.
	Grid :: [STRIDE * STRIDE]f32
	land, known, coast := new(Grid, context.temp_allocator), new([STRIDE * STRIDE]bool, context.temp_allocator), new(Grid, context.temp_allocator)
	for h, i in from.heights {
		coast[i] = f32(shore_to_meters(from.shore[i], spacing))
		known[i] = coast[i] > 0 && h != NO_DATA
		land[i]  = f32(sample_to_height(header, h)) if known[i] else 0
	}
	for _ in 0..<2 {
		before := new_clone(known^, context.temp_allocator)
		for y in 0..<STRIDE {
			for x in 0..<STRIDE {
				i := y * STRIDE + x
				if before[i] { continue }
				sum, count: f32
				for ny in max(y - 1, 0)..=min(y + 1, STRIDE - 1) {
					for nx in max(x - 1, 0)..=min(x + 1, STRIDE - 1) {
						if n := ny * STRIDE + nx; before[n] { sum += land[n]; count += 1 }
					}
				}
				if count > 0 { land[i], known[i] = sum / count, true }
			}
		}
	}

	made := new(Grid, context.temp_allocator)
	low, high: f32
	for y in -BORDER..=QUADS + BORDER {
		for x in -BORDER..=QUADS + BORDER {
			at := (corner + {f32(x), f32(y)}) / size
			i  := sample_index(x, y)
			shore[i] = smooth_at(coast, at, 1)
			if shore[i] > 0 { made[i] = coast_height(smooth_at(land, at, 0.15), shore[i]) }
			low, high = min(low, made[i]), max(high, made[i])
		}
	}

	fine = header
	fine.height_offset = math.floor(low) - 1 // a whole number, so that the sea is still exactly 0
	fine.height_scale  = 1.0 / 32            // m
	for (high - fine.height_offset) / fine.height_scale > f32(NO_DATA - 1) { fine.height_scale *= 2 }
	for &h, i in heights { h = height_to_sample(fine, f64(made[i])) }

	refine_cover(&from.cover, tile, corner, size, cover)
	return
}

// The height at some meters from the coast, if the land there is at `inland`. A beach rises slowly, and a cliff at once.
@(private="file")
coast_height :: proc(inland, shore: f32) -> f32 {
	width := math.lerp(f32(15), 4, math.smoothstep(f32(2), 10, inland))
	t     := min(shore / width, 1)
	return max(inland * t * (2 - t), min(shore * 0.05, 0.2)) if inland > 0 || shore < 100 else inland
}

/*
A smooth curve through the 4 x 4 points around `at`. Such a curve goes a bit higher than its points on a peak, and lower in a hole:
at most by `extra` times the difference between the 4 closest points. So where those are level, such as around a runway, so is the curve.
*/
@(private="file")
smooth_at :: proc(grid: ^[STRIDE * STRIDE]f32, at: [2]f32, extra: f32) -> f32 {
	cell := [2]int{int(math.floor(at.x)), int(math.floor(at.y))}
	cell  = {clamp(cell.x, -BORDER, QUADS), clamp(cell.y, -BORDER, QUADS)} // the next point must exist too
	x, y := curve_weights(at.x - f32(cell.x)), curve_weights(at.y - f32(cell.y))
	sum: f32
	low, high := max(f32), min(f32)
	for wy, j in y {
		row := clamp(cell.y + j - 1, -BORDER, QUADS + BORDER)
		for wx, i in x {
			value := grid[sample_index(clamp(cell.x + i - 1, -BORDER, QUADS + BORDER), row)]
			sum   += value * wx * wy
			if (i == 1 || i == 2) && (j == 1 || j == 2) { low, high = min(low, value), max(high, value) }
		}
	}
	margin := (high - low) * extra
	return clamp(sum, low - margin, high + margin)
}

// How much each of 4 points in a row counts, `t` of the way from the second to the third.
@(private="file")
curve_weights :: proc(t: f32) -> [4]f32 {
	return {
		((2 - t) * t - 1) * t / 2,
		((3 * t - 5) * t * t + 2) / 2,
		((4 - 3 * t) * t + 1) * t / 2,
		(t - 1) * t * t / 2,
	}
}

/*
Types can't be averaged. Taking the closest point would show squares of 10 m, so we take the type with the most weight around a place that is
a few meters off, by an amount that changes smoothly. Then borders between types are round and a bit wavy.
*/
@(private="file")
refine_cover :: proc(from: ^Cover_Map, tile: Tile, corner: [2]f32, size: f32, cover: ^Cover_Map) {
	WAVES :: 24 // of our points, in one wave
	start := [2]int{int(tile.x), int(tile.y)} * COVER_QUADS // the same place has the same waves in every tile
	for y in -COVER_BORDER..=COVER_QUADS + COVER_BORDER {
		for x in -COVER_BORDER..=COVER_QUADS + COVER_BORDER {
			place := start + {x, y}
			at    := (corner * 2 + {f32(x), f32(y)}) / size + ({smooth_random(place, WAVES, 1), smooth_random(place, WAVES, 2)} - 0.5) * 1.2
			cell  := [2]int{int(math.floor(at.x)), int(math.floor(at.y))}
			t     := [2]f32{at.x - f32(cell.x), at.y - f32(cell.y)}
			weights := [4]f32{(1 - t.x) * (1 - t.y), t.x * (1 - t.y), (1 - t.x) * t.y, t.x * t.y}

			types: [4]Cover
			for &type, i in types {
				type = from[cover_index(
					clamp(cell.x + i % 2, -COVER_BORDER, COVER_QUADS + COVER_BORDER),
					clamp(cell.y + i / 2, -COVER_BORDER, COVER_QUADS + COVER_BORDER),
				)]
			}
			best: f32
			for type in types {
				total: f32
				for other, i in types { if other == type { total += weights[i] } }
				if total > best { best, cover[cover_index(x, y)] = total, type }
			}
		}
	}
}

// From 0 to 1, and it takes `size` steps to change completely ("value noise").
@(private="file")
smooth_random :: proc(at: [2]int, size: int, seed: u32) -> f32 {
	random :: proc(x, y: int, seed: u32) -> f32 {
		h := u32(x) * 0x8DA6B343 + u32(y) * 0xD8163841 + seed * 0xCB1AB31F
		h  = (h ~ (h >> 15)) * 0x2C1B3C6D
		return f32((h ~ (h >> 12)) & 0xFFFFFF) / 0xFFFFFF
	}
	cell := [2]int{at.x / size, at.y / size}
	t    := [2]f32{f32(at.x % size), f32(at.y % size)} / f32(size)
	t     = t * t * (3 - 2 * t)
	return math.lerp(
		math.lerp(random(cell.x, cell.y,     seed), random(cell.x + 1, cell.y,     seed), t.x),
		math.lerp(random(cell.x, cell.y + 1, seed), random(cell.x + 1, cell.y + 1, seed), t.x), t.y)
}
