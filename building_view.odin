package truenorth

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "earth"
import "forge:debug_draw"
import "terrain"

// Draws the building footprints and heights of the region files as lines, for verification.
Building_View :: struct {
	show:  bool,
	tiles: map[terrain.Tile][]terrain.Building, // cache of the tiles read so far, including empty ones
}

@(private="file", rodata)
OUTLINE_COLORS := [terrain.Building_Height][3]f32{
	.Mapped    = {0.1, 0.9, 0.2},
	.Floors    = {0.2, 0.5, 1},
	.Satellite = {1, 0.8, 0.1},
	.Guess     = {1, 0.15, 0.1},
}

building_view_destroy :: proc(view: ^Building_View) {
	for _, list in view.tiles { terrain.buildings_delete(list) }
	delete(view.tiles)
}

draw_building_outlines :: proc(lines: ^debug_draw.State, view: ^Building_View, ground: ^Ground, camera: [3]f64) {
	if !view.show { return }
	DISTANCE :: 2000   // m
	MOST     :: 14_000 // lines. The capacity of debug_draw is 16384 per frame.

	Near :: struct {
		tile:     terrain.Tile,
		building: terrain.Building,
		distance: f64,
	}
	near := make([dynamic]Near, context.temp_allocator)

	here     := earth.location(camera)
	first, _ := terrain.tile_at(here, terrain.BUILDINGS_LEVEL)
	last     := int(1) << terrain.BUILDINGS_LEVEL - 1
	for y in max(int(first.y) - 1, 0)..=min(int(first.y) + 1, last) {
		for x in max(int(first.x) - 1, 0)..=min(int(first.x) + 1, last) {
			tile := first
			tile.x, tile.y = u32(x), u32(y)
			to_meters := terrain.road_axes(tile)
			at        := terrain.tile_sample(tile, here) * (terrain.ROAD_STEPS / terrain.QUADS)
			for b in building_view_tile(view, ground, tile) {
				distance := linalg.length(to_meters * (linalg.array_cast(b.corners[0], f64) - at))
				if distance < DISTANCE { append(&near, Near{tile, b, distance}) }
			}
		}
	}

	// Limited by the line budget, so nearest first.
	slice.sort_by(near[:], proc(a, b: Near) -> bool { return a.distance < b.distance })
	left := MOST
	for n in near {
		left -= 2 * len(n.building.corners)
		if left < 0 { break }
		// Flat roof outline, at the building height above the lowest corner.
		places := make([]earth.Location, len(n.building.corners), context.temp_allocator)
		lowest := math.inf_f64(1)
		for &place, i in places {
			place = terrain.tile_location(n.tile, linalg.array_cast(n.building.corners[i], f64) * (f64(terrain.QUADS) / terrain.ROAD_STEPS))
			place.height = ground_height(ground, earth.position(place))
			lowest = min(lowest, place.height)
		}
		roof  := lowest + f64(n.building.height) / 10
		color := OUTLINE_COLORS[n.building.known]
		start := 0
		for end in n.building.ends {
			for i in start..<int(end) {
				next := i + 1 if i + 1 < int(end) else start
				from, to := places[i], places[next]
				bottom := earth.position(from)
				from.height, to.height = roof, roof
				debug_draw.line(lines, earth.position(from), earth.position(to), color, 2)
				debug_draw.line(lines, bottom, earth.position(from), color * 0.6, 1)
			}
			start = int(end)
		}
	}
}

@(private="file")
building_view_tile :: proc(view: ^Building_View, ground: ^Ground, tile: terrain.Tile) -> []terrain.Building {
	if list, known := view.tiles[tile]; known { return list }
	list: []terrain.Building
	for region in ground.regions {
		if !terrain.region_has(region, tile, .Buildings) { continue }
		err: terrain.Error
		list, err = terrain.region_read_buildings(region, tile)
		if err != nil { log.errorf("Cannot load buildings: %v", err) }
		break
	}
	view.tiles[tile] = list
	return list
}
