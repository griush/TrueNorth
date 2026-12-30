package generator

import "../airports"
import "../buildings"
import "../earth"
import "../roads"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"

/*
Airport features from the Geofabrik extracts: boundaries, aprons, taxiways, mapped lights and radio beacons.

The other generator stages exclude the area inside airport boundaries: trees, buildings and minor roads are omitted, and land cover is set to grass.
*/
Airport_Area :: struct {
	ring:      []buildings.Point, // projected, see `to_map`
	low, high: buildings.Point,
	airport:   int,    // index into the list
	grass:     [3]f32, // mean satellite albedo of its grass
	ground:    Smooth_Ground,
}

@(private="file") Navigation :: struct {
	kind:   enum { Edge, Center, Touchdown, Papi, Threshold, Beacon },
	beacon: airports.Beacon,
}

// Completes the airports in `list` with these features.
airports_details :: proc(list: []airports.Airport, area: terrain.Area, files: []Osm_File) -> (areas: []Airport_Area, beacons: []airports.Beacon, ok: bool) {
	fmt.println("Collecting airport features...")
	rings:  [dynamic]Osm_Ring(Ring_Kind)
	points: [dynamic]Osm_Point(Navigation)
	for &file in files {
		if !osm_rings(&file, &rings, ring_tags) {
			print_broken(file.path)
			return
		}
		append(&points, ..osm_points(file, Navigation, navigation_tags))
	}
	// Extracts overlap, and the thread order is not deterministic.
	slice.sort_by(rings[:], proc(a, b: Osm_Ring(Ring_Kind)) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	unique_rings := slice.unique_proc(rings[:], proc(a, b: Osm_Ring(Ring_Kind)) -> bool { return a.id == b.id && a.order == b.order })
	slice.sort_by(points[:], proc(a, b: Osm_Point(Navigation)) -> bool { return a.id < b.id })
	unique_points := slice.unique_proc(points[:], proc(a, b: Osm_Point(Navigation)) -> bool { return a.id == b.id })

	found: [dynamic]Airport_Area
	used  := make([]bool, len(unique_rings))
	lights, mapped := 0, 0
	for &airport, number in list {
		own: [dynamic][]earth.Location
		for r in airport.runways {
			middle := to_map((degrees_of(r.ends[0].location) + degrees_of(r.ends[1].location)) / 2)
			for ring, i in unique_rings {
				if used[i] || ring.kind.type != .Aerodrome || !buildings.inside(ring.points, middle) { continue }
				used[i] = true
				a := Airport_Area{ring = ring.points, airport = number}
				a.low, a.high = buildings.bounds(ring.points)
				append(&found, a)
				corners := make([]earth.Location, len(ring.points))
				for &corner, j in corners { corner = from_map(ring.points[j]) }
				append(&own, corners)
			}
		}
		airport.areas = own[:]
		for &r in airport.runways {
			runway_thresholds(&r, unique_points)
			count, from_map_ := runway_lights(&r, unique_points, is_american(airport.code))
			lights += count
			mapped += from_map_
		}
	}

	airports_add_aprons(list, found[:], unique_rings)

	stations: [dynamic]airports.Beacon
	for point in unique_points {
		if point.info.kind != .Beacon || point.place.y < area.south || point.place.y > area.north || point.place.x < area.west || point.place.x > area.east { continue }
		b := point.info.beacon
		b.location = earth.location_degrees(point.place.y, point.place.x, 0)
		append(&stations, b)
	}
	fmt.printfln("%d airport boundaries, %d runway lights, %d of them mapped, and %d radio beacons", len(found), lights, mapped, len(stations))
	return found[:], stations[:], true
}

@(private="file")
degrees_of :: proc(l: earth.Location) -> [2]f64 { return {math.to_degrees(l.longitude), math.to_degrees(l.latitude)} }

// Index of the boundary that contains a point, or -1.
airport_area_at :: proc(areas: []Airport_Area, at: buildings.Point) -> int {
	for a, i in areas {
		if at.x < a.low.x || at.x > a.high.x || at.y < a.low.y || at.y > a.high.y { continue }
		if buildings.inside(a.ring, at) { return i }
	}
	return -1
}

location_on_map :: proc(l: earth.Location) -> buildings.Point { return to_map(degrees_of(l)) }

// Boundaries that intersect a tile, as a broad phase for point queries.
airport_areas_near :: proc(areas: []Airport_Area, tile: terrain.Tile) -> []Airport_Area {
	near := make([dynamic]Airport_Area, context.temp_allocator)
	low, high: buildings.Point = math.inf_f64(1), math.inf_f64(-1)
	STEPS :: 8 // per side, as tile edges are curved in this projection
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

// ---- Polygons

Osm_Ring :: struct($Kind: typeid) {
	id:      i64,
	order:   int, // index, for features with several outer rings
	kind:    Kind,
	points:  []buildings.Point,
	holes:   [][]buildings.Point,
}

@(private="file") Ring_Kind :: struct {
	type:    enum { Aerodrome, Apron, Taxiway },
	surface: airports.Surface,
}

@(private="file")
ring_tags :: proc(tags: []Osm_Tag) -> (kind: Ring_Kind, wanted: bool) {
	type, surface: string
	is_area := false
	for tag in tags {
		switch tag.key {
		case "aeroway":      type = tag.value
		case "area:aeroway": type, is_area = tag.value, true
		case "area":         is_area ||= tag.value == "yes"
		case "type":         is_area ||= tag.value == "multipolygon"
		case "surface":      surface = tag.value
		}
	}
	switch type {
	case "aerodrome":             kind.type = .Aerodrome
	case "apron":                 kind.type = .Apron
	case "taxiway", "taxilane":   kind.type = .Taxiway
	case:                         return
	}
	if kind.type == .Taxiway && !is_area { return }
	// Default surface: concrete, as asphalt deforms under static aircraft loads.
	kind.surface = surface_from(surface, 3000) if surface != "" else .Concrete if kind.type == .Apron else .Asphalt
	return kind, kind.surface != .Grass
}

// Closed ways and multipolygons for which `parse` returns true. See `osm_ways`.
osm_rings :: proc(file: ^Osm_File, rings: ^[dynamic]Osm_Ring($Kind), parse: proc(tags: []Osm_Tag) -> (kind: Kind, wanted: bool), only_near := false) -> (ok: bool) {
	relations := osm_relations(file, Kind, parse) or_return
	members: [dynamic]i64
	for relation in relations { for m in relation.members { append(&members, m.way) } }
	slice.sort(members[:])
	ways := osm_ways(file, Kind, parse, members[:], only_near) or_return
	by_id := make(map[i64]int, len(ways))
	defer delete(by_id)
	for way, i in ways { by_id[way.id] = i }

	ids: [dynamic]i64
	for way in ways { append(&ids, ..way.nodes) }
	slice.sort(ids[:])
	numbers := slice.unique(ids[:])
	places  := make([][2]f64, len(numbers))
	for &p in places { p = math.nan_f64() }
	osm_nodes(file^, numbers, places) or_return

	for way in ways {
		if !way.wanted { continue }
		if ring, good := ring_on_map(way.nodes, numbers, places); good { append(rings, Osm_Ring(Kind){way.id, 0, way.info, slice.clone(ring), nil}) }
	}
	for relation in relations {
		pieces: [2][dynamic][]i64 // outer and inner rings
		for &list in pieces { list.allocator = context.temp_allocator }
		for m in relation.members {
			if i, found := by_id[m.way]; found { append(&pieces[int(m.inner)], ways[i].nodes) }
		}
		holes := make([dynamic][]buildings.Point, context.temp_allocator)
		for nodes in join_pieces_of_rings(pieces[1][:]) { if ring, good := ring_on_map(nodes, numbers, places); good { append(&holes, slice.clone(ring)) } }
		for nodes, order in join_pieces_of_rings(pieces[0][:]) {
			ring  := ring_on_map(nodes, numbers, places) or_continue
			inner := make([dynamic][]buildings.Point)
			for hole in holes { if buildings.inside(ring, buildings.point_inside(hole)) { append(&inner, hole) } }
			append(rings, Osm_Ring(Kind){-relation.id, order, relation.info, slice.clone(ring), inner[:]})
		}
	}
	return true
}

// Features are assigned to the airport boundary that contains them, or else to the nearest airport.
airport_of :: proc(list: []airports.Airport, areas: []Airport_Area, at: buildings.Point) -> int {
	FURTHEST :: 2000 // m from a runway. Small airfields often have no mapped boundary.
	if a := airport_area_at(areas, at); a >= 0 { return areas[a].airport }
	position := earth.position(from_map(at))
	nearest, best := f64(FURTHEST), -1
	for airport, i in list {
		if linalg.distance(earth.position(airport.location), position) > 10_000 { continue }
		for r in airport.runways {
			shape := airports.shape_make(r)
			if d := airports.distance_outside(shape, airports.to_runway(shape, position)); d < nearest { nearest, best = d, i }
		}
	}
	return best
}

@(private="file")
airports_add_aprons :: proc(list: []airports.Airport, areas: []Airport_Area, rings: []Osm_Ring(Ring_Kind)) {
	all := make([][dynamic]airports.Apron, len(list))
	count := 0
	for ring in rings {
		if ring.kind.type == .Aerodrome { continue }
		owner := airport_of(list, areas, ring.points[0])
		if owner < 0 { continue }
		apron := airports.Apron{ring.kind.surface, make([][]earth.Location, 1 + len(ring.holes))}
		for &out, i in apron.rings {
			from := ring.points if i == 0 else ring.holes[i - 1]
			out = make([]earth.Location, len(from))
			for p, j in from { out[j] = from_map(p) }
		}
		append(&all[owner], apron)
		count += 1
	}
	for &airport, i in list { airport.aprons = all[i][:] }
	fmt.printfln("%d aprons", count)
}

airports_add_taxiways :: proc(list: []airports.Airport, areas: []Airport_Area, lines: []Taxi_Line) {
	all := make([][dynamic]airports.Taxiway, len(list))
	total, known, drawn := 0.0, 0.0, 0.0 // m, statistics
	for line in lines {
		owner := airport_of(list, areas, line.knots[len(line.knots) / 2].at)
		if owner < 0 { continue }
		t := airports.Taxiway{name = line.kind.taxi.name, surface = line.kind.taxi.surface, is_lane = line.kind.taxi.is_lane}
		t.width  = f64(line.kind.width) / 4
		t.points = make([]airports.Taxiway_Point, len(line.knots))
		length := 0.0
		inside, steps := 0, 0
		for k, i in line.knots {
			t.points[i] = {from_map(k.at), k.bend if i < len(line.knots) - 1 else 0, line.junctions[i]}
			if i == len(line.knots) - 1 { break }
			arc := roads.Arc{k.at, line.knots[i + 1].at, k.bend}
			length += roads.arc_length(arc) / map_scale(k.at)
			for j in 0..<8 {
				steps  += 1
				inside += int(on_aprons(list[owner].aprons, from_map(roads.arc_point(arc, (f64(j) + 0.5) / 8))))
			}
		}
		total += length
		if t.width > 0 { known += length }
		if t.width == 0 { t.width = airports.usual_taxiway_width(list[owner]) }
		// The pavement is mapped as a polygon, so this is only the centerline.
		if inside * 10 >= steps * 9 { t.width = 0; drawn += length }
		append(&all[owner], t)
	}
	for &airport, i in list { airport.taxiways = all[i][:] }
	fmt.printfln("%.0f km of taxiways: %.0f km with a width tag, %.0f km covered by polygons", total / 1000, known / 1000, drawn / 1000)
}

on_aprons :: proc(list: []airports.Apron, at: earth.Location) -> bool {
	place := [2]f64{at.longitude, at.latitude}
	next: for apron in list {
		for ring, i in apron.rings {
			result := false
			for a, j in ring {
				b := ring[(j + 1) % len(ring)]
				if (a.latitude > place.y) != (b.latitude > place.y) && place.x < a.longitude + (b.longitude - a.longitude) * (place.y - a.latitude) / (b.latitude - a.latitude) { result = !result }
			}
			if result != (i == 0) { continue next }
		}
		return true
	}
	return false
}

/*
Smoothed terrain inside an airport. The elevation model includes parked aircraft, terminals and vegetation. As in `roads_into_ground`, a
morphological opening removes them while preserving slopes, followed by a blur.
*/
@(private="file") SMOOTH_MARGIN :: 8 // cells around the airport

Smooth_Ground :: struct {
	size:    [2]int,
	cell:    f64,   // cell size in map units
	heights: []f32,
	amounts: []f32, // blend weight, 0 outside to 1 inside
}

airports_smooth_ground :: proc(areas: []Airport_Area, heights: Source) {
	parallel(len(areas), os.get_processor_core_count(), &Smooth_Job{areas, heights}, proc(job: ^Smooth_Job, index: int) {
		CELL   :: 20.0 // m
		MARGIN :: SMOOTH_MARGIN
		BUMP   :: 3    // cells, filter radius
		a := &job.areas[index]
		scale := map_scale(a.low)
		g := &a.ground
		g.cell = CELL * scale
		size  := (a.high - a.low) / g.cell
		g.size = {int(size.x), int(size.y)} + 1 + 2 * MARGIN
		if g.size.x * g.size.y > 4_000_000 { g^ = {}; return }
		g.heights = make([]f32, g.size.x * g.size.y)
		g.amounts = make([]f32, g.size.x * g.size.y)
		spare    := make([]f32, g.size.x * g.size.y)
		defer delete(spare)
		for &h, i in g.heights {
			at := a.low + ([2]f64{f64(i % g.size.x), f64(i / g.size.x)} - MARGIN) * g.cell
			h = f32(source_height(job.heights, from_map(at), CELL))
			g.amounts[i] = 1 if buildings.inside(a.ring, at) else 0
			if math.is_nan(h) { h, g.amounts[i] = 0, 0 }
		}
		// Separable filter.
		window :: proc(from, to: []f32, size: [2]int, across: bool, reach: int, combine: proc(values: []f32) -> f32) {
			values: [16]f32
			for y in 0..<size.y {
				for x in 0..<size.x {
					count := 0
					for d in -reach..=reach {
						at := [2]int{x + d, y} if across else [2]int{x, y + d}
						if at.x < 0 || at.y < 0 || at.x >= size.x || at.y >= size.y { continue }
						values[count] = from[at.y * size.x + at.x]
						count += 1
					}
					to[y * size.x + x] = combine(values[:count])
				}
			}
		}
		lowest  :: proc(values: []f32) -> f32 { return slice.min(values) }
		highest :: proc(values: []f32) -> f32 { return slice.max(values) }
		average :: proc(values: []f32) -> f32 { return math.sum(values) / f32(len(values)) }
		both :: proc(values, spare: []f32, size: [2]int, reach: int, combine: proc(values: []f32) -> f32) {
			window(values, spare, size, true, reach, combine)
			window(spare, values, size, false, reach, combine)
		}
		both(g.heights, spare, g.size, BUMP, lowest)
		both(g.heights, spare, g.size, BUMP, highest)
		for _ in 0..<2 {
			both(g.heights, spare, g.size, 2, average)
			both(g.amounts, spare, g.size, 2, average)
		}
		for &amount in g.amounts { amount = math.smoothstep(f32(0.5), 0.95, amount) } // no change at the boundary
	})
}

@(private="file") Smooth_Job :: struct { areas: []Airport_Area, heights: Source }

@(private="file")
ground_look :: proc(g: Smooth_Ground, values: []f32, at: [2]f64) -> f64 {
	cell := [2]int{clamp(int(at.x), 0, g.size.x - 2), clamp(int(at.y), 0, g.size.y - 2)}
	t    := linalg.clamp(at - {f64(cell.x), f64(cell.y)}, 0, 1)
	i    := cell.y * g.size.x + cell.x
	return math.lerp(math.lerp(f64(values[i]), f64(values[i + 1]), t.x), math.lerp(f64(values[i + g.size.x]), f64(values[i + g.size.x + 1]), t.x), t.y)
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
		case "aeroway":
			if tag.value == "threshold" { return {kind = .Threshold}, true }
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

// By ICAO prefix: the United States and Canada.
@(private="file")
is_american :: proc(code: string) -> bool {
	return len(code) == 4 && (code[0] == 'K' || code[0] == 'C' || strings.has_prefix(code, "PA") || strings.has_prefix(code, "PH"))
}

// Displaced thresholds from mapped threshold nodes, which are more common than segments tagged as such.
@(private="file")
runway_thresholds :: proc(r: ^airports.Runway, points: []Osm_Point(Navigation)) {
	shape  := airports.shape_make(r^)
	middle := degrees_of(r.ends[0].location) / 2 + degrees_of(r.ends[1].location) / 2
	for point in points {
		if point.info.kind != .Threshold || linalg.length(point.place - middle) > 0.1 { continue }
		at := airports.to_runway(shape, earth.position(earth.location_degrees(point.place.y, point.place.x, 0)))
		if abs(at.y) > shape.half_width { continue }
		end := 0 if at.x < shape.length / 2 else 1
		displaced := at.x if end == 0 else shape.length - at.x
		if displaced > 10 && displaced < shape.length * 0.4 { r.ends[end].displaced = displaced } // otherwise at the end of the runway
	}
}

/*
Uses mapped lights if a type is nearly complete, and the standard layout if the runway is only known to be lit. In that case `lights` is
non-empty, see `runway_is_lit`. A PAPI can also exist without runway lighting.
*/
@(private="file")
runway_lights :: proc(r: ^airports.Runway, points: []Osm_Point(Navigation), american: bool) -> (count, mapped: int) {
	has_lights := len(r.lights) > 0
	shape  := airports.shape_make(r^)
	middle := degrees_of(r.ends[0].location) / 2 + degrees_of(r.ends[1].location) / 2
	edges, centers, bars, papis: [dynamic][2]f64 // along and across
	for point in points {
		if point.info.kind == .Beacon || point.info.kind == .Threshold || linalg.length(point.place - middle) > 0.1 { continue }
		at   := airports.to_runway(shape, earth.position(earth.location_degrees(point.place.y, point.place.x, 0)))
		side := abs(at.y)
		if at.x < -5 || at.x > shape.length + 5 { continue }
		switch point.info.kind {
		case .Edge:      if abs(side - shape.half_width) < 8 && at.x > 5 && at.x < shape.length - 5 { append(&edges, at) }
		case .Center:    if side < 4                               { append(&centers, at) }
		case .Touchdown: if side > 5 && side < shape.half_width    { append(&bars, at) }
		case .Papi:      if side > shape.half_width && side < 100  { append(&papis, at) }
		case .Threshold, .Beacon:
		}
	}
	by_side :: proc(a, b: [2]f64) -> bool { return a.x < b.x if (a.y < 0) == (b.y < 0) else a.y < b.y }
	for list in ([][][2]f64{edges[:], centers[:], bars[:]}) { slice.sort_by(list, by_side) }

	rows: [dynamic]airports.Light_Row
	expected := 2 * (int(math.ceil(shape.length / airports.EDGE_SPACING)) - 1)
	drawn    := len(edges) * 10 >= expected * 7
	if has_lights || drawn {
		airports.lights_ends(r^, &rows)
		for end in 0..<2 { airports.lights_approach(r^, end, american, &rows) }
		if drawn {
			mapped += len(edges)
			for at in edges { append(&rows, airports.Light_Row{.Edge, airports.edge_colors(r^, at.x), at, at, 1, airports.edge_candela(r^), 0}) }
		} else {
			airports.lights_edges(r^, &rows)
		}
		// Mapped edge lights imply that these are complete too.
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

	// A PAPI is mapped either as individual units or as a single node.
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
			// The innermost unit must be outside of the runway.
			airports.lights_papi(end, {place.x, side * max(abs(place.y), shape.half_width + 10 + 13.5)}, &rows)
		}
		if !found && has_lights && airports.is_paved(r^) { airports.lights_papi(end, airports.papi_place(r^, end), &rows) }
	}
	r.lights = rows[:]
	for row in rows { count += row.count }
	return
}

// ---- Terrain

// Applies smoothed terrain and grass cover, except for water. Must precede the runways, which define their own height.
airports_into_tile :: proc(areas: []Airport_Area, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) {
	near := airport_areas_near(areas, tile)
	if len(near) == 0 { return }
	sea := terrain.height_to_sample(header, 0)
	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			sample := &out.heights[terrain.sample_index(x, y)]
			if sample^ == terrain.NO_DATA || sample^ == sea { continue }
			at := location_on_map(terrain.tile_location(tile, {f64(x), f64(y)}))
			for a in near {
				g := a.ground
				if len(g.heights) == 0 || at.x < a.low.x || at.x > a.high.x || at.y < a.low.y || at.y > a.high.y { continue }
				place  := (at - a.low) / g.cell + SMOOTH_MARGIN
				amount := ground_look(g, g.amounts, place)
				if amount == 0 { continue }
				before := terrain.sample_to_height(header, sample^)
				height := math.lerp(before, ground_look(g, g.heights, place), amount)
				if before > 0 { height = max(height, 0.2) } // preserve land
				sample^ = terrain.height_to_sample(header, height)
			}
		}
	}
	if !out.has_cover { return }
	for y in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
		for x in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
			cell := &out.cover[terrain.cover_index(x, y)]
			if cell.type == .Water || cell.type == .Unknown || cell.type == .Grass { continue }
			if airport_area_at(near, location_on_map(terrain.tile_location(tile, [2]f64{f64(x), f64(y)} / 2))) >= 0 { cell.type = .Grass }
		}
	}
}

// Satellite albedo includes pavement and roofs, which would show through the grass. It is replaced by the mean albedo of the grass of this
// airport.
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

/*
Omits the buildings in the safety strip of the runways, where only small installations are allowed. Terminals, towers and hangars remain. Terminals that are
not at a large airport are marked as regional, including those of ferries and buses.
*/
airports_sort_buildings :: proc(list: []airports.Airport, areas: []Airport_Area, outlines: []Outline) {
	STRIP :: 45.0 // m, beside and beyond the runway
	count := 0
	for &b in outlines {
		if b.gone { continue }
		area := airport_area_at(areas, b.middle)
		if b.tags.use == .Terminal && (area < 0 || !list[areas[area].airport].large) { b.tags.use = .Regional_Terminal }
		if area < 0 { continue }
		for r in list[areas[area].airport].runways {
			project :: proc(l: earth.Location) -> [2]f64 { return to_map({math.to_degrees(l.longitude), math.to_degrees(l.latitude)}) }
			from, to := project(r.ends[0].location), project(r.ends[1].location)
			scale    := map_scale(from)
			step     := to - from
			along    := clamp(linalg.dot(b.middle - from, step) / max(linalg.dot(step, step), 1), 0, 1)
			if linalg.distance(b.middle, from + step * along) / scale > r.width / 2 + STRIP { continue }
			b.gone = true
			count += 1
			break
		}
	}
	fmt.printfln("%d buildings beside runways omitted", count)
}

// Major roads through an airport are preserved. Others are clipped to the outside.
airports_cut_roads :: proc(areas: []Airport_Area, ways: []Osm_Way(Way_Kind), places: [][2]f64) -> []Osm_Way(Way_Kind) {
	result: [dynamic]Osm_Way(Way_Kind)
	for way in ways {
		if len(way.nodes) < 2 { continue }
		if way.info.class <= .Secondary || way.info.class == .Taxiway {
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

// Beacons are stored in the tile that contains them, see terrain.Layer.
beacons_by_tile :: proc(texts: ^map[terrain.Tile]string, list: []airports.Beacon, level: u8) {
	for beacon in list {
		tile, _ := terrain.tile_at(beacon.location, level)
		b := strings.builder_make()
		strings.write_string(&b, texts[tile])
		airports.write_beacon(&b, beacon)
		texts[tile] = strings.to_string(b)
	}
}
