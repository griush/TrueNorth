package terrain

import "core:math"

// Procedural refinement beyond the file resolution by cubic interpolation. For its use at coastlines, see Block_Detail in ground.odin.

// Tile data in the file representation, with shore distances in units of the sample spacing.
Layers :: struct {
	heights: Heights,
	shore:   Shore,
	cover:   Cover_Map,
}

/*
Generates `tile` from its ancestor `from`. Heights are requantized with a smaller step, to avoid terracing, so they have their own
header. `shore` is in meters.
*/
refine :: proc(
	header: Header, from: ^Layers, from_tile, tile: Tile,
	heights: ^Heights, shore: ^[STRIDE * STRIDE]f32, cover: ^Cover_Map,
) -> (fine: Header) {
	levels  := tile.level - from_tile.level
	corner  := [2]f32{f32(tile.x - (from_tile.x << levels)), f32(tile.y - (from_tile.y << levels))} * QUADS
	size    := f32(u32(1) << levels) // quads per ancestor quad
	spacing := level_spacing(from_tile.level)

	// Land elevation must not interpolate to 0 across the last 19 m, which would flatten cliffs. For the interpolation, land elevation is therefore
	// extrapolated into the sea.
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
	fine.height_offset = math.floor(low) - 1 // integer, so that sea level is represented exactly
	fine.height_scale  = 1.0 / 32            // m
	for (high - fine.height_offset) / fine.height_scale > f32(NO_DATA - 1) { fine.height_scale *= 2 }
	for &h, i in heights { h = height_to_sample(fine, f64(made[i])) }

	refine_cover(&from.cover, tile, corner, size, cover)
	return
}

// Height at a distance in meters from the coastline, for an inland elevation of `inland`. Gradual for beaches, abrupt for cliffs.
@(private="file")
coast_height :: proc(inland, shore: f32) -> f32 {
	width := math.lerp(f32(15), 4, math.smoothstep(f32(2), 10, inland))
	t     := min(shore / width, 1)
	return max(inland * t * (2 - t), min(shore * 0.05, 0.2)) if inland > 0 || shore < 100 else inland
}

/*
Bicubic interpolation of the 4 x 4 samples around `at`. Overshoot is limited to `extra` times the range of the 4 nearest samples, so flat areas
such as the surroundings of a runway remain flat.
*/
@(private="file")
smooth_at :: proc(grid: ^[STRIDE * STRIDE]f32, at: [2]f32, extra: f32) -> f32 {
	cell := [2]int{int(math.floor(at.x)), int(math.floor(at.y))}
	cell  = {clamp(cell.x, -BORDER, QUADS), clamp(cell.y, -BORDER, QUADS)} // the next sample must exist too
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

// Cubic weights of 4 consecutive samples, at the fraction `t` between the second and the third.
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
Class labels can't be interpolated, and nearest-neighbor sampling would show 10 m cells. Instead, the class with the highest weight at a
domain-warped position is selected, which gives smooth, irregular boundaries.
*/
@(private="file")
refine_cover :: proc(from: ^Cover_Map, tile: Tile, corner: [2]f32, size: f32, cover: ^Cover_Map) {
	WAVES :: 24 // noise wavelength, in cells
	start := [2]int{int(tile.x), int(tile.y)} * COVER_QUADS // noise coordinates are continuous across tiles
	for y in -COVER_BORDER..=COVER_QUADS + COVER_BORDER {
		for x in -COVER_BORDER..=COVER_QUADS + COVER_BORDER {
			place := start + {x, y}
			at    := (corner * 2 + {f32(x), f32(y)}) / size + ({smooth_random(place, WAVES, 1), smooth_random(place, WAVES, 2)} - 0.5) * 1.2
			cell  := [2]int{int(math.floor(at.x)), int(math.floor(at.y))}
			t     := [2]f32{at.x - f32(cell.x), at.y - f32(cell.y)}
			weights := [4]f32{(1 - t.x) * (1 - t.y), t.x * (1 - t.y), (1 - t.x) * t.y, t.x * t.y}

			cells: [4]Cover_Cell
			for &corner_cell, i in cells {
				corner_cell = from[cover_index(
					clamp(cell.x + i % 2, -COVER_BORDER, COVER_QUADS + COVER_BORDER),
					clamp(cell.y + i / 2, -COVER_BORDER, COVER_QUADS + COVER_BORDER),
				)]
			}
			best: f32
			for c in cells {
				total: f32
				for other, i in cells { if other.type == c.type { total += weights[i] } }
				if total > best { best, cover[cover_index(x, y)] = total, c }
			}
		}
	}
}

// Value noise from 0 to 1, with a wavelength of `size`.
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
