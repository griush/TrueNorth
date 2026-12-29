package generator

import "../buildings"
import "../earth"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"

/*
Rock types, for the choice of the ground material. In order of precedence:

1. Areas with a geological tag in OpenStreetMap.
2. The satellite albedo of bare ground: basalt is dark, and oxidized volcanic ash is dark red. As burnt areas, wet soil and slate are dark as well, this only
   applies in the vicinity of volcanoes, which are mapped far more completely than rocks. Shaded slopes are excluded.
   Desert sand is reddish and bright. Red sandstone has the same color, but forms cliffs, while the slip faces of dunes don't exceed 34 degrees.
   Sand also requires that almost all of the surroundings are bare.
3. The type of the closest bare ground, where the rock is covered by vegetation or buildings.

Measured in the Namib, 94% of bare ground is classified as sand, and none in the Grand Canyon or on El Hierro.
*/
@(private="file") CELL      :: 1.0 / 1200 // degrees, about 90 m
@(private="file") POINTS    :: 5          // samples per side of a cell
@(private="file") VICINITY  :: 12_000.0   // m, distance to a volcano
@(private="file") DARK      :: 0.15       // albedo. Includes weathered basalt: 99% of bare ground on El Hierro, with a median of 0.055.
@(private="file") DARK_RED  :: 0.17
@(private="file") REDNESS   :: 1.45       // ratio of red to green
@(private="file") SAND_BRIGHT  :: 0.12  // minimum albedo of sand
@(private="file") SAND_REDNESS :: 1.2
@(private="file") CLIFF        :: 37.0  // degrees, steeper than any dune
@(private="file") AROUND       :: 6     // cells, radius of the surroundings, about 550 m
@(private="file") MOST_CLIFFS  :: 0.02  // fraction of the surroundings
@(private="file") LEAST_BARE   :: 0.8
@(private="file") SHADED    :: 0.95       // ratio of blue to red, as shaded slopes only receive skylight

Rocks :: struct {
	corner: [2]f64, // west and south, in degrees
	size:   [2]int, // cells
	shares: [terrain.Rock][]f32, // fraction of the bare ground, row-major. Nil for Common, which is the remainder.
	tagged: []Maybe_Rock,          // from tags, with POINTS per side of a cell
}

Maybe_Rock :: bit_field u8 {
	rock:  terrain.Rock | 4,
	known: bool         | 1,
}

@(private="file")
rock_tags :: proc(tags: []Osm_Tag) -> (rock: terrain.Rock, wanted: bool) {
	for tag in tags {
		switch tag.key {
		case "geological": if tag.value == "volcanic_lava_field" || tag.value == "volcanic_lava_flow" { return .Volcanic, true }
		case "natural":    if tag.value == "sand" || tag.value == "dune" { return .Sand, true }
		}
	}
	return
}

@(private="file")
volcano_tags :: proc(tags: []Osm_Tag) -> (nothing: struct{}, wanted: bool) {
	for tag in tags { if tag == {"natural", "volcano"} || tag == {"geological", "volcanic_vent"} { return {}, true } }
	return
}

rocks_load :: proc(area: terrain.Area, files: []Osm_File, satellite: Satellite_Source, cover: Cover_Source, heights: Source) -> (rocks: Rocks, ok: bool) {
	MARGIN :: 32 // cells
	rocks.corner = {area.west, area.south} - MARGIN * CELL
	rocks.size   = linalg.array_cast(linalg.ceil([2]f64{area.east - area.west, area.north - area.south} / CELL), int) + 2 * MARGIN

	rings:     [dynamic]Osm_Ring(terrain.Rock)
	volcanoes: [dynamic][3]f64
	defer delete(volcanoes)
	for &file in files {
		osm_rings(&file, &rings, rock_tags) or_return
		points := osm_points(&file, struct{}, volcano_tags) or_return
		for p in points { append(&volcanoes, earth.position(earth.location_degrees(p.place.y, p.place.x, 0))) }
	}
	rocks.tagged = make([]Maybe_Rock, rocks.size.x * rocks.size.y * POINTS * POINTS)
	for ring in rings { ring_into_grid(rocks, ring) }

	count := rocks.size.x * rocks.size.y
	rocks.shares[.Volcanic], rocks.shares[.Sand] = make([]f32, count), make([]f32, count)
	trust, steep := make([]f32, count), make([]bool, count) // fraction of bare ground, and presence of cliffs
	defer { delete(trust); delete(steep) }
	Job :: struct {
		rocks:     Rocks,
		trust:     []f32,
		steep:     []bool,
		volcanoes: [][3]f64,
		satellite: Satellite_Source,
		cover:     Cover_Source,
		heights:   Source,
	}
	job := Job{rocks, trust, steep, volcanoes[:], satellite, cover, heights}
	parallel(rocks.size.y, os.get_processor_core_count(), &job, proc(job: ^Job, row: int) {
		for column in 0..<job.rocks.size.x {
			corner := job.rocks.corner + [2]f64{f64(column), f64(row)} * CELL
			index  := row * job.rocks.size.x + column
			job.steep[index] = steepest(job.heights, corner) > CLIFF
			bare, volcanic, sand: f32
			for i in 0..<POINTS * POINTS {
				at := corner + ([2]f64{f64(i % POINTS), f64(i / POINTS)} + 0.5) * CELL / POINTS
				if source_cover(job.cover, at.y, at.x) != .Bare { continue }
				color := satellite_sample(job.satellite, 0, at.y, at.x)
				if color == {} || color.b > color.r * SHADED { continue }
				bare += 1
				brightness := linalg.dot(color, [3]f32{0.25, 0.65, 0.1})
				if brightness < (DARK_RED if color.r > color.g * REDNESS else DARK) { volcanic += 1 }
				if brightness > SAND_BRIGHT && color.r > color.g * SAND_REDNESS { sand += 1 }
			}
			if bare == 0 { continue }
			position := earth.position(earth.location_degrees(corner.y + CELL / 2, corner.x + CELL / 2, 0))
			nearest  := math.inf_f64(1)
			for v in job.volcanoes { nearest = min(nearest, linalg.distance(v, position)) }
			job.rocks.shares[.Volcanic][index] = volcanic / bare if nearest < VICINITY else 0
			job.rocks.shares[.Sand][index]     = sand / bare
			job.trust[index]                   = bare / (POINTS * POINTS)
		}
	})
	parallel(rocks.size.y, os.get_processor_core_count(), &job, proc(job: ^Job, row: int) {
		size := job.rocks.size
		for column in 0..<size.x {
			bare, cliffs, cells: f32
			for y in max(row - AROUND, 0)..=min(row + AROUND, size.y - 1) {
				for x in max(column - AROUND, 0)..=min(column + AROUND, size.x - 1) {
					cells += 1
					bare  += job.trust[y * size.x + x]
					if job.steep[y * size.x + x] { cliffs += 1 }
				}
			}
			if bare < LEAST_BARE * cells || cliffs > MOST_CLIFFS * cells { job.rocks.shares[.Sand][row * size.x + column] = 0 }
		}
	})
	for share in rocks.shares { if share != nil { fill(share, trust, rocks.size) } }

	fmt.printf("Rocks: %d tagged areas, %d volcanoes", len(rings), len(volcanoes))
	for share, rock in rocks.shares {
		if share == nil { continue }
		most := 0
		for v in share { if v > 0.5 { most += 1 } }
		fmt.printf(", %.0f%% %v", f64(most) / f64(count) * 100, rock)
	}
	fmt.println()
	return rocks, true
}

rocks_into_tile :: proc(rocks: Rocks, tile: terrain.Tile, out: ^Tile_Layers) {
	if !out.has_cover { return }
	for y in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
		for x in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
			place := terrain.tile_location(tile, [2]f64{f64(x), f64(y)} / 2)
			out.cover[terrain.cover_index(x, y)].rock = rock_at(rocks, {math.to_degrees(place.longitude), math.to_degrees(place.latitude)})
		}
	}
}

// Scanline fill with the even-odd rule. Outlines can have more than 100,000 points, too many for a test per sample. The first ring takes precedence.
@(private="file")
ring_into_grid :: proc(rocks: Rocks, ring: Osm_Ring(terrain.Rock)) {
	Crossing :: struct { row: int, x: f64 }
	size      := rocks.size * POINTS
	crossings := make([dynamic]Crossing)
	defer delete(crossings)
	add :: proc(crossings: ^[dynamic]Crossing, rocks: Rocks, rows: int, points: []buildings.Point) {
		place :: proc(rocks: Rocks, p: buildings.Point) -> [2]f64 {
			at := from_map(p)
			return ([2]f64{math.to_degrees(at.longitude), math.to_degrees(at.latitude)} - rocks.corner) / CELL * POINTS - 0.5 // samples are at integers
		}
		if len(points) == 0 { return }
		a := place(rocks, points[len(points) - 1])
		for p in points {
			b := place(rocks, p)
			low, high := a if a.y < b.y else b, b if a.y < b.y else a
			for row in int(math.ceil(clamp(low.y, 0, f64(rows))))..<int(math.ceil(clamp(high.y, 0, f64(rows)))) {
				append(crossings, Crossing{row, math.lerp(low.x, high.x, (f64(row) - low.y) / (high.y - low.y))})
			}
			a = b
		}
	}
	add(&crossings, rocks, size.y, ring.points)
	for hole in ring.holes { add(&crossings, rocks, size.y, hole) }
	slice.sort_by(crossings[:], proc(a, b: Crossing) -> bool { return a.row < b.row if a.row != b.row else a.x < b.x })
	for i := 0; i + 1 < len(crossings); i += 2 {
		from, to := crossings[i], crossings[i + 1]
		for x in int(math.ceil(clamp(from.x, 0, f64(size.x))))..<int(math.ceil(clamp(to.x, 0, f64(size.x)))) {
			sample := &rocks.tagged[from.row * size.x + x]
			if !sample.known { sample^ = {rock = ring.kind, known = true} }
		}
	}
}

// `at` is longitude and latitude in degrees.
@(private="file")
rock_at :: proc(rocks: Rocks, at: [2]f64) -> terrain.Rock {
	sample := linalg.array_cast(linalg.floor((at - rocks.corner) / CELL * POINTS), int)
	if sample.x >= 0 && sample.y >= 0 && sample.x < rocks.size.x * POINTS && sample.y < rocks.size.y * POINTS {
		if tagged := rocks.tagged[sample.y * rocks.size.x * POINTS + sample.x]; tagged.known { return tagged.rock }
	}
	place := (at - rocks.corner) / CELL - 0.5
	cell  := linalg.array_cast(linalg.floor(place), int)
	t     := linalg.array_cast(place - linalg.floor(place), f32)
	if cell.x < 0 || cell.y < 0 || cell.x + 1 >= rocks.size.x || cell.y + 1 >= rocks.size.y { return .Common }
	i, w := cell.y * rocks.size.x + cell.x, rocks.size.x
	rock := terrain.Rock.Common
	most := f32(0.5)
	for share, kind in rocks.shares {
		if share == nil { continue }
		v := math.lerp(math.lerp(share[i], share[i + 1], t.x), math.lerp(share[i + w], share[i + w + 1], t.x), t.y)
		if v > most { rock, most = kind, v }
	}
	return rock
}

// Maximum slope in degrees within a cell.
@(private="file")
steepest :: proc(heights: Source, corner: [2]f64) -> f64 {
	STEP   :: 1.0 / 3600 // degrees, the resolution of the elevation model
	METERS :: 2 * STEP * earth.EQUATOR_RADIUS * math.RAD_PER_DEG
	height :: proc(heights: Source, at: [2]f64) -> f64 { return source_height(heights, earth.location_degrees(at.y, at.x, 0), 30) }
	most: f64
	for i in 0..<9 {
		at    := corner + ([2]f64{f64(i % 3), f64(i / 3)} + 0.5) * CELL / 3
		east  := (height(heights, at + {STEP, 0}) - height(heights, at - {STEP, 0})) / math.cos(math.to_radians(at.y))
		north := height(heights, at + {0, STEP}) - height(heights, at - {0, STEP})
		most   = max(most, math.sqrt(east * east + north * north) / METERS)
	}
	return math.to_degrees(math.atan(most))
}
