package terrain_tool

import "../../airports"
import "../../buildings"
import "../../earth"
import "../../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

/*
What the large files of OpenStreetMap know about airports: their outlines, lights that somebody drew, and radio beacons.

The rest of the generator leaves everything inside an outline alone, so there are no trees, buildings and small roads, only grass. What belongs
there is up to the airport itself.
*/
Airport_Area :: struct {
	ring:      []buildings.Point, // on the map, see `to_map`
	low, high: buildings.Point,
	grass:     [3]f32, // the usual color of the grass in it
}

@(private="file") Navigation :: struct {
	kind:   enum { Edge, Center, Touchdown, Papi, Beacon },
	beacon: airports.Beacon,
}

// Fills in the rest of the airports in `list`.
airports_details :: proc(list: []airports.Airport, area: terrain.Area, files: []Osm_File) -> (areas: []Airport_Area, beacons: []airports.Beacon, ok: bool) {
	fmt.println("Collecting what is in airports...")
	rings:  [dynamic]Outline_Ring
	points: [dynamic]Osm_Point(Navigation)
	for &file in files {
		if !aerodrome_rings(&file, &rings) {
			print_broken(file.path)
			return
		}
		some, good := osm_points(&file, Navigation, navigation_tags)
		if !good {
			print_broken(file.path)
			return
		}
		append(&points, ..some)
	}
	// Files overlap a bit, and threads find things in a random order.
	slice.sort_by(rings[:], proc(a, b: Outline_Ring) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	unique_rings := slice.unique_proc(rings[:], proc(a, b: Outline_Ring) -> bool { return a.id == b.id && a.order == b.order })
	slice.sort_by(points[:], proc(a, b: Osm_Point(Navigation)) -> bool { return a.id < b.id })
	unique_points := slice.unique_proc(points[:], proc(a, b: Osm_Point(Navigation)) -> bool { return a.id == b.id })

	found: [dynamic]Airport_Area
	used  := make([]bool, len(unique_rings))
	lights, mapped := 0, 0
	for &airport in list {
		own: [dynamic][]earth.Location
		for r in airport.runways {
			middle := to_map((degrees_of(r.ends[0].location) + degrees_of(r.ends[1].location)) / 2)
			for ring, i in unique_rings {
				if used[i] || !buildings.inside(ring.points, middle) { continue }
				used[i] = true
				a := Airport_Area{ring = ring.points}
				a.low, a.high = buildings.bounds(ring.points)
				append(&found, a)
				corners := make([]earth.Location, len(ring.points))
				for &corner, j in corners { corner = from_map(ring.points[j]) }
				append(&own, corners)
			}
		}
		airport.areas = own[:]
		for &r in airport.runways {
			count, from_map_ := runway_lights(&r, unique_points)
			lights += count
			mapped += from_map_
		}
	}

	stations: [dynamic]airports.Beacon
	for point in unique_points {
		if point.info.kind != .Beacon || point.place.y < area.south || point.place.y > area.north || point.place.x < area.west || point.place.x > area.east { continue }
		b := point.info.beacon
		b.location = earth.location_degrees(point.place.y, point.place.x, 0)
		append(&stations, b)
	}
	fmt.printfln("%d airport areas, %d runway lights, of which %d are on the map, and %d radio beacons", len(found), lights, mapped, len(stations))
	return found[:], stations[:], true
}

@(private="file")
degrees_of :: proc(l: earth.Location) -> [2]f64 { return {math.to_degrees(l.longitude), math.to_degrees(l.latitude)} }

// Which area a place on the map is in, or -1.
airport_area_at :: proc(areas: []Airport_Area, at: buildings.Point) -> int {
	for a, i in areas {
		if at.x < a.low.x || at.x > a.high.x || at.y < a.low.y || at.y > a.high.y { continue }
		if buildings.inside(a.ring, at) { return i }
	}
	return -1
}

location_on_map :: proc(l: earth.Location) -> buildings.Point { return to_map(degrees_of(l)) }

// Those that touch a tile, to not look at all of them for every place in it.
airport_areas_near :: proc(areas: []Airport_Area, tile: terrain.Tile) -> []Airport_Area {
	near := make([dynamic]Airport_Area, context.temp_allocator)
	low, high: buildings.Point = math.inf_f64(1), math.inf_f64(-1)
	STEPS :: 8 // tiles are curved on this map
	for i in 0..=STEPS {
		for j in 0..=STEPS {
			at  := location_on_map(terrain.tile_location(tile, [2]f64{f64(i), f64(j)} / STEPS * terrain.QUADS))
			low  = linalg.min(low, at)
			high = linalg.max(high, at)
		}
	}
	margin := (high - low) / 20
	low  -= margin
	high += margin
	for a in areas {
		if a.low.x <= high.x && a.high.x >= low.x && a.low.y <= high.y && a.high.y >= low.y { append(&near, a) }
	}
	return near[:]
}

// ---- Outlines

@(private="file") Outline_Ring :: struct { id: i64, order: int, points: []buildings.Point }

@(private="file")
aerodrome_rings :: proc(file: ^Osm_File, rings: ^[dynamic]Outline_Ring) -> (ok: bool) {
	Nothing :: struct {}
	is_aerodrome :: proc(tags: []Osm_Tag) -> (info: Nothing, wanted: bool) {
		for tag in tags { if tag.key == "aeroway" && tag.value == "aerodrome" { return {}, true } }
		return
	}
	relations := osm_relations(file, Nothing, is_aerodrome) or_return
	members: [dynamic]i64
	for relation in relations { for m in relation.members { if !m.inner { append(&members, m.way) } } }
	slice.sort(members[:])
	ways := osm_ways(file, Nothing, is_aerodrome, members[:]) or_return

	ids: [dynamic]i64
	for way in ways { append(&ids, ..way.nodes) }
	slice.sort(ids[:])
	numbers := slice.unique(ids[:])
	places  := make([][2]f64, len(numbers))
	for &p in places { p = math.nan_f64() }
	osm_nodes(file^, numbers, places) or_return

	add :: proc(rings: ^[dynamic]Outline_Ring, id: i64, order: int, nodes: []i64, ids: []i64, places: [][2]f64) {
		if ring, good := ring_on_map(nodes, ids, places); good { append(rings, Outline_Ring{id, order, slice.clone(ring)}) }
	}
	for way in ways { if way.wanted { add(rings, way.id, 0, way.nodes, numbers, places) } }
	for relation in relations {
		pieces := make([dynamic][]i64, context.temp_allocator)
		for m in relation.members {
			if m.inner { continue }
			for way in ways { if way.id == m.way { append(&pieces, way.nodes) } }
		}
		for nodes, order in join_pieces_of_rings(pieces[:]) { add(rings, -relation.id, order, nodes, numbers, places) }
	}
	return true
}

// ---- Lights

@(private="file")
navigation_tags :: proc(tags: []Osm_Tag) -> (info: Navigation, wanted: bool) {
	type, number: string
	for tag in tags {
		switch tag.key {
		case "navigationaid":
			switch tag.value {
			case "rwe":  return {kind = .Edge}, true
			case "rwc":  return {kind = .Center}, true
			case "tdz":  return {kind = .Touchdown}, true
			case "papi": return {kind = .Papi}, true
			}
		case "beacon:type":      type   = tag.value
		case "beacon:frequency": number = tag.value
		case "beacon:code":      info.beacon.code = tag.value
		case "name":             info.beacon.name = tag.value
		}
	}
	info.kind = .Beacon
	switch type {
	case "VOR", "DVOR":                                    info.beacon.kind = .VOR
	case "VOR/DME", "DVOR/DME", "VORTAC", "VOR-DME":       info.beacon.kind = .VOR_DME
	case "NDB", "NDB/DME":                                 info.beacon.kind = .NDB
	case:                                                  return
	}
	value := leading_number(number)
	info.beacon.frequency = value * (1000 if strings.contains(number, "k") || info.beacon.kind == .NDB else 1e6)
	usual := [2]f64{190e3, 1750e3} if info.beacon.kind == .NDB else [2]f64{108e6, 118e6}
	if info.beacon.code == "" || !(info.beacon.frequency >= usual[0] && info.beacon.frequency <= usual[1]) { return }
	info.beacon.code, _ = strings.replace_all(info.beacon.code, "\t", " ")
	info.beacon.name, _ = strings.replace_all(info.beacon.name, "\t", " ")
	info.beacon.code, info.beacon.name = strings.clone(info.beacon.code), strings.clone(info.beacon.name)
	return info, true
}

/*
Those on the map, if somebody drew nearly all of a kind, and the usual ones if we only know that a runway has lights. Then `lights` isn't
empty yet, see `our_airports`. A PAPI can also be next to a runway without lights.
*/
@(private="file")
runway_lights :: proc(r: ^airports.Runway, points: []Osm_Point(Navigation)) -> (count, mapped: int) {
	has_lights := len(r.lights) > 0
	shape  := airports.shape_make(r^)
	middle := degrees_of(r.ends[0].location) / 2 + degrees_of(r.ends[1].location) / 2
	edges, centers, bars, papis: [dynamic][2]f64 // along and across
	for point in points {
		if point.info.kind == .Beacon || linalg.length(point.place - middle) > 0.1 { continue }
		at   := airports.to_runway(shape, earth.position(earth.location_degrees(point.place.y, point.place.x, 0)))
		side := abs(at.y)
		if at.x < -5 || at.x > shape.length + 5 { continue }
		switch point.info.kind {
		case .Edge:      if abs(side - shape.half_width) < 8 && at.x > 5 && at.x < shape.length - 5 { append(&edges, at) }
		case .Center:    if side < 4                               { append(&centers, at) }
		case .Touchdown: if side > 5 && side < shape.half_width    { append(&bars, at) }
		case .Papi:      if side > shape.half_width && side < 100  { append(&papis, at) }
		case .Beacon:
		}
	}
	by_side :: proc(a, b: [2]f64) -> bool { return a.x < b.x if (a.y < 0) == (b.y < 0) else a.y < b.y }
	for list in ([][][2]f64{edges[:], centers[:], bars[:]}) { slice.sort_by(list, by_side) }

	rows: [dynamic]airports.Light_Row
	expected := 2 * (int(math.ceil(shape.length / airports.EDGE_SPACING)) - 1)
	drawn    := len(edges) * 10 >= expected * 7
	if has_lights || drawn {
		airports.lights_ends(r^, &rows)
		if drawn {
			mapped += len(edges)
			for at in edges { append(&rows, airports.Light_Row{.Edge, airports.edge_colors(r^, at.x), at, at, 1, airports.edge_candela(r^), 0}) }
		} else {
			airports.lights_edges(r^, &rows)
		}
		// Who drew the lights at the edges would have drawn these too.
		if len(centers) > 20 {
			mapped += len(centers)
			for at in centers { append(&rows, airports.Light_Row{.Flush, airports.center_colors(r^, at.x), at, at, 1, 250, 0}) }
		} else if !drawn && airports.for_large(r^) {
			airports.lights_center(r^, &rows)
		}
		if len(bars) > 20 {
			mapped += len(bars)
			for at in bars {
				from_start, from_end := at.x - r.ends[0].displaced, shape.length - r.ends[1].displaced - at.x
				seen := [2]airports.Light_Color{.White, .None} if from_start < from_end else [2]airports.Light_Color{.None, .White}
				append(&rows, airports.Light_Row{.Flush, seen, at, at, 1, 250, 0})
			}
		} else if !drawn && airports.for_large(r^) {
			airports.lights_touchdown(r^, &rows)
		}
	}

	// Some people draw every light of a PAPI, and others only one point for all four.
	for end in 0..<2 {
		found := false
		for side in ([2]f64{-1, 1}) {
			sum: [2]f64
			some := 0
			for at in papis {
				if (at.x < shape.length / 2) != (end == 0) || at.y * side < 0 { continue }
				sum  += at
				some += 1
			}
			if some == 0 { continue }
			found   = true
			mapped += 4
			place := sum / f64(some)
			// The closest one must not be on the runway.
			airports.lights_papi(end, {place.x, side * max(abs(place.y), shape.half_width + 10 + 13.5)}, &rows)
		}
		if !found && has_lights && airports.is_paved(r^) { airports.lights_papi(end, airports.papi_place(r^, end), &rows) }
	}
	r.lights = rows[:]
	for row in rows { count += row.count }
	return
}

// ---- The ground

// Only grass, except for water.
airports_into_tile :: proc(areas: []Airport_Area, tile: terrain.Tile, out: ^Tile_Layers) {
	if !out.has_cover { return }
	near := airport_areas_near(areas, tile)
	if len(near) == 0 { return }
	for y in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
		for x in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
			type := &out.cover[terrain.cover_index(x, y)]
			if type^ == .Water || type^ == .Unknown || type^ == .Grass { continue }
			if airport_area_at(near, location_on_map(terrain.tile_location(tile, [2]f64{f64(x), f64(y)} / 2))) >= 0 { type^ = .Grass }
		}
	}
}

// What the satellite sees there are taxiways and roofs, which would shine through the grass. So all of an area gets the average of its real grass.
airports_find_grass :: proc(areas: []Airport_Area, satellite: Satellite_Source, cover: Cover_Source) {
	STEPS :: 150
	for &a in areas {
		sum:   [3]f32
		count: f32
		for i in 0..<STEPS * STEPS {
			at := a.low + (a.high - a.low) * ([2]f64{f64(i % STEPS), f64(i / STEPS)} + 0.5) / STEPS
			if !buildings.inside(a.ring, at) { continue }
			place := degrees_of(from_map(at))
			if source_cover(cover, place.y, place.x) != .Grass { continue }
			if color := clean_color(satellite_sample(satellite, 0, place.y, place.x), .Grass); color != {} { sum += color; count += 1 }
		}
		a.grass = sum / count if count > 20 else {0.09, 0.105, 0.05}
	}
}

// ---- Roads and buildings

airports_remove_buildings :: proc(areas: []Airport_Area, list: []Outline) {
	count := 0
	for &b in list {
		if b.gone || airport_area_at(areas, b.middle) < 0 { continue }
		b.gone = true
		count += 1
	}
	fmt.printfln("%d buildings in airports left out", count)
}

// Large roads that go through an airport stay. Of the others, only the parts outside are left.
airports_cut_roads :: proc(areas: []Airport_Area, ways: []Osm_Way(terrain.Road_Kind), places: [][2]f64) -> []Osm_Way(terrain.Road_Kind) {
	result: [dynamic]Osm_Way(terrain.Road_Kind)
	for way in ways {
		if len(way.nodes) < 2 { continue }
		if way.info.class <= .Secondary {
			append(&result, way)
			continue
		}
		start := 0
		for node, i in way.nodes {
			if airport_area_at(areas, places[node]) < 0 { continue }
			part := way
			part.nodes = way.nodes[start:i]
			if len(part.nodes) >= 2 { append(&result, part) }
			start = i + 1
		}
		way := way
		way.nodes = way.nodes[start:]
		if len(way.nodes) >= 2 { append(&result, way) }
	}
	return result[:]
}

// Each beacon goes into the tile that it's in, see terrain.Layer.
beacons_by_tile :: proc(texts: ^map[terrain.Tile]string, list: []airports.Beacon, level: u8) {
	for beacon in list {
		tile, _ := terrain.tile_at(beacon.location, level)
		b := strings.builder_make()
		strings.write_string(&b, texts[tile])
		airports.write_beacon(&b, beacon)
		texts[tile] = strings.to_string(b)
	}
}
