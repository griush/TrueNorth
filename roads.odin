package truenorth

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "earth"
import "forge:debug_draw"
import "roads"
import "terrain"

// Draws the road geometry of the region files as lines, for verification.
Road_View :: struct {
	lines, points: bool,
	tiles:         map[terrain.Tile][]terrain.Road, // cache of the tiles read so far, including empty ones
}

@(private="file", rodata)
ROAD_COLORS := [terrain.Road_Class][3]f32{
	.Motorway    = {0.1, 0.3, 1},
	.Trunk       = {0.1, 0.7, 0.3},
	.Primary     = {1, 0.05, 0.05},
	.Secondary   = {1, 0.3, 0},
	.Tertiary    = {1, 0.8, 0.1},
	.Local       = {1, 1, 1},
	.Residential = {0.7, 0.7, 0.7},
	.Service     = {0.4, 0.4, 0.4},
	.Track       = {0.35, 0.18, 0.06},
	.Taxiway     = {}, // not stored in tiles
}

road_view_destroy :: proc(view: ^Road_View) {
	for _, list in view.tiles { terrain.roads_delete(list) }
	delete(view.tiles)
}

draw_roads :: proc(lines: ^debug_draw.State, view: ^Road_View, ground: ^Ground, camera: [3]f64) {
	if !view.lines && !view.points { return }
	DISTANCE :: 3000 // m
	MOST     :: 14_000 // lines and points. The capacity of debug_draw is 16384 per frame.

	Piece :: struct {
		tile:     terrain.Tile,
		to_tile:  matrix[2, 2]f64, // from meters to samples
		arc:      roads.Arc,       // in meters
		kind:     terrain.Road_Kind,
		junction: bool, // at its end
		distance: f64,
	}
	pieces := make([dynamic]Piece, context.temp_allocator)

	here     := earth.location(camera)
	first, _ := terrain.tile_at(here, terrain.ROADS_LEVEL)
	last     := int(1) << terrain.ROADS_LEVEL - 1
	for y in max(int(first.y) - 1, 0)..=min(int(first.y) + 1, last) {
		for x in max(int(first.x) - 1, 0)..=min(int(first.x) + 1, last) {
			tile := first
			tile.x, tile.y = u32(x), u32(y)
			to_meters := terrain.road_axes(tile)
			to_tile   := linalg.inverse(to_meters * (terrain.ROAD_STEPS / terrain.QUADS))
			near      := to_meters * (terrain.tile_sample(tile, here) * (terrain.ROAD_STEPS / terrain.QUADS))
			for road in road_view_tile(view, ground, tile) {
				for p, i in road.points[:len(road.points) - 1] {
					next := road.points[i + 1]
					arc  := roads.Arc{to_meters * linalg.array_cast(p.at, f64), to_meters * linalg.array_cast(next.at, f64), f64(p.bend) / terrain.ROAD_BENDS}
					distance := min(linalg.distance(arc.from, near), linalg.distance(arc.to, near))
					if distance < DISTANCE { append(&pieces, Piece{tile, to_tile, arc, road.kind, next.junction, distance}) }
				}
			}
		}
	}

	// Limited by the line budget, so nearest first.
	slice.sort_by(pieces[:], proc(a, b: Piece) -> bool { return a.distance < b.distance })
	left := MOST
	for piece in pieces {
		// Segment length limited by curvature and terrain relief.
		steps := int(math.ceil(max(roads.arc_length(piece.arc) / 30, abs(math.atan(piece.arc.bend)) * 4 / 0.15, 1)))
		left -= steps + 1
		if left < 0 { break }
		before: [3]f64
		for i in 0..=steps {
			place := terrain.tile_location(piece.tile, piece.to_tile * roads.arc_point(piece.arc, f64(i) / f64(steps)))
			place.height = ground_height(ground, earth.position(place)) + 0.5
			position := earth.position(place)
			if view.lines && i > 0 {
				color := ROAD_COLORS[piece.kind.class] * (0.4 if .Tunnel in piece.kind.flags else 1)
				debug_draw.line(lines, before, position, color, 4 if piece.kind.class <= .Tertiary else 2)
			}
			before = position
		}
		if view.points { debug_draw.point(lines, before, {1, 1, 0} if piece.junction else {1, 1, 1}, 8 if piece.junction else 5) }
	}
}

@(private="file")
road_view_tile :: proc(view: ^Road_View, ground: ^Ground, tile: terrain.Tile) -> []terrain.Road {
	if list, known := view.tiles[tile]; known { return list }
	list: []terrain.Road
	for region in ground.regions {
		if !terrain.region_has(region, tile, .Roads) { continue }
		err: terrain.Error
		list, err = terrain.region_read_roads(region, tile)
		if err != nil { log.errorf("Cannot load roads: %v", err) }
		break
	}
	view.tiles[tile] = list
	return list
}
