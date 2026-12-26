package terrain_tool

import "../../airports"
import "../../earth"
import "../../roads"
import "../../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

/*
Roads from OpenStreetMap. There, a road is many pieces: a new one starts whenever something changes, such as its speed limit. So this first finds
out how all of them are connected:

	1. Where three or more meet is a junction. All pieces are cut there, which leaves "edges" from one junction to the next.
	2. At each end of an edge, we look for the one that continues it the best: straight on, and the same type of road. The others end there.
	3. Following those gives long roads that go through many junctions, and package roads makes one smooth curve out of each.
	4. Every tile gets the pieces of road that touch it.
*/
Roads :: map[terrain.Tile][dynamic]terrain.Road

// Curves can be this far from the points on the map, in meters, for each level. Less detailed tiles are only seen from far away.
@(private="file", rodata)
TOLERANCE := [terrain.ROADS_LEVEL + 1]f64{8 = 6, 9 = 3, 10 = 1.5, 11 = 0.75}

// What we assume if the map doesn't say it. `lane` and `sides` are in meters.
@(private="file")
Usual :: struct { lanes: int, lane, sides: f64 }
@(private="file", rodata)
USUAL := [terrain.Road_Class]Usual{
	.Motorway    = {4, 3.6, 5},
	.Trunk       = {2, 3.5, 3},
	.Primary     = {2, 3.5, 2},
	.Secondary   = {2, 3.25, 1},
	.Tertiary    = {2, 3, 0.5},
	.Local       = {2, 2.6, 0},
	.Residential = {2, 2.8, 0.5},
	.Service     = {1, 3.5, 0},
	.Track       = {1, 2.8, 0},
	.Taxiway     = {},
}

Way_Kind :: struct {
	using kind: terrain.Road_Kind,
	taxi:       Taxi_Kind,
}

// Taxiways are connected like roads, but then they go to their airport and not into tiles. Their width is 0 if the map doesn't say it.
Taxi_Kind :: struct {
	name:    string,
	is_lane: bool,
	surface: airports.Surface,
}

Taxi_Line :: struct {
	kind:      Way_Kind,
	knots:     []roads.Knot, // on the map
	junctions: []bool,
}

// The type of a road from its tags, and if it's one that cars or planes use.
road_kind :: proc(tags: []Osm_Tag) -> (kind: Way_Kind, ok: bool) {
	lanes, width := 0, 0.0
	surface, grade, name: string
	is_road, one_way, two_ways: bool
	for tag in tags {
		value := tag.value
		switch tag.key {
		case "highway":
			if strings.has_suffix(value, "_link") {
				kind.flags += {.Link}
				value = value[:len(value) - len("_link")]
			}
			is_road = true
			switch value {
			case "motorway":                                     kind.class = .Motorway
			case "trunk":                                        kind.class = .Trunk
			case "primary":                                      kind.class = .Primary
			case "secondary":                                    kind.class = .Secondary
			case "tertiary":                                     kind.class = .Tertiary
			case "unclassified", "road":                         kind.class = .Local
			case "residential", "living_street":                 kind.class = .Residential
			case "service", "raceway", "busway", "bus_guideway": kind.class = .Service
			case "track":                                        kind.class = .Track
			case:                                                return // paths, and roads that aren't built yet
			}
		case "aeroway":
			if value != "taxiway" && value != "taxilane" { return }
			is_road = true
			kind.class = .Taxiway
			if value == "taxilane" { kind.taxi.is_lane = true }
		case "taxiway", "taxiway:type": if value == "taxilane" { kind.taxi.is_lane = true }
		case "ref":                     name = value
		case "service":
			if value == "parking_aisle" || value == "drive-through" { return } // these belong to a parking lot, which we don't have
		case "area":
			if value == "yes" { return } // a square
		case "lanes":     lanes = strconv.parse_int(value) or_else 0
		case "width":
			value, _ = strings.remove_all(value, " m", context.temp_allocator)
			width = strconv.parse_f64(value) or_else 0
		case "surface":   surface = value
		case "tracktype": grade = value
		case "layer":     kind.layer = i8(clamp(strconv.parse_int(value) or_else 0, -5, 5))
		case "junction":  if value == "roundabout" || value == "circular" { kind.flags += {.Roundabout} }
		case "lit":       kind.flags += {.Unlit if value == "no" || value == "disused" else .Lit}
		case "bridge":    if value != "no" { kind.flags += {.Bridge} }
		case "tunnel":    if value != "no" { kind.flags += {.Tunnel} }
		case "oneway":
			switch value {
			case "yes", "true", "1": one_way = true
			case "-1", "reverse":    kind.flags += {.One_Way, .Backwards}
			case "no":               two_ways = true
			}
		}
	}
	if !is_road { return }
	if kind.class == .Taxiway {
		kind.taxi.surface = surface_from(surface, 3000)
		if kind.taxi.surface == .Grass { return } // there is grass already
		clean, _ := strings.replace_all(name, "\t", " ", context.temp_allocator)
		kind.taxi.name = strings.clone(clean)
		kind.flags &= {.Bridge, .Tunnel}
		kind.width  = u8(math.round(width * 4)) if width >= 4 && width <= airports.MAX_TAXIWAY_WIDTH else 0
		return kind, true
	}
	if one_way || !two_ways && (kind.class == .Motorway || .Roundabout in kind.flags) { kind.flags += {.One_Way} }

	switch surface {
	case "concrete", "concrete:plates", "concrete:lanes":                                                kind.surface = .Concrete
	case "paving_stones", "sett", "cobblestone", "unhewn_cobblestone", "bricks", "paved_stones", "wood": kind.surface = .Paving
	case "gravel", "fine_gravel", "compacted", "pebblestone", "rock", "chipseal":                        kind.surface = .Gravel
	case "unpaved", "ground", "dirt", "earth", "grass", "sand", "mud", "clay", "grass_paver":            kind.surface = .Dirt
	case "":
		if kind.class == .Track { kind.surface = .Asphalt if grade == "grade1" else .Gravel if grade == "grade2" else .Dirt }
	}

	usual := USUAL[kind.class]
	if lanes <= 0 {
		lanes = usual.lanes
		if .One_Way in kind.flags || .Link in kind.flags { lanes = max(lanes / 2, 1) }
		if width > 0 && width < 4.5 { lanes = 1 }
	}
	if !(width >= 1.5 && width <= 60) { width = f64(lanes) * usual.lane + usual.sides * (0.7 if .One_Way in kind.flags else 1) }
	kind.lanes = u8(min(lanes, 16))
	kind.width = u8(min(math.round(width * 4), 255))
	return kind, true
}

@(private="file")
Edge :: struct {
	way:         int,
	first, last: int,    // which of its nodes
	partners:    [2]int, // the edges that continue it before the first and after the last node, or -1. See `Edge_End`.
	used:        bool,
}

// Two times the number of an edge, and 1 more for its last node.
@(private="file")
Edge_End :: int

@(private="file")
Network :: struct {
	ways:   []Osm_Way(Way_Kind),
	places: [][2]f64,  // of each node, on a map where angles are right. The numbers of nodes in `ways` are indices here.
	degree: []u8,      // how many pieces of road leave from each node
	edges:  []Edge,
	area:   terrain.Area,
	mutex:  sync.Mutex, // for what is below
	roads:  Roads,
	taxiways: [dynamic]Taxi_Line,
	points_before, points_after: int,
	length: [terrain.Road_Class]f64, // m
}

roads_load :: proc(area: terrain.Area, files: []Osm_File, airport_areas: []Airport_Area, max_level: u8) -> (result: Roads, taxiways: []Taxi_Line, ok: bool) {
	fmt.println("Connecting roads...")
	n := Network{area = area}
	ways: [dynamic]Osm_Way(Way_Kind)
	ids:  []i64
	{
		for &file in files {
			some, good := osm_ways(&file, Way_Kind, road_kind)
			if !good {
				print_broken(file.path)
				return
			}
			append(&ways, ..some)
		}
		// Roads that go from one file to another are in both.
		slice.sort_by(ways[:], proc(a, b: Osm_Way(Way_Kind)) -> bool { return a.id < b.id })
		n.ways = slice.unique_proc(ways[:], proc(a, b: Osm_Way(Way_Kind)) -> bool { return a.id == b.id })

		all: [dynamic]i64
		for way in n.ways { append(&all, ..way.nodes) }
		slice.sort(all[:])
		ids = slice.unique(all[:])
		n.places = make([][2]f64, len(ids))
		for &p in n.places { p = math.nan_f64() }
		for file in files {
			if !osm_nodes(file, ids, n.places) {
				print_broken(file.path)
				return
			}
		}
	}

	for &way in n.ways {
		count := 0
		for id in way.nodes {
			index, _ := slice.binary_search(ids, id)
			if math.is_nan(n.places[index].x) { continue } // the edge of the file
			way.nodes[count] = i64(index)
			count += 1
		}
		way.nodes = way.nodes[:count]
		if count < 2 || !touches_area(n, way.nodes) { way.nodes = nil }
	}
	for &p in n.places { p = to_map(p) }
	n.ways = airports_cut_roads(airport_areas, n.ways, n.places)

	connect_edges(&n)
	follow_edges(&n, max_level)

	total := 0.0
	for l in n.length { total += l }
	fmt.printfln("%.0f km of roads: %d points became %d", total / 1000, n.points_before, n.points_after)
	slice.sort_by(n.taxiways[:], proc(a, b: Taxi_Line) -> bool {
		if a.knots[0].at != b.knots[0].at { return a.knots[0].at.x < b.knots[0].at.x if a.knots[0].at.x != b.knots[0].at.x else a.knots[0].at.y < b.knots[0].at.y }
		return a.knots[1].at.x < b.knots[1].at.x if a.knots[1].at.x != b.knots[1].at.x else a.knots[1].at.y < b.knots[1].at.y
	})
	return n.roads, n.taxiways[:], true
}

@(private="file")
touches_area :: proc(n: Network, nodes: []i64) -> bool {
	low, high: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
	for node in nodes {
		low  = linalg.min(low, n.places[node])
		high = linalg.max(high, n.places[node])
	}
	return low.x <= n.area.east && high.x >= n.area.west && low.y <= n.area.north && high.y >= n.area.south
}

// Mercator: longitude and latitude to a flat map with the right angles, which is what curves need. The further from the equator, the larger
// everything is.
to_map :: proc(degrees: [2]f64) -> [2]f64 {
	return {math.to_radians(degrees.x), math.atanh(math.sin(math.to_radians(degrees.y)))} * earth.EQUATOR_RADIUS
}

from_map :: proc(at: [2]f64) -> earth.Location {
	return {longitude = at.x / earth.EQUATOR_RADIUS, latitude = math.asin(math.tanh(at.y / earth.EQUATOR_RADIUS))}
}

// How many units a meter is.
map_scale :: proc(at: [2]f64) -> f64 { return math.cosh(at.y / earth.EQUATOR_RADIUS) }

// Steps 1 and 2.
@(private="file")
connect_edges :: proc(n: ^Network) {
	n.degree = make([]u8, len(n.places))
	for way in n.ways {
		for node, i in way.nodes {
			n.degree[node] = min(n.degree[node], 250) + (1 if i == 0 || i == len(way.nodes) - 1 else 2)
		}
	}
	edges: [dynamic]Edge
	for way, w in n.ways {
		first := 0
		for i in 1..<len(way.nodes) {
			if n.degree[way.nodes[i]] >= 3 || i == len(way.nodes) - 1 {
				append(&edges, Edge{way = w, first = first, last = i, partners = -1})
				first = i
			}
		}
	}
	n.edges = edges[:]

	Leaving :: struct {
		node:      i64,
		end:       Edge_End,
		direction: [2]f64, // away from the node
	}
	leaving := make([]Leaving, len(edges) * 2)
	defer delete(leaving)
	for edge, e in edges {
		nodes := n.ways[edge.way].nodes[edge.first:edge.last + 1]
		for side in 0..<2 {
			from := n.places[nodes[0 if side == 0 else len(nodes) - 1]]
			step: [2]f64
			// The first few meters are often drawn in a hurry.
			for i in 1..<len(nodes) {
				step = n.places[nodes[i if side == 0 else len(nodes) - 1 - i]] - from
				if linalg.length(step) > 5 * map_scale(from) { break }
			}
			leaving[e * 2 + side] = {nodes[0 if side == 0 else len(nodes) - 1], e * 2 + side, linalg.normalize0(step)}
		}
	}
	slice.sort_by(leaving, proc(a, b: Leaving) -> bool { return a.node < b.node if a.node != b.node else a.end < b.end })

	Pair :: struct { a, b: Edge_End, cost: f64 }
	pairs: [dynamic]Pair
	defer delete(pairs)
	for start := 0; start < len(leaving); {
		stop := start + 1
		for stop < len(leaving) && leaving[stop].node == leaving[start].node { stop += 1 }
		here := leaving[start:stop]
		start = stop

		clear(&pairs)
		for a, i in here {
			for b in here[i + 1:] {
				if len(here) == 2 {
					append(&pairs, Pair{a.end, b.end, 0})
					continue
				}
				kind_a, kind_b := n.ways[edges[a.end / 2].way].info, n.ways[edges[b.end / 2].way].info
				around := .Roundabout in kind_a.flags && .Roundabout in kind_b.flags
				turn   := math.to_degrees(math.acos(clamp(-linalg.dot(a.direction, b.direction), -1, 1)))
				if turn > (80 if around else 45) { continue }
				// One must go in and the other out.
				if .One_Way in kind_a.flags && .One_Way in kind_b.flags && (a.end & 1 == b.end & 1) == ((.Backwards in kind_a.flags) == (.Backwards in kind_b.flags)) { continue }
				cost := turn + 10 * abs(f64(kind_a.class) - f64(kind_b.class))
				if (.Link in kind_a.flags) != (.Link in kind_b.flags) { cost += 15 }
				if (.Roundabout in kind_a.flags) != (.Roundabout in kind_b.flags) { cost += 90 }
				append(&pairs, Pair{a.end, b.end, cost})
			}
		}
		slice.sort_by(pairs[:], proc(a, b: Pair) -> bool { return a.cost < b.cost if a.cost != b.cost else a.a < b.a if a.a != b.a else a.b < b.b })
		for p in pairs {
			if edges[p.a / 2].partners[p.a & 1] >= 0 || edges[p.b / 2].partners[p.b & 1] >= 0 { continue }
			edges[p.a / 2].partners[p.a & 1] = p.b
			edges[p.b / 2].partners[p.b & 1] = p.a
		}
	}
}

// Steps 3 and 4.
@(private="file")
follow_edges :: proc(n: ^Network, max_level: u8) {
	Chain :: struct {
		steps:  []Edge_End, // the end where we enter each edge
		closed: bool,
	}
	chains: [dynamic]Chain
	follow :: proc(n: ^Network, start: Edge_End, chains: ^[dynamic]Chain) {
		steps: [dynamic]Edge_End
		at := start
		for at >= 0 && !n.edges[at / 2].used {
			n.edges[at / 2].used = true
			append(&steps, at)
			at = n.edges[at / 2].partners[1 - at & 1]
		}
		append(chains, Chain{steps[:], at == start})
	}
	for edge, e in n.edges {
		for side in 0..<2 { if !n.edges[e].used && edge.partners[side] < 0 { follow(n, e * 2 + side, &chains) } }
	}
	for edge, e in n.edges { if !edge.used { follow(n, e * 2, &chains) } } // what is left are circles

	Job :: struct {
		n:         ^Network,
		chains:    []Chain,
		max_level: u8,
	}
	job := Job{n, chains[:], max_level}
	BATCH :: 64
	parallel((len(chains) + BATCH - 1) / BATCH, os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		for chain in job.chains[index * BATCH:min((index + 1) * BATCH, len(job.chains))] {
			make_road(job.n, chain.steps, chain.closed, job.max_level)
		}
	})
}

// A part of a road where nothing changes.
@(private="file")
Stretch :: struct {
	point: int, // where it starts
	kind:  Way_Kind,
}

@(private="file")
make_road :: proc(n: ^Network, steps: []Edge_End, closed: bool, max_level: u8) {
	points    := make([dynamic]roads.Point, context.temp_allocator)
	junctions := make([dynamic]bool, context.temp_allocator)
	stretches := make([dynamic]Stretch, context.temp_allocator)
	for step in steps {
		edge  := n.edges[step / 2]
		way   := n.ways[edge.way]
		kind  := way.info
		if step & 1 == 1 && .One_Way in kind.flags { kind.flags ~= {.Backwards} }
		if len(stretches) == 0 || stretches[len(stretches) - 1].kind != kind {
			at := max(len(points) - 1, 0)
			append(&stretches, Stretch{at, kind})
			if len(points) > 0 { points[at].fixed = true }
		}
		count := edge.last - edge.first + 1
		for i in 0..<count {
			node := way.nodes[edge.first + i if step & 1 == 0 else edge.last - i]
			if i == 0 && len(points) > 0 { continue } // the last one of the edge before
			is_junction := n.degree[node] >= 3
			append(&points, roads.Point{n.places[node], is_junction || len(points) == 0})
			append(&junctions, is_junction)
		}
	}
	points[len(points) - 1].fixed = true
	scale := map_scale(points[len(points) / 2].at)

	for level := min(max_level, terrain.ROADS_LEVEL); level >= terrain.ROADS_MIN_LEVEL; level -= 1 {
		until := terrain.ROADS_UNTIL[level]
		wanted := false
		for s in stretches { wanted ||= s.kind.class < until || level == terrain.ROADS_LEVEL }
		if !wanted { break }
		TAXIWAY_TOLERANCE :: 0.3 // there are lines on them
		tolerance := TAXIWAY_TOLERANCE if stretches[0].kind.class == .Taxiway else TOLERANCE[level]
		knots     := roads.fit(points[:], tolerance, scale, closed, context.temp_allocator)
		if len(knots) < 2 { continue }

		along := 0.0
		s     := 0
		first := 0
		for k in 1..<len(knots) {
			is_last := k == len(knots) - 1
			source  := knots[k].source
			if !is_last && (source < 0 || s + 1 == len(stretches) || stretches[s + 1].point > source) { continue }
			some   := knots[first:k + 1]
			length := 0.0
			for a, i in some[:len(some) - 1] { length += roads.arc_length({a.at, some[i + 1].at, a.bend}) / scale }
			if kind := stretches[s].kind; kind.class < until || level == terrain.ROADS_LEVEL {
				if kind.class == .Taxiway { add_taxiway(n, some, junctions[:], kind) } else { put_in_tiles(n, some, junctions[:], kind, along, scale, level) }
				if level == terrain.ROADS_LEVEL {
					sync.guard(&n.mutex)
					n.length[kind.class] += length
					n.points_after += len(some)
				}
			}
			along += length
			first  = k
			for s + 1 < len(stretches) && stretches[s + 1].point <= source { s += 1 }
		}
	}
	sync.guard(&n.mutex)
	n.points_before += len(points)
}

@(private="file")
add_taxiway :: proc(n: ^Network, knots: []roads.Knot, junctions: []bool, kind: Way_Kind) {
	line := Taxi_Line{kind, slice.clone(knots), make([]bool, len(knots))}
	for k, i in knots { line.junctions[i] = k.source >= 0 && junctions[k.source] }
	sync.guard(&n.mutex)
	append(&n.taxiways, line)
}

// Adds a stretch of road to all tiles that it touches.
@(private="file")
put_in_tiles :: proc(n: ^Network, knots: []roads.Knot, junctions: []bool, kind: Way_Kind, along, scale: f64, level: u8) {
	Part :: struct {
		tile:  terrain.Tile,
		first: int, // knots
		last:  int,
		start: f64,
	}
	open  := make([dynamic]Part, context.temp_allocator)
	tiles := make([dynamic]terrain.Tile, context.temp_allocator)

	finish :: proc(n: ^Network, part: Part, knots: []roads.Knot, junctions: []bool, kind: Way_Kind) {
		points := make([]terrain.Road_Point, part.last - part.first + 1)
		for &p, i in points {
			k  := knots[part.first + i]
			at := terrain.tile_sample(part.tile, from_map(k.at)) * (terrain.ROAD_STEPS / terrain.QUADS)
			p = {
				at       = {i32(math.round(at.x)), i32(math.round(at.y))},
				bend     = i16(math.round(clamp(k.bend, -1, 1) * terrain.ROAD_BENDS)),
				junction = k.source >= 0 && junctions[k.source],
			}
		}
		points[len(points) - 1].bend = 0
		sync.guard(&n.mutex)
		if part.tile not_in n.roads { n.roads[part.tile] = {} }
		append(&n.roads[part.tile], terrain.Road{kind = kind.kind, start = u32(part.start), points = points})
	}

	tile_size := terrain.level_spacing(level) * terrain.QUADS
	margin    := (f64(kind.width) / 8 + 6) / terrain.level_spacing(level) // for its half width and what is next to it, in samples
	along     := along
	for k in 0..<len(knots) - 1 {
		arc := roads.Arc{knots[k].at, knots[k + 1].at, knots[k].bend}
		length := roads.arc_length(arc) / scale
		clear(&tiles)
		pieces := int(math.ceil(length / min(tile_size / 50, 40)))
		for i in 0..=pieces {
			place := from_map(roads.arc_point(arc, f64(i) / f64(pieces)))
			tile, sample := terrain.tile_at(place, level)
			for y in -1..=1 {
				for x in -1..=1 {
					side := sample + {f64(x), f64(y)} * margin
					touched := tile
					last := u32(1) << level - 1
					if side.x < 0 && tile.x > 0 { touched.x -= 1 } else if side.x > terrain.QUADS && tile.x < last { touched.x += 1 }
					if side.y < 0 && tile.y > 0 { touched.y -= 1 } else if side.y > terrain.QUADS && tile.y < last { touched.y += 1 }
					if !slice.contains(tiles[:], touched) { append(&tiles, touched) }
				}
			}
		}
		for tile in tiles {
			known := false
			for &part in open {
				if part.tile == tile && part.last == k { part.last, known = k + 1, true }
			}
			if !known { append(&open, Part{tile, k, k + 1, along}) }
		}
		along += length
		for i := 0; i < len(open); {
			if open[i].last > k { i += 1; continue }
			finish(n, open[i], knots, junctions, kind)
			unordered_remove(&open, i)
		}
	}
	for part in open { finish(n, part, knots, junctions, kind) }
}

// The order in which they are made is random, as many threads do it.
roads_sorted :: proc(list: []terrain.Road) -> []terrain.Road {
	slice.sort_by(list, proc(a, b: terrain.Road) -> bool {
		if a.class != b.class { return a.class < b.class }
		if a.points[0].at.y != b.points[0].at.y { return a.points[0].at.y < b.points[0].at.y }
		if a.points[0].at.x != b.points[0].at.x { return a.points[0].at.x < b.points[0].at.x }
		if a.points[1].at.y != b.points[1].at.y { return a.points[1].at.y < b.points[1].at.y }
		return a.points[1].at.x < b.points[1].at.x
	})
	return list
}

/*
Makes the ground along roads smooth. Satellites measured the top of buildings and trees too, so without this streets would go up and down.

Bumps along a road that are shorter than 100 m or so are not real, as nobody builds roads like that. So each height becomes the lowest one around
it, and then the highest one of those around it: that removes bumps, but leaves slopes as they are ("morphological opening").

Neighbors must agree about their edge, so this also looks at all roads in the tiles around this one.
*/
roads_into_ground :: proc(source: ^Region_Source, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) {
	if tile.level != terrain.ROADS_LEVEL { return }
	STEP  :: 10.0 // m
	BUMP  :: 5    // steps, to both sides
	LEVEL :: 12.0 // m next to the road that are as high as it is. The closest heights that we store can be 14 m away.
	FADE  :: 35.0 // m, from there to the ground as it was
	spacing := terrain.level_spacing(tile.level)

	Sum :: struct { heights, weights, most: f64 }
	sums := make([]Sum, terrain.STRIDE * terrain.STRIDE, context.temp_allocator)
	places, points: [dynamic][2]f64 // in samples of this tile, and in meters
	heights, lowest: [dynamic]f64
	places.allocator, points.allocator, heights.allocator, lowest.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator, context.temp_allocator

	last := int(1) << tile.level - 1
	for y in max(int(tile.y) - 1, 0)..=min(int(tile.y) + 1, last) {
		for x in max(int(tile.x) - 1, 0)..=min(int(tile.x) + 1, last) {
			other := terrain.Tile{tile.face, tile.level, u32(x), u32(y)}
			shift := [2]f64{f64(x) - f64(tile.x), f64(y) - f64(tile.y)} * terrain.QUADS
			axes  := terrain.road_axes(other) * (terrain.ROAD_STEPS / terrain.QUADS) // from samples to meters
			back  := linalg.inverse(axes)
			for road in source.roads[other] {
				if .Bridge in road.flags || .Tunnel in road.flags { continue }
				reach := (f64(road.width) / 8 + LEVEL + FADE) / spacing * 1.1
				near  := false
				for p in road.points {
					at  := linalg.array_cast(p.at, f64) * (f64(terrain.QUADS) / terrain.ROAD_STEPS) + shift
					near ||= at.x > -reach - 80 && at.y > -reach - 80 && at.x < terrain.QUADS + reach + 80 && at.y < terrain.QUADS + reach + 80
				}
				if !near { continue }

				clear(&places); clear(&points); clear(&heights); clear(&lowest)
				on_land := true
				for p, i in road.points[:len(road.points) - 1] {
					from := axes * (linalg.array_cast(p.at, f64) * (f64(terrain.QUADS) / terrain.ROAD_STEPS))
					to   := axes * (linalg.array_cast(road.points[i + 1].at, f64) * (f64(terrain.QUADS) / terrain.ROAD_STEPS))
					arc  := roads.Arc{from, to, f64(p.bend) / terrain.ROAD_BENDS}
					steps := max(int(math.round(roads.arc_length(arc) / STEP)), 1)
					for j in (0 if i == 0 else 1)..=steps {
						at     := back * roads.arc_point(arc, f64(j) / f64(steps))
						height := source_height(source.heights, terrain.tile_location(other, at), spacing)
						on_land &&= !math.is_nan(height)
						append(&places, at + shift)
						append(&points, axes * (at + shift))
						append(&heights, height)
					}
				}
				if !on_land { continue }
				resize(&lowest, len(heights))
				around :: proc(list: []f64, i, steps: int) -> []f64 { return list[max(i - steps, 0):min(i + steps + 1, len(list))] }
				for &h, i in lowest  { h = slice.min(around(heights[:], i, BUMP)) }
				for &h, i in heights { h = slice.max(around(lowest[:], i, BUMP)) }
				for _ in 0..<2 {
					copy(lowest[:], heights[:])
					for &h, i in heights {
						// The same number to both sides, or the ends would move up or down.
						steps := min(3, i, len(heights) - 1 - i)
						some  := around(lowest[:], i, steps)
						h = math.sum(some) / f64(len(some))
					}
				}

				full := f64(road.width) / 8 + LEVEL
				for i in 1..<len(places) {
					low  := linalg.min(places[i - 1], places[i]) - reach
					high := linalg.max(places[i - 1], places[i]) + reach
					step := points[i] - points[i - 1]
					for sy in max(int(math.ceil(low.y)), -terrain.BORDER)..=min(int(math.floor(high.y)), terrain.QUADS + terrain.BORDER) {
						for sx in max(int(math.ceil(low.x)), -terrain.BORDER)..=min(int(math.floor(high.x)), terrain.QUADS + terrain.BORDER) {
							from   := axes * [2]f64{f64(sx), f64(sy)} - points[i - 1]
							along  := clamp(linalg.dot(from, step) / max(linalg.dot(step, step), 1e-6), 0, 1)
							away   := linalg.length(from - step * along)
							amount := 1 - math.smoothstep(full, full + FADE, away)
							if amount <= 0 { continue }
							sum    := &sums[terrain.sample_index(sx, sy)]
							weight := amount / math.pow(away + 2, 3)
							sum.heights += weight * math.lerp(heights[i - 1], heights[i], along)
							sum.weights += weight
							sum.most     = max(sum.most, amount)
						}
					}
				}
			}
		}
	}

	sea := terrain.height_to_sample(header, 0)
	for sum, i in sums {
		if sum.weights == 0 || out.heights[i] == terrain.NO_DATA || out.heights[i] == sea { continue }
		before := terrain.sample_to_height(header, out.heights[i])
		height := math.lerp(before, sum.heights / sum.weights, sum.most)
		if before > 0 { height = max(height, 0.2) } // still land
		out.heights[i] = terrain.height_to_sample(header, height)
	}
}
