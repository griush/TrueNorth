package terrain_tool

import "../../earth"
import "../../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"

/*
The coast from OpenStreetMap, drawn by hand on top of aerial photos. The satellite that measured heights saw a sample every 30 m and
often confused calm water, sand and harbors.

Coastlines are lines with the land on their left and the sea on their right. So for any place, we look for the closest line: how far
it is, and on which side of it we are. Mainland or island makes no difference.
*/
Coast :: struct {
	segments: [dynamic][2][2]f64, // from and to, each longitude and latitude in degrees
	// A grid over the area, so that we don't have to try all segments.
	corner:   [2]f64,
	cell:     [2]f64, // degrees, about 250 m
	size:     [2]int,
	cells:    [][dynamic]i32, // segments that touch each cell
	near:     []i32,          // a segment close to its center, also if there are none in it. Not always the closest.
	is_land:  []Side,         // of cells without any coast in them
}

@(private="file") CELL :: 250.0 // m

Side :: enum u8 { Unknown, Sea, Land }

coast_load :: proc(area: terrain.Area) -> (coast: Coast, ok: bool) {
	fmt.println("Getting coastlines...")
	path := cached(fmt.tprintf(OSM_CACHE + "/coast_%v_%v_%v_%v.json", area.south, area.west, area.north, area.east))
	ways := osm_download(`way["natural"="coastline"]`, path, area) or_return
	for way in ways {
		for i in 1..<len(way.geometry) {
			a, b := way.geometry[i - 1], way.geometry[i]
			if a != b { append(&coast.segments, [2][2]f64{{a.lon, a.lat}, {b.lon, b.lat}}) }
		}
	}
	if len(coast.segments) == 0 { return coast, true } // nowhere near the sea

	middle       := math.to_radians((area.south + area.north) / 2)
	coast.corner  = {area.west, area.south}
	coast.cell    = CELL / earth.meters_per_degree(middle)
	extent       := ([2]f64{area.east, area.north} - coast.corner) / coast.cell
	coast.size    = {int(extent.x) + 1, int(extent.y) + 1}
	coast.cells   = make([][dynamic]i32, coast.size.x * coast.size.y)
	coast.near    = make([]i32, len(coast.cells))
	for &n in coast.near { n = -1 }
	for s, index in coast.segments {
		from, to := (s[0] - coast.corner) / coast.cell, (s[1] - coast.corner) / coast.cell
		low  := [2]int{int(math.floor(min(from.x, to.x))), int(math.floor(min(from.y, to.y)))}
		high := [2]int{int(math.floor(max(from.x, to.x))), int(math.floor(max(from.y, to.y)))}
		// The lines that leave the area still matter for the cells at its edge.
		low  = {clamp(low.x,  0, coast.size.x - 1), clamp(low.y,  0, coast.size.y - 1)}
		high = {clamp(high.x, 0, coast.size.x - 1), clamp(high.y, 0, coast.size.y - 1)}
		for y in low.y..=high.y {
			for x in low.x..=high.x {
				append(&coast.cells[y * coast.size.x + x], i32(index))
				coast.near[y * coast.size.x + x] = i32(index)
			}
		}
	}

	// Every cell tries what its neighbors found. Four times over the grid, from each corner, is enough to reach all.
	for pass in 0..<4 {
		for row in 0..<coast.size.y {
			for column in 0..<coast.size.x {
				x := column if pass % 2 == 0 else coast.size.x - 1 - column
				y := row if pass < 2 else coast.size.y - 1 - row
				near   := &coast.near[y * coast.size.x + x]
				center := coast.corner + ([2]f64{f64(x), f64(y)} + 0.5) * coast.cell
				best   := math.inf_f64(1)
				if near^ >= 0 { best, _ = distance_to(coast.segments[near^], center) }
				for dy in -1..=1 {
					for dx in -1..=1 {
						if x + dx < 0 || y + dy < 0 || x + dx >= coast.size.x || y + dy >= coast.size.y { continue }
						other := coast.near[(y + dy) * coast.size.x + x + dx]
						if other < 0 || other == near^ { continue }
						if d, _ := distance_to(coast.segments[other], center); d < best { near^, best = other, d }
					}
				}
			}
		}
	}
	// Is each cell land or sea? Where a cell has no coast in it, all of it is the same, and so are its neighbors without a coast. So we
	// only have to find out next to the coast, and from there it spreads like water ("flood fill").
	coast.is_land = make([]Side, len(coast.cells))
	todo: [dynamic][2]int
	defer delete(todo)
	for start_y in 0..<coast.size.y {
		for start_x in 0..<coast.size.x {
			index := start_y * coast.size.x + start_x
			if len(coast.cells[index]) > 0 || coast.is_land[index] != .Unknown { continue }
			next_to_coast := false
			for y in max(start_y - 1, 0)..=min(start_y + 1, coast.size.y - 1) {
				for x in max(start_x - 1, 0)..=min(start_x + 1, coast.size.x - 1) { next_to_coast ||= len(coast.cells[y * coast.size.x + x]) > 0 }
			}
			if !next_to_coast { continue }
			best := Closest{distance = math.inf_f64(1)}
			coast_look(&coast, coast.corner + ([2]f64{f64(start_x), f64(start_y)} + 0.5) * coast.cell, &best, {start_x, start_y}, 3)
			side := Side.Land if best.side >= 0 else .Sea
			coast.is_land[index] = side
			append(&todo, [2]int{start_x, start_y})
			for len(todo) > 0 {
				cell := pop(&todo)
				for step in ([4][2]int{{1, 0}, {-1, 0}, {0, 1}, {0, -1}}) {
					n := cell + step
					if n.x < 0 || n.y < 0 || n.x >= coast.size.x || n.y >= coast.size.y { continue }
					i := n.y * coast.size.x + n.x
					if len(coast.cells[i]) > 0 || coast.is_land[i] != .Unknown { continue }
					coast.is_land[i] = side
					append(&todo, n)
				}
			}
		}
	}
	fmt.printfln("%d pieces of coastline", len(coast.segments))
	return coast, true
}

// In meters. `side` is how far it is from the endless line through the segment: positive on its left, which is land.
@(private="file")
distance_to :: proc(segment: [2][2]f64, place: [2]f64) -> (distance, side: f64) {
	scale := earth.meters_per_degree(math.to_radians(place.y))
	along := (segment[1] - segment[0]) * scale
	from  := (place - segment[0]) * scale
	t     := clamp(linalg.dot(from, along) / linalg.dot(along, along), 0, 1)
	return linalg.length(from - along * t), linalg.cross(along, from) / linalg.length(along)
}

@(private="file")
Closest :: struct {
	distance, side: f64, // see `distance_to`
}

// Tries all segments in the cells around `cell`.
@(private="file")
coast_look :: proc(coast: ^Coast, place: [2]f64, best: ^Closest, cell: [2]int, cells: int) {
	for y in max(cell.y - cells, 0)..=min(cell.y + cells, coast.size.y - 1) {
		for x in max(cell.x - cells, 0)..=min(cell.x + cells, coast.size.x - 1) {
			for index in coast.cells[y * coast.size.x + x] {
				d, side := distance_to(coast.segments[index], place)
				// In a bend, the closest point belongs to two segments. The one that is less in line with us knows the side.
				if d < best.distance - 1e-3 || d < best.distance + 1e-3 && abs(side) > abs(best.side) { best^ = {d, side} }
			}
		}
	}
}

// Meters to the coast, negative in the sea. Exact up to `reach`, and further away about right.
@(private="file")
coast_distance :: proc(coast: ^Coast, place: [2]f64, reach: f64) -> f64 {
	at    := (place - coast.corner) / coast.cell
	cell  := [2]int{clamp(int(at.x), 0, coast.size.x - 1), clamp(int(at.y), 0, coast.size.y - 1)}
	index := cell.y * coast.size.x + cell.x
	best: Closest
	best.distance, best.side = distance_to(coast.segments[coast.near[index]], place)
	if best.distance < reach + CELL * 2 {
		coast_look(coast, place, &best, cell, int(min(best.distance, reach) / CELL * 1.1) + 1) // cells are not exactly as wide everywhere
	}
	is_land := best.side >= 0
	if coast.is_land[index] != .Unknown { is_land = coast.is_land[index] == .Land }
	return best.distance if is_land else -best.distance
}

@(private="file") LOWEST_LAND :: 0.2 // m, close to the coast

// Fills in `out.shore`, and makes the heights and the cover fit to it.
coast_into_tile :: proc(coast: ^Coast, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) {
	if len(coast.segments) == 0 {
		terrain.shore_from_heights(header, &out.heights, &out.shore)
		return
	}
	spacing := terrain.level_spacing(tile.level)
	reach   := min(spacing * 16, 1500)
	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			place  := terrain.tile_location(tile, {f64(x), f64(y)})
			meters := coast_distance(coast, {math.to_degrees(place.longitude), math.to_degrees(place.latitude)}, reach)
			i      := terrain.sample_index(x, y)
			out.shore[i] = terrain.shore_from_meters(meters, spacing)

			height := terrain.sample_to_height(header, out.heights[i])
			if math.is_nan(height) { continue }
			if out.shore[i] < 0 { height = 0 } else if height == 0 || meters < 100 { height = max(height, LOWEST_LAND) }
			out.heights[i] = terrain.height_to_sample(header, height)
		}
	}

	// The cover saw the coast somewhere else. Between the two there would be a narrow lake, so we make that a beach or a quay.
	STRIP :: 45.0 // m
	if !out.has_cover || spacing > STRIP * 2 { return }
	before := new(terrain.Cover_Map, context.temp_allocator)
	before^ = out.cover
	for y in 0..=terrain.COVER_QUADS {
		for x in 0..=terrain.COVER_QUADS {
			type := &out.cover[terrain.cover_index(x, y)]
			if type^ != .Water && type^ != .Unknown { continue }
			i := terrain.sample_index(x / 2, y / 2)
			if out.shore[i] < -terrain.SHORE_STEPS * 2 { continue }
			if terrain.shore_to_meters(out.shore[i], spacing) > STRIP { continue }
			// If there is still water when going further inland, it's a river or a lagoon.
			inland := [2]f64{f64(out.shore[i + 1]) - f64(out.shore[i - 1]), f64(out.shore[i + terrain.STRIDE]) - f64(out.shore[i - terrain.STRIDE])}
			further := linalg.normalize0(inland) * (STRIP * 2 / spacing * 2)
			other   := before[terrain.cover_index(clamp(x + int(further.x), 0, terrain.COVER_QUADS), clamp(y + int(further.y), 0, terrain.COVER_QUADS))]
			if other == .Water && type^ == .Water { continue }
			type^ = .Town if other == .Town else .Bare
		}
	}
}
