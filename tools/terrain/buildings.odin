package terrain_tool

import "../../buildings"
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
Buildings from OpenStreetMap. Most are a single way around them. Those with a courtyard, or with an outline made of several ways, are a relation.

Some buildings are also mapped in more detail, as parts that each have their own height. Then we want the parts, and not the building
around them. This is so for most cities in Spain, where all of it comes from the land registry.

Only a part of them says how high they are, see `find_heights` and `bare_ground`.
*/
Buildings :: map[terrain.Tile][dynamic]terrain.Building

// Corners can be this far from the real wall, in meters, for each level.
@(private="file", rodata)
WALL_TOLERANCE := [terrain.BUILDINGS_LEVEL + 1]f64{8 = 8, 9 = 4, 10 = 2, 11 = 0.3}

@(private="file") SMALLEST :: 4.0 // m². Less is not a building, but a mistake or a phone box.

Building_Tags :: struct {
	use:    terrain.Building_Use,
	part:   bool, // of a building
	height: f32,  // m, 0 if it doesn't say it
	floors: f32,  // -1 if it doesn't say it. 0 is for open places in a building.
}

// Also tells if it's a building at all.
building_tags :: proc(tags: []Osm_Tag) -> (info: Building_Tags, ok: bool) {
	info.floors = -1
	is_building, is_part: bool
	roof_floors: f32
	for tag in tags {
		switch tag.key {
		case "building":
			if tag.value == "no" { continue }
			is_building = true
			if use := building_use(tag.value); use != .Unknown && info.use != .Hangar { info.use = use }
		case "building:part":
			if tag.value == "no" { continue }
			is_part = true
			if use := building_use(tag.value); use != .Unknown && info.use == .Unknown { info.use = use }
		case "aeroway":  if tag.value == "hangar" { is_building, info.use = true, .Hangar }
		case "amenity":  if tag.value == "place_of_worship" { info.use = .Church }
		case "location": if tag.value == "underground" { return }
		case "height":
			height := parse_meters(tag.value)
			if height > 0.5 && height < 900 { info.height = f32(height) } // the highest one on Earth has 828 m
		case "building:levels":
			floors := parse_meters(tag.value) // which are not meters, but written in the same ways
			if floors >= 0 && floors < 200 { info.floors = f32(floors) }
		case "roof:levels":
			floors := parse_meters(tag.value)
			if floors > 0 && floors < 5 { roof_floors = f32(floors) }
		}
	}
	info.part = is_part && !is_building
	if info.floors > 0 { info.floors += roof_floors / 2 } // it gets narrower
	return info, is_building || is_part
}

@(private="file")
building_use :: proc(value: string) -> terrain.Building_Use {
	switch value {
	case "house", "detached", "semidetached_house", "terrace", "bungalow", "farm", "cabin", "villa", "residential_house":     return .House
	case "apartments", "residential", "hotel", "dormitory":                                                                  return .Apartments
	case "retail", "commercial", "supermarket", "kiosk", "shop":                                                             return .Shop
	case "office":                                                                                                           return .Office
	case "industrial", "warehouse", "manufacture", "farm_auxiliary", "barn", "greenhouse", "storage_tank", "silo": return .Industry
	case "hangar":                                                                                                           return .Hangar
	case "school", "public", "hospital", "university", "civic", "government", "train_station", "sports_hall", "college", "transportation", "kindergarten", "stadium", "museum":
		return .Public
	case "church", "chapel", "cathedral", "mosque", "temple", "synagogue", "monastery", "religious":                         return .Church
	case "shed", "garage", "garages", "hut", "service", "outbuilding", "stable", "sty", "transformer_tower", "static_caravan": return .Shed
	case "roof", "carport", "canopy":                                                                                        return .Roof
	}
	return .Unknown
}

// Numbers as people write them: 12, 12.5 m, 12,5 or 40'6". NaN if it's something else.
parse_meters :: proc(number: string) -> f64 {
	text := strings.trim_space(number)
	take :: proc(text: ^string) -> (value: f64, ok: bool) {
		text^ = strings.trim_left_space(text^)
		end := 0
		for end < len(text) && (text[end] >= '0' && text[end] <= '9' || text[end] == '.' || text[end] == ',') { end += 1 }
		digits, _ := strings.replace_all(text[:end], ",", ".", context.temp_allocator)
		text^ = strings.trim_left_space(text[end:])
		return strconv.parse_f64(digits)
	}
	value, ok := take(&text)
	if !ok { return math.nan_f64() }
	switch {
	case text == "" || text == "m" || text == "meters" || text == "metres": return value
	case text == "ft" || text == "feet": return value * 0.3048
	case text[0] == '\'':
		text = text[1:]
		inches := take(&text) or_else 0
		return (value + inches / 12) * 0.3048
	}
	return math.nan_f64()
}

Outline :: struct {
	id:        i64, // of the way, or minus that of the relation
	order:     int, // a relation can have several outlines
	tags:      Building_Tags,
	rings:     [][]buildings.Point, // on the map, see `to_map`. The outline, and then courtyards.
	size:      f64,             // m², without courtyards
	middle:    buildings.Point, // surely inside
	low, high: buildings.Point,
	height:    f64, // m
	known:     terrain.Building_Height,
	gone:      bool, // it doesn't exist after all
}

outlines_load :: proc(area: terrain.Area, files: []Osm_File) -> (list: []Outline, ok: bool) {
	fmt.println("Collecting buildings...")
	all: [dynamic]Outline
	for &file in files {
		if !outlines_in_file(&file, area, &all) {
			print_broken(file.path)
			return
		}
	}
	// Files overlap a bit. And threads find them in a random order, but the result should always be the same.
	slice.sort_by(all[:], proc(a, b: Outline) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	list = slice.unique_proc(all[:], proc(a, b: Outline) -> bool { return a.id == b.id && a.order == b.order })

	choose_parts(list)
	find_heights(list)
	return list, true
}

// Finds out their colors, and puts them in tiles.
buildings_load :: proc(list: []Outline, satellite: Satellite_Source, max_level: u8) -> Buildings {
	Job :: struct {
		list:      []Outline,
		satellite: Satellite_Source,
		max_level: u8,
		result:    Buildings,
		mutex:     sync.Mutex,
	}
	job := Job{list = list, satellite = satellite, max_level = max_level}
	BATCH :: 512
	parallel((len(list) + BATCH - 1) / BATCH, os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		Found :: struct { tile: terrain.Tile, building: terrain.Building }
		found := make([dynamic]Found, context.temp_allocator)
		for b in job.list[index * BATCH:min((index + 1) * BATCH, len(job.list))] {
			if b.gone { continue }
			color := roof_color(job.satellite, b)
			for level := min(job.max_level, terrain.BUILDINGS_LEVEL); level >= terrain.BUILDINGS_MIN_LEVEL; level -= 1 {
				if max(b.height, math.sqrt(b.size)) < terrain.BUILDINGS_FROM[level] { break }
				tile, _  := terrain.tile_at(from_map(b.middle), level)
				building := building_in_tile(b, tile, WALL_TOLERANCE[level]) or_break
				building.color = color
				append(&found, Found{tile, building})
			}
		}
		sync.guard(&job.mutex)
		for f in found {
			if f.tile not_in job.result { job.result[f.tile] = {} }
			append(&job.result[f.tile], f.building)
		}
	})

	count: int
	known: [terrain.Building_Height]int
	for b in list { if !b.gone { count += 1; known[b.known] += 1 } }
	percent :: proc(some, all: int) -> f64 { return f64(some) * 100 / f64(max(all, 1)) }
	fmt.printfln("%d buildings. The height is known for %.0f%%, the number of floors for %.0f%%, and %.0f%% is a guess", count, percent(known[.Mapped], count), percent(known[.Floors], count), percent(known[.Guess], count))
	return job.result
}

@(private="file")
outlines_in_file :: proc(file: ^Osm_File, area: terrain.Area, all: ^[dynamic]Outline) -> (ok: bool) {
	relations := osm_relations(file, Building_Tags, building_tags) or_return
	members: [dynamic]i64
	outer:   map[i64]struct{} // ways that are the outline of a relation. If they are also a building themselves, it's the same one.
	defer { delete(members); delete(outer) }
	for relation in relations {
		for m in relation.members {
			append(&members, m.way)
			if !m.inner { outer[m.way] = {} }
		}
	}
	slice.sort(members[:])
	ways := osm_ways(file, Building_Tags, building_tags, members[:]) or_return
	defer { for way in ways { delete(way.nodes) }; delete(ways) }

	total := 0
	for way in ways { total += len(way.nodes) }
	numbers := make([]i64, total)
	defer delete(numbers)
	at := 0
	for way in ways { at += copy(numbers[at:], way.nodes) }
	slice.sort(numbers)
	ids    := slice.unique(numbers)
	places := make([][2]f64, len(ids))
	defer delete(places)
	for &p in places { p = math.nan_f64() }
	osm_nodes(file^, ids, places) or_return

	Job :: struct {
		ways:    []Osm_Way(Building_Tags),
		outer:   map[i64]struct{},
		ids:     []i64,
		places:  [][2]f64,
		area:    terrain.Area,
		all:     ^[dynamic]Outline,
		mutex:   sync.Mutex,
	}
	job := Job{ways = ways, outer = outer, ids = ids, places = places, area = area, all = all}
	BATCH :: 4096
	parallel((len(ways) + BATCH - 1) / BATCH, os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		found := make([dynamic]Outline, context.temp_allocator)
		for way in job.ways[index * BATCH:min((index + 1) * BATCH, len(job.ways))] {
			if !way.wanted || way.id in job.outer { continue }
			ring := ring_on_map(way.nodes, job.ids, job.places) or_continue
			if b, good := make_outline(way.id, 0, way.info, {ring}, job.area); good { append(&found, b) }
		}
		sync.guard(&job.mutex)
		append(job.all, ..found[:])
	})

	by_id := make(map[i64]int, len(members) * 2)
	defer delete(by_id)
	for way, i in ways { if _, is_member := slice.binary_search(members[:], way.id); is_member { by_id[way.id] = i } }
	for relation in relations {
		defer free_all(context.temp_allocator)
		pieces: [2][dynamic][]i64 // outer and inner
		for &list in pieces { list.allocator = context.temp_allocator }
		for m in relation.members { if i, found := by_id[m.way]; found { append(&pieces[int(m.inner)], ways[i].nodes) } }
		rings: [2][dynamic][]buildings.Point
		for &list, side in rings {
			list.allocator = context.temp_allocator
			for nodes in join_pieces_of_rings(pieces[side][:]) {
				if ring, good := ring_on_map(nodes, ids, places); good { append(&list, ring) }
			}
		}
		for ring, order in rings[0] {
			own := make([dynamic][]buildings.Point, context.temp_allocator)
			append(&own, ring)
			for hole in rings[1] { if buildings.inside(ring, buildings.point_inside(hole)) { append(&own, hole) } }
			if b, good := make_outline(-relation.id, order, relation.info, own[:], area); good { append(all, b) }
		}
	}
	return true
}

// Ways are often only a piece of an outline. The next one starts, or ends, where the last one ended.
join_pieces_of_rings :: proc(pieces: [][]i64) -> [][]i64 {
	rings := make([dynamic][]i64, context.temp_allocator)
	used  := make([]bool, len(pieces), context.temp_allocator)
	for piece, i in pieces {
		if used[i] { continue }
		used[i] = true
		ring := make([dynamic]i64, context.temp_allocator)
		append(&ring, ..piece)
		search: for ring[0] != ring[len(ring) - 1] {
			end := ring[len(ring) - 1]
			for other, j in pieces {
				if used[j] { continue }
				switch end {
				case other[0]:              append(&ring, ..other[1:])
				case other[len(other) - 1]: #reverse for node in other[:len(other) - 1] { append(&ring, node) }
				case:                       continue
				}
				used[j] = true
				continue search
			}
			break
		}
		if ring[0] == ring[len(ring) - 1] { append(&rings, ring[:]) }
	}
	return rings[:]
}

// Only if it's closed and we know where all of it is.
ring_on_map :: proc(nodes: []i64, ids: []i64, places: [][2]f64) -> (ring: []buildings.Point, ok: bool) {
	if len(nodes) < 4 || nodes[0] != nodes[len(nodes) - 1] { return }
	ring = make([]buildings.Point, len(nodes) - 1, context.temp_allocator)
	for &p, i in ring {
		index := slice.binary_search(ids, nodes[i]) or_return
		if math.is_nan(places[index].x) { return }
		p = to_map(places[index])
	}
	return ring, true
}

@(private="file")
make_outline :: proc(id: i64, order: int, tags: Building_Tags, rings: [][]buildings.Point, area: terrain.Area) -> (b: Outline, ok: bool) {
	b = {id = id, order = order, tags = tags, middle = buildings.point_inside(rings[0])}
	place := from_map(b.middle)
	latitude, longitude := math.to_degrees(place.latitude), math.to_degrees(place.longitude)
	// Tiles stick out of the area.
	MARGIN :: 0.2 // degrees
	if latitude < area.south - MARGIN || latitude > area.north + MARGIN || longitude < area.west - MARGIN || longitude > area.east + MARGIN { return }
	b.low, b.high = buildings.bounds(rings[0])
	scale := map_scale(b.middle)
	b.size = abs(buildings.area(rings[0]))
	for hole in rings[1:] { b.size -= abs(buildings.area(hole)) }
	b.size /= scale * scale
	if b.size < SMALLEST { return }
	b.rings = make([][]buildings.Point, len(rings))
	for &ring, i in b.rings { ring = slice.clone(rings[i]) }
	return b, true
}

@(private="file") Cell :: [2]i32

@(private="file")
cell_at :: proc(place: buildings.Point, size: f64) -> Cell {
	return {i32(math.floor(place.x / size)), i32(math.floor(place.y / size))}
}

// Where parts cover a building, they replace it. If they are only a tower on top of it, we need both.
@(private="file")
choose_parts :: proc(list: []Outline) {
	SIZE     :: 200.0 // of a cell
	COVERED  :: 0.7
	cells: map[Cell][dynamic]int
	defer { for _, some in cells { delete(some) }; delete(cells) }
	for b, i in list {
		if !b.tags.part { continue }
		cell := cell_at(b.middle, SIZE)
		if cell not_in cells { cells[cell] = {} }
		append(&cells[cell], i)
	}
	inside: [dynamic]int
	defer delete(inside)
	for &b in list {
		if b.tags.part { continue }
		clear(&inside)
		covered := 0.0
		low, high := cell_at(b.low, SIZE), cell_at(b.high, SIZE)
		for y in low.y..=high.y {
			for x in low.x..=high.x {
				for i in cells[{x, y}] {
					part := &list[i]
					if linalg.any(linalg.less_than(part.middle, b.low)) || linalg.any(linalg.greater_than(part.middle, b.high)) || !buildings.inside(b.rings[0], part.middle) { continue }
					covered += part.size
					append(&inside, i)
				}
			}
		}
		b.gone = covered > b.size * COVERED
		for i in inside {
			part := &list[i]
			if part.tags.use == .Unknown { part.tags.use = b.tags.use }
			if b.gone && part.tags.height == 0 && part.tags.floors < 0 { part.tags.height, part.tags.floors = b.tags.height, b.tags.floors }
		}
	}
	// Open places in a building, such as a patio. They only had to be there to be counted.
	for &b in list { if b.tags.part && b.tags.floors == 0 && b.tags.height == 0 { b.gone = true } }
}

/*
How high buildings are. From the best to the worst:

	1. The map says it, in meters.
	2. The map says how many floors it has.
	3. Guess: as high as others of a similar size around it, or if we know nothing about those either, what is usual.
*/
@(private="file")
find_heights :: proc(list: []Outline) {
	SIZE  :: 400.0 // of a cell
	LARGE :: 150.0 // m². Houses next to a tower are not as high as the tower.
	Neighbors :: struct { heights: [2][dynamic]f32 }
	cells: map[Cell]Neighbors
	defer { for _, n in cells { for h in n.heights { delete(h) } }; delete(cells) }

	for &b in list {
		if b.gone { continue }
		switch {
		case b.tags.height > 0:
			b.height, b.known = f64(b.tags.height), .Mapped
		case b.tags.floors > 0 && b.tags.use != .Hangar: // theirs are as high as a plane
			is_low := b.tags.use == .House || b.tags.use == .Shed
			b.height, b.known = f64(b.tags.floors) * (2.8 if is_low else 3.1) + 1, .Floors
		case:
			b.known = .Guess
			continue
		}
		if b.size < 30 { continue }
		cell := cell_at(b.middle, SIZE)
		if cell not_in cells { cells[cell] = {} }
		append(&(&cells[cell]).heights[int(b.size > LARGE)], f32(b.height))
	}
	for _, &n in cells { for &h in n.heights { slice.sort(h[:]) } }

	for &b in list {
		if b.gone || b.known != .Guess { continue }
		#partial switch b.tags.use {
		case .House:      b.height = 6.5
		case .Apartments: b.height = 13
		case .Shop:       b.height = 5.5
		case .Office:     b.height = 14
		case .Industry:   b.height = 8
		case .Public:     b.height = 9
		case .Church:     b.height = 13
		case .Shed:       b.height = 2.8
		case .Roof:       b.height = 5
		case .Hangar:     b.height = clamp(3.5 + math.sqrt(b.size) * 0.2, 5, 28)
		case:             b.height = 2.8 if b.size < 30 else 4.5 if b.size < 60 else 6.5 if b.size < 300 else 8.5
		}
		if b.size >= 30 && (b.tags.use == .Unknown || b.tags.use == .House || b.tags.use == .Apartments) {
			ENOUGH :: 5
			middle := cell_at(b.middle, SIZE)
			sum, count: f64
			search: for reach in i32(0)..=1 {
				sum, count = 0, 0
				for y in -reach..=reach {
					for x in -reach..=reach {
						heights := cells[middle + {x, y}].heights[int(b.size > LARGE)]
						if len(heights) < ENOUGH { continue }
						sum   += f64(heights[len(heights) / 2]) // the middle one, so a few towers don't matter
						count += 1
					}
				}
				if count > 0 { break search }
			}
			if count > 0 { b.height = sum / count }
		}
		// Not all exactly the same, but always the same for this one.
		random := f64((u64(b.id) * 0x9E3779B97F4A7C15) >> 48) / 65536
		b.height *= 0.88 + 0.24 * random
	}
}

// The average from space. A pixel there has 20 m, so this is often also a bit of the street.
@(private="file")
roof_color :: proc(satellite: Satellite_Source, b: Outline) -> (color: [3]u8) {
	sum:   [3]f32
	count: f32
	add :: proc(satellite: Satellite_Source, at: buildings.Point, sum: ^[3]f32, count: ^f32) {
		place := from_map(at)
		found := clean_color(satellite_sample(satellite, 0, math.to_degrees(place.latitude), math.to_degrees(place.longitude)), .Town)
		if found == {} { return }
		sum^   += found
		count^ += 1
	}
	add(satellite, b.middle, &sum, &count)
	if b.size > 200 { for p in b.rings[0] { add(satellite, linalg.lerp(b.middle, p, 0.6), &sum, &count) } }
	if count == 0 { return }
	for &c, i in color { c = u8(clamp(math.round(math.sqrt(sum[i] / count) * 255), 1, 255)) }
	return
}

@(private="file")
building_in_tile :: proc(b: Outline, tile: terrain.Tile, tolerance: f64) -> (result: terrain.Building, ok: bool) {
	corners: [dynamic][2]i32
	ends:    [dynamic]u32
	for ring, r in b.rings {
		simple := buildings.simplify(ring, tolerance * map_scale(b.middle), context.temp_allocator)
		if simple == nil {
			if r == 0 { return }
			continue // a small courtyard
		}
		first := len(corners)
		on_tile := make([]buildings.Point, len(simple), context.temp_allocator)
		for p, i in simple {
			on_tile[i] = linalg.round(terrain.tile_sample(tile, from_map(p)) * (terrain.ROAD_STEPS / terrain.QUADS))
			append(&corners, [2]i32{i32(on_tile[i].x), i32(on_tile[i].y)})
		}
		if (buildings.area(on_tile) > 0) != (r == 0) { slice.reverse(corners[first:]) }
		append(&ends, u32(len(corners)))
	}
	return {
		height  = u16(clamp(math.round(b.height * 10), 15, 9000)),
		use     = b.tags.use,
		known   = b.known,
		corners = corners[:],
		ends    = ends[:],
	}, true
}

// Those next to each other in the tile are also next to each other in the file, as small steps compress better.
buildings_sorted :: proc(list: []terrain.Building) -> []terrain.Building {
	slice.sort_by(list, proc(a, b: terrain.Building) -> bool {
		CELL :: terrain.ROAD_STEPS / 32
		p, q := a.corners[0], b.corners[0]
		if p.y / CELL != q.y / CELL { return p.y < q.y }
		if p.x != q.x { return p.x < q.x }
		if p.y != q.y { return p.y < q.y }
		if a.height != b.height { return a.height < b.height }
		return len(a.corners) < len(b.corners)
	})
	return list
}
