package terrain_tool

import "../../buildings"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:sync"

/*
Takes the buildings out of the heights. The satellite measured the top of everything, so cities are hills: up to 150 m high in Manhattan.

The usual ways to do this only look at the shape: what is narrow and high must be a building. With a height every 30 m that doesn't work, as
those either leave most of the city, or also cut off the hills of San Francisco. But we know where the buildings are, and more or less how
high. So:

	1. Subtract how much higher the buildings should have made each pixel.
	2. What still sticks out was higher than we thought. Take the lowest height around each pixel, and then the highest of those, as in
	   `roads_into_ground`.
	3. We trust pixels less the more building they have, and the others fill them in ("push-pull"): average groups of 4 pixels again and again,
	   where those that we trust count more, until there is one. Then go back, and give each pixel as much of its group as we don't trust it.

Compared to the ground as measured from planes with lasers, the average error in Manhattan went from 10.7 m to 2.7 m, in Barcelona from 6.0 m
to 1.7 m, and in San Francisco from 2.8 m to 1.8 m. That was also how we chose the numbers here.
*/
@(private="file") SEEN    :: 0.7 // how much of the height of a building the satellite sees
@(private="file") TRUST   :: 2.0 // m of building in a pixel for which we half trust it
@(private="file") REACH   :: 2   // pixels, for step 2
@(private="file") MARGIN  :: 128 // pixels around each square, so that neighbors end up the same at their edge
@(private="file") ALIGNED :: 128 // Groups of pixels start at multiples of this, for the same reason.
@(private="file") PARTS   :: 8   // of a pixel in each direction, for how much of it is building

@(private="file")
Grid :: struct {
	corner, size: [2]int, // in pixels: from longitude -180 and from the north pole
	width:        int,    // of a square
}

// Changes the heights in `source`. Also finds out which large buildings are higher than `find_heights` guessed.
bare_ground :: proc(source: Source, list: []Outline) {
	fmt.println("Removing buildings from the ground...")
	Job :: struct {
		source:   Source,
		list:     []Outline,
		squares:  [dynamic][2]int, // row, column
		results:  [dynamic][]f32,  // only at the end, as the others still need the old heights
		measured: int,
	}
	job := Job{source = source, list = list}
	defer { delete(job.squares); delete(job.results) }
	for row in 0..<180 {
		for column in 0..<360 { if source.squares[row][column].kind == .Land { append(&job.squares, [2]int{row, column}) } }
	}
	resize(&job.results, len(job.squares))
	// Each needs about half a GB.
	parallel(len(job.squares), min(os.get_processor_core_count(), 6), &job, proc(job: ^Job, index: int) {
		row, column := job.squares[index].x, job.squares[index].y
		job.results[index] = square_ground(job.source, job.list, row, column, &job.measured)
	})
	for result, i in job.results {
		square := &source.squares[job.squares[i].x][job.squares[i].y]
		if result == nil { continue }
		for mip in square.mips { delete(mip) }
		square.mips[0] = result
		square_average(square, columns(job.squares[i].x))
	}
	fmt.printfln("Measured %d buildings from above", job.measured)
}

// nil if there are no buildings.
@(private="file")
square_ground :: proc(source: Source, list: []Outline, row, column: int, measured: ^int) -> []f32 {
	width := columns(row)
	first := [2]int{column * width, row * ROWS}
	grid: Grid
	grid.width = width
	for &c, i in grid.corner { c = int(math.floor(f64(first[i] - MARGIN) / ALIGNED)) * ALIGNED }
	grid.size = (first + {width, ROWS} + MARGIN - grid.corner + ALIGNED - 1) / ALIGNED * ALIGNED
	count := grid.size.x * grid.size.y

	extra := make([]f32, count) // m, how much higher buildings make each pixel
	defer delete(extra)
	near := make([dynamic]int)  // buildings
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
	for _ in 0..<2 { blur(grid, extra, spare) } // The radar also mixes neighbors.

	for &v, i in values { v = before[i] - SEEN * extra[i] }
	opened := make([]f32, count)
	defer delete(opened)
	copy(opened, values)
	spread(grid, opened, spare, -1)
	spread(grid, opened, spare, 1)
	for &v, i in values {
		v = math.lerp(v, opened[i], extra[i] / (extra[i] + 2))
		trust[i] = 1 if before[i] == 0 else 1 / (1 + (extra[i] / TRUST) * (extra[i] / TRUST)) // 0 is the sea
	}
	fill(values, trust, grid.size)

	for i in near { measure_building(grid, &list[i], before, values, first, measured) }

	result := make([]f32, width * ROWS)
	for &h, i in result {
		at := (first.y + i / width - grid.corner.y) * grid.size.x + first.x + i % width - grid.corner.x
		h   = before[at]
		if h != 0 && extra[at] > 0 { h = values[at] if values[at] != 0 else 0.1 } // Land stays land.
	}
	return result
}

// The height as the satellite measured it. 0 where there is no data, as it doesn't matter there.
@(private="file")
raw_height :: proc(source: Source, grid: Grid, x, y: int) -> f32 {
	row    := clamp(grid.corner.y + y, 0, 180 * ROWS - 1)
	width  := columns(row / ROWS) // Closer to the poles there are fewer.
	column := (grid.corner.x + x) %% (360 * grid.width) * width / grid.width
	square := &source.squares[row / ROWS][column / width]
	return square.mips[0][row % ROWS * width + column % width] if square.kind == .Land else 0
}

// Pixels are around their number: pixel 3 goes from 2.5 to 3.5.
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

// Calls `visit` for every small part of a pixel that is building.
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

// Finds high buildings that we don't know about. It usually sees less than there is, as the ground around it isn't bare either, so only when it's more
// than our guess. For known buildings, that was the best of several ways to combine both.
@(private="file")
measure_building :: proc(grid: Grid, b: ^Outline, before, ground: []f32, first: [2]int, measured: ^int) {
	LARGE :: 1500.0 // m²
	if b.known != .Guess || b.size < LARGE { return }
	middle := linalg.array_cast(linalg.round(on_grid(grid, b.middle)), int) + grid.corner - first
	if middle.x < 0 || middle.y < 0 || middle.x >= grid.width || middle.y >= ROWS { return } // another square does it

	Data :: struct { before, ground: []f32, sum, count: f64 }
	data := Data{before = before, ground = ground}
	visit_building(grid, b^, &data, proc(data: ^Data, pixel: int) {
		data.sum   += f64(data.before[pixel] - data.ground[pixel])
		data.count += 1
	})
	free_all(context.temp_allocator)
	if data.count == 0 { return }
	height := min(data.sum / data.count / SEEN, 150)
	if height <= b.height { return }
	b.height = height
	b.known  = .Satellite
	sync.atomic_add(measured, 1)
}

@(private="file")
blur :: proc(grid: Grid, values, spare: []f32) {
	copy(spare, values)
	w, h := grid.size.x, grid.size.y
	for y in 0..<h { for x in 1..<w - 1 { i := y * w + x; spare[i] = (values[i - 1] + 2 * values[i] + values[i + 1]) / 4 } }
	copy(values, spare)
	for y in 1..<h - 1 { for x in 0..<w { i := y * w + x; values[i] = (spare[i - w] + 2 * spare[i] + spare[i + w]) / 4 } }
}

// Each pixel becomes the highest within REACH of it, or with `sign` -1 the lowest.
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

// Step 3. `trust` is from 0 to 1.
@(private="file")
fill :: proc(values, trust: []f32, size: [2]int) {
	if size.x <= 1 && size.y <= 1 { return }
	half := (size + 1) / 2
	less, less_trust := make([]f32, half.x * half.y), make([]f32, half.x * half.y)
	defer { delete(less); delete(less_trust) }

	// The 4 groups around a pixel, and how much of it belongs to each: more to the closest.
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
