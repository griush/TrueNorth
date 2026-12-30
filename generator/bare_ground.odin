package generator

import "../buildings"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"

/*
Removes buildings from the elevation model. Copernicus is a surface model, so cities appear as hills, up to 150 m high in Manhattan.

Purely morphological filters are not applicable at a resolution of 30 m, as they either preserve dense urban areas or remove natural hills, as in
San Francisco. Instead, known building footprints and heights are used:

	1. Subtract the expected contribution of the buildings from each pixel.
	2. Remove residuals of underestimated buildings by a morphological opening, as in `roads_into_ground`.
	3. Interpolate pixels with high building coverage from their surroundings by push-pull: a weighted pyramid is built with confidence as the weight,
	   and each pixel is then blended with the coarser level according to its confidence.

Mean error relative to airborne lidar: Manhattan from 10.7 m to 2.7 m, Barcelona from 6.0 m to 1.7 m, and San Francisco from 2.8 m to 1.8 m. The
parameters were fitted on the same data.
*/
@(private="file") SEEN    :: 0.7 // fraction of the building height visible in the elevation model
@(private="file") TRUST   :: 2.0 // m of mean building height in a pixel for a confidence of 0.5
@(private="file") REACH   :: 2   // pixels, filter radius of step 2
@(private="file") MARGIN  :: 128 // pixels, overlap between blocks, for consistent results at their edges
@(private="file") ALIGNED :: 128 // Pyramid levels are aligned to multiples of this, for the same reason.
@(private="file") PARTS   :: 8   // supersampling per axis, for the building coverage

@(private="file")
Grid :: struct {
	corner, size: [2]int, // in pixels, from longitude -180 and from the north pole
	width:        int,    // pixels per degree of longitude
}

// Modifies the heights in `source`. Also detects large buildings that are higher than estimated by `find_heights`.
bare_ground :: proc(source: Source, list: []Outline) {
	fmt.println("Removing buildings from the elevation model...")
	Job :: struct {
		source:   Source,
		list:     []Outline,
		squares:  [dynamic][2]int, // row, column
		// Applied at the end, as adjacent blocks depend on the original heights.
		results:  [dynamic][]f32,
		measured: []f64, // per building, 0 if not measured
	}
	job := Job{source = source, list = list, measured = make([]f64, len(list))}
	defer { delete(job.squares); delete(job.results); delete(job.measured) }
	for row in 0..<180 {
		for column in 0..<360 { if source.squares[row][column].kind == .Land { append(&job.squares, [2]int{row, column}) } }
	}
	resize(&job.results, len(job.squares))
	// About 0.5 GB per thread.
	parallel(len(job.squares), min(os.get_processor_core_count(), 6), &job, proc(job: ^Job, index: int) {
		row, column := job.squares[index].x, job.squares[index].y
		job.results[index] = square_ground(job.source, job.list, row, column, job.measured)
	})
	for result, i in job.results {
		square := &source.squares[job.squares[i].x][job.squares[i].y]
		if result == nil { continue }
		for mip in square.mips { delete(mip) }
		square.mips[0] = result
		square_average(square, columns(job.squares[i].x))
	}
	count := 0
	for height, i in job.measured {
		if height <= list[i].height { continue }
		list[i].height, list[i].known = height, .Satellite
		count += 1
	}
	fmt.printfln("Heights of %d buildings measured from the elevation model", count)
}

// nil if there are no buildings.
@(private="file")
square_ground :: proc(source: Source, list: []Outline, row, column: int, measured: []f64) -> []f32 {
	width := columns(row)
	first := [2]int{column * width, row * ROWS}
	grid: Grid
	grid.width = width
	for &c, i in grid.corner { c = int(math.floor(f64(first[i] - MARGIN) / ALIGNED)) * ALIGNED }
	grid.size = (first + {width, ROWS} + MARGIN - grid.corner + ALIGNED - 1) / ALIGNED * ALIGNED
	count := grid.size.x * grid.size.y

	extra := make([]f32, count) // m, contribution of buildings per pixel
	defer delete(extra)
	near := make([dynamic]int)  // indices of buildings
	defer delete(near)
	for &b, i in list {
		if b.gone { continue }
		low, high := outline_on_grid(grid, b)
		if high.x < 0 || high.y < 0 || low.x >= f64(grid.size.x) || low.y >= f64(grid.size.y) { continue }
		append(&near, i)
		add_building(grid, b, extra)
	}
	if len(near) == 0 { return nil }

	before, values, trust, spare := make([]f32, count), make([]f32, count), make([]f32, count), make([]f32, count)
	defer { delete(before); delete(values); delete(trust); delete(spare) }
	for &h, i in before { h = f32(raw_height(source, grid, i % grid.size.x, i / grid.size.x)) }
	for _ in 0..<2 { blur(grid, extra, spare) } // approximates the radar footprint

	for &v, i in values { v = before[i] - SEEN * extra[i] }
	opened := make([]f32, count)
	defer delete(opened)
	copy(opened, values)
	spread(grid, opened, spare, -1)
	spread(grid, opened, spare, 1)
	for &v, i in values {
		v = math.lerp(v, opened[i], extra[i] / (extra[i] + 2))
		trust[i] = 1 if before[i] == 0 else 1 / (1 + (extra[i] / TRUST) * (extra[i] / TRUST)) // 0 is sea
	}
	fill(values, trust, grid.size)

	for i in near { measured[i] = max(measured[i], measure_building(grid, list[i], before, values, first)) }

	result := make([]f32, width * ROWS)
	for &h, i in result {
		at := (first.y + i / width - grid.corner.y) * grid.size.x + first.x + i % width - grid.corner.x
		h   = before[at]
		if h != 0 && extra[at] > 0 { h = values[at] if values[at] != 0 else 0.1 } // preserve land
	}
	return result
}

// Measured surface elevation. 0 where there is no data.
@(private="file")
raw_height :: proc(source: Source, grid: Grid, x, y: int) -> f32 {
	row    := clamp(grid.corner.y + y, 0, 180 * ROWS - 1)
	width  := columns(row / ROWS) // fewer columns at high latitudes
	column := (grid.corner.x + x) %% (360 * grid.width) * width / grid.width
	square := &source.squares[row / ROWS][column / width]
	return square.mips[0][row % ROWS * width + column % width] if square.kind == .Land else 0
}

// Pixel centers are at integer coordinates.
@(private="file")
on_grid :: proc(grid: Grid, at: buildings.Point) -> [2]f64 {
	place := from_map(at)
	return {
		(math.to_degrees(place.longitude) + 180) * f64(grid.width) - f64(grid.corner.x),
		(90 - math.to_degrees(place.latitude)) * ROWS - f64(grid.corner.y),
	}
}

@(private="file")
outline_on_grid :: proc(grid: Grid, b: Outline) -> (low, high: [2]f64) {
	a, c := on_grid(grid, b.low), on_grid(grid, b.high)
	return linalg.min(a, c), linalg.max(a, c)
}

// Calls `visit` for every subsample covered by the building.
@(private="file")
visit_building :: proc(grid: Grid, b: Outline, data: ^$T, visit: proc(data: ^T, pixel: int)) {
	rings := make([][]buildings.Point, len(b.rings), context.temp_allocator)
	for &ring, i in rings {
		ring = make([]buildings.Point, len(b.rings[i]), context.temp_allocator)
		for &p, j in ring { p = on_grid(grid, b.rings[i][j]) }
	}
	low, high := outline_on_grid(grid, b)
	first := linalg.array_cast(linalg.floor((low  + 0.5) * PARTS), int)
	last  := linalg.array_cast(linalg.floor((high + 0.5) * PARTS), int)
	for y in max(first.y, 0)..=min(last.y, grid.size.y * PARTS - 1) {
		for x in max(first.x, 0)..=min(last.x, grid.size.x * PARTS - 1) {
			at := ([2]f64{f64(x), f64(y)} + 0.5) / PARTS - 0.5
			is_building := false
			for ring in rings { is_building ~= buildings.inside(ring, at) }
			if is_building { visit(data, y / PARTS * grid.size.x + x / PARTS) }
		}
	}
}

@(private="file")
add_building :: proc(grid: Grid, b: Outline, extra: []f32) {
	Data :: struct { extra: []f32, height: f32 }
	data := Data{extra, f32(b.height) / (PARTS * PARTS)}
	visit_building(grid, b, &data, proc(data: ^Data, pixel: int) { data.extra[pixel] += data.height })
	free_all(context.temp_allocator)
}

// Detects tall buildings without height data. The measurement is biased low, as the surrounding surface isn't bare ground either, so it is only
// used if it exceeds the estimate. This was the most accurate combination for buildings of known height.
@(private="file")
measure_building :: proc(grid: Grid, b: Outline, before, ground: []f32, first: [2]int) -> (height: f64) {
	LARGE :: 1500.0 // m²
	if b.known != .Guess || b.size < LARGE { return }
	middle := linalg.array_cast(linalg.round(on_grid(grid, b.middle)), int) + grid.corner - first
	if middle.x < 0 || middle.y < 0 || middle.x >= grid.width || middle.y >= ROWS { return } // handled by another block

	Data :: struct { before, ground: []f32, sum, count: f64 }
	data := Data{before = before, ground = ground}
	visit_building(grid, b, &data, proc(data: ^Data, pixel: int) {
		data.sum   += f64(data.before[pixel] - data.ground[pixel])
		data.count += 1
	})
	free_all(context.temp_allocator)
	if data.count == 0 { return }
	return min(data.sum / data.count / SEEN, 150)
}

@(private="file")
blur :: proc(grid: Grid, values, spare: []f32) {
	copy(spare, values)
	w, h := grid.size.x, grid.size.y
	for y in 0..<h { for x in 1..<w - 1 { i := y * w + x; spare[i] = (values[i - 1] + 2 * values[i] + values[i + 1]) / 4 } }
	copy(values, spare)
	for y in 1..<h - 1 { for x in 0..<w { i := y * w + x; values[i] = (spare[i - w] + 2 * spare[i] + spare[i + w]) / 4 } }
}

// Dilation with radius REACH, or erosion with `sign` -1.
@(private="file")
spread :: proc(grid: Grid, values, spare: []f32, sign: f32) {
	w, h := grid.size.x, grid.size.y
	copy(spare, values)
	for y in 0..<h {
		for x in REACH..<w - REACH {
			i := y * w + x
			for d in -REACH..=REACH { spare[i] = max(spare[i] * sign, values[i + d] * sign) * sign }
		}
	}
	copy(values, spare)
	for y in REACH..<h - REACH {
		for x in 0..<w {
			i := y * w + x
			for d in -REACH..=REACH { values[i] = max(values[i] * sign, spare[i + d * w] * sign) * sign }
		}
	}
}

// Step 3. `trust` is the confidence from 0 to 1.
fill :: proc(values, trust: []f32, size: [2]int) {
	if size.x <= 1 && size.y <= 1 { return }
	half := (size + 1) / 2
	less, less_trust := make([]f32, half.x * half.y), make([]f32, half.x * half.y)
	defer { delete(less); delete(less_trust) }

	// Bilinear weights of the 4 nearest pixels of the coarser level.
	Group :: struct { index: int, part: f32 }
	groups :: proc(x, y: int, half: [2]int) -> (all: [4]Group) {
		for &g, i in all {
			gx, gy := x / 2, y / 2
			part: f32 = 1
			if i & 1 != 0 { gx += 1 if x & 1 != 0 else -1; part *= 0.25 } else { part *= 0.75 }
			if i & 2 != 0 { gy += 1 if y & 1 != 0 else -1; part *= 0.25 } else { part *= 0.75 }
			g = {clamp(gy, 0, half.y - 1) * half.x + clamp(gx, 0, half.x - 1), part}
		}
		return
	}
	for y in 0..<size.y {
		for x in 0..<size.x {
			i := y * size.x + x
			for g in groups(x, y, half) {
				less[g.index]       += g.part * trust[i] * values[i]
				less_trust[g.index] += g.part * trust[i]
			}
		}
	}
	for &v, i in less {
		if less_trust[i] > 0 { v /= less_trust[i] }
		less_trust[i] = min(less_trust[i], 1)
	}
	fill(less, less_trust, half)
	for y in 0..<size.y {
		for x in 0..<size.x {
			i := y * size.x + x
			if trust[i] >= 1 { continue }
			sum: f32
			for g in groups(x, y, half) { sum += g.part * less[g.index] }
			values[i] = math.lerp(sum, values[i], trust[i])
		}
	}
}
