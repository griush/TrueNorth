package generator

import "../buildings"
import "../pack"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

/*
Buildings from OpenStreetMap. Most are a single closed way. Buildings with courtyards or composite outlines are multipolygon relations.

Buildings with detailed mapping consist of building:part elements with individual heights, which replace the enclosing outline. This applies to most
cities in Spain, imported from the cadastre.

Heights are often missing, see `find_heights` and `bare_ground`.
*/
Buildings :: map[terrain.Tile][dynamic]terrain.Building

// Simplification tolerance in meters, per level.
@(private="file", rodata)
WALL_TOLERANCE := [terrain.BUILDINGS_LEVEL + 1]f64{8 = 8, 9 = 4, 10 = 2, 11 = 0.3}

@(private="file") SMALLEST :: 4.0 // m². Smaller footprints are discarded.

Building_Tags :: struct {
	use:    terrain.Building_Use,
	part:   bool, // a building:part
	height: f32,  // m, 0 if not tagged
	floors: f32,  // -1 if not tagged. 0 marks open areas inside a building.
	walls:  terrain.Building_Walls,
	cover:  terrain.Building_Cover,
	shape:  terrain.Building_Shape,
	ridge:  terrain.Building_Ridge,
	lowest: f32, // m, above the ground
	roof_color, wall_color: [3]u8, // encoded as in terrain.Building_Kind, 0 if not tagged
}

// Also determines whether the element is a building.
building_tags :: proc(tags: []Osm_Tag) -> (info: Building_Tags, ok: bool) {
	info.floors = -1
	is_building, is_part, is_ruin: bool
	other_use: terrain.Building_Use // from tags other than building
	roof_floors, lowest_floor: f32
	for tag in tags {
		switch tag.key {
		case "building":
			if tag.value == "no" { continue }
			is_building = true
			is_ruin ||= tag.value == "ruins"
			if use := building_use(tag.value); use != .Unknown && info.use != .Hangar && info.use != .Terminal { info.use = use }
		case "building:part":
			if tag.value == "no" { continue }
			is_part = true
			if use := building_use(tag.value); use != .Unknown && info.use == .Unknown { info.use = use }
		case "aeroway":
			switch tag.value {
			case "hangar":   is_building, info.use = true, .Hangar
			case "terminal": is_building, info.use = true, .Terminal
			}
		case "building:material", "building:facade:material": info.walls = wall_material(tag.value)
		case "building:colour", "building:color", "building:facade:colour":            info.wall_color = color_of(tag.value) or_else {}
		case "roof:colour", "roof:color":                     info.roof_color = color_of(tag.value) or_else {}
		case "roof:material":                                 info.cover = roof_cover(tag.value)
		case "roof:shape":
			switch tag.value {
			case "flat":                                                       info.shape = .Flat
			case "gabled":                                                     info.shape = .Gabled
			case "hipped", "half-hipped", "side_hipped", "side_half-hipped":   info.shape = .Hipped
			case "pyramidal", "cone", "conical":                               info.shape = .Pyramidal
			case "gambrel":                                                    info.shape = .Gambrel
			case "mansard":                                                    info.shape = .Mansard
			case "skillion", "lean_to":                                        info.shape = .Skillion
			case "saltbox", "quadruple_saltbox", "double_saltbox":             info.shape = .Saltbox
			case "round":                                                      info.shape = .Round
			case "dome":                                                       info.shape = .Dome
			case "onion":                                                      info.shape = .Onion
			}
		case "roof:orientation":
			if info.ridge > terrain.RIDGE_ACROSS { continue } // the direction is more accurate
			switch tag.value {
			case "along":  info.ridge = terrain.RIDGE_ALONG
			case "across": info.ridge = terrain.RIDGE_ACROSS
			}
		case "roof:direction":
			if degrees, valid := compass(tag.value); valid { info.ridge = terrain.Building_Ridge(3 + int(math.round(degrees / 360 * terrain.RIDGE_DIRECTIONS)) % terrain.RIDGE_DIRECTIONS) }
		case "ruins": is_ruin ||= tag.value == "yes" || tag.value == "building"
		case "min_height":
			height := parse_meters(tag.value)
			if height > 0 && height < 900 { info.lowest = f32(height) }
		case "building:min_level":
			floors := parse_meters(tag.value)
			if floors > 0 && floors < 200 { lowest_floor = f32(floors) }
		case "amenity", "healthcare", "leisure", "tourism", "shop", "man_made", "historic":
			if tag == {"amenity", "place_of_worship"} { info.use = .Church }
			if use := use_from_tag(tag); use != .Unknown { other_use = use }
			// Often mapped without a building tag.
			if tag.key == "man_made" && other_use == .Tank { is_building = true }
		case "construction": if use := building_use(tag.value); use != .Unknown { other_use = use } // the future use, with building=construction
		case "location": if tag.value == "underground" { return }
		case "height":
			height := parse_meters(tag.value)
			if height > 0.5 && height < 900 { info.height = f32(height) } // the maximum on Earth is 828 m
		case "building:levels":
			floors := parse_meters(tag.value) // the same number format as meters
			if floors >= 0 && floors < 200 { info.floors = f32(floors) }
		case "roof:levels":
			floors := parse_meters(tag.value)
			if floors > 0 && floors < 5 { roof_floors = f32(floors) }
		}
	}
	info.part = is_part && !is_building
	if info.use == .Unknown { info.use = other_use }
	if is_ruin { info.use = .Ruins }
	if info.lowest == 0 { info.lowest = lowest_floor * 3.1 }
	if info.floors > 0 { info.floors += roof_floors / 2 } // reduced volume of roof levels
	return info, is_building || is_part
}

@(private="file")
wall_material :: proc(value: string) -> terrain.Building_Walls {
	switch value {
	case "plaster", "stucco", "cement_block_plastered", "render":                             return .Plaster
	case "brick", "bricks", "clinker":                                                        return .Brick
	case "stone", "sandstone", "limestone", "granite", "marble", "slate", "masonry", "tuff": return .Stone
	case "concrete", "reinforced_concrete", "cement_block", "concrete_block", "panel":        return .Concrete
	case "glass", "mirror":                                                                   return .Glass
	case "wood", "timber_framing", "timber", "vinyl", "clapboard":                            return .Wood
	case "metal", "steel", "aluminium", "metal_plates", "tin", "corrugated_metal":            return .Metal
	}
	return .Unknown
}

@(private="file")
roof_cover :: proc(value: string) -> terrain.Building_Cover {
	switch value {
	case "roof_tiles", "tile", "tiles", "clay", "ceramic", "clay_tiles":           return .Tiles
	case "slate", "stone", "eternit":                                               return .Slate
	case "asphalt_shingle", "asphalt_shingles", "shingle", "shingles", "wood":      return .Shingles
	case "metal", "metal_sheet", "tin", "steel", "copper", "zinc", "corrugated_metal", "sheet_metal": return .Metal
	case "tar_paper", "bitumen", "asphalt", "membrane", "plastic", "concrete", "roofing_felt": return .Membrane
	case "gravel", "grass":                                                         return .Gravel
	}
	return .Unknown
}

// #rrggbb, #rgb, or one of the CSS names in common use, in the square root encoding of the satellite colors.
@(private="file")
color_of :: proc(value: string) -> (color: [3]u8, ok: bool) {
	Named :: struct { name: string, rgb: u32 }
	@(static, rodata)
	NAMES := []Named{
		{"white", 0xE8E6E0}, {"black", 0x202020}, {"grey", 0x808080}, {"gray", 0x808080}, {"lightgrey", 0xC4C4C4}, {"lightgray", 0xC4C4C4}, {"darkgrey", 0x505050},
		{"darkgray", 0x505050}, {"silver", 0xB8B8B8}, {"red", 0xA03A2C}, {"darkred", 0x702018}, {"maroon", 0x6A2A20}, {"brown", 0x7A4A32}, {"beige", 0xD8CCB0},
		{"tan", 0xC8AC84}, {"yellow", 0xD8BC64}, {"lightyellow", 0xE8DCA8}, {"orange", 0xC87840}, {"cream", 0xE8DCC0}, {"ivory", 0xE8E4D4}, {"pink", 0xD8A49C},
		{"salmon", 0xD08C78}, {"green", 0x5C8058}, {"darkgreen", 0x34503A}, {"lightgreen", 0xA0C098}, {"blue", 0x4C6C98}, {"lightblue", 0xA4BCD0}, {"darkblue", 0x2C4064},
	}
	rgb: u32
	switch {
	case len(value) == 7 && value[0] == '#': rgb = u32(strconv.parse_u64(value[1:], 16) or_return)
	case len(value) == 4 && value[0] == '#':
		short := u32(strconv.parse_u64(value[1:], 16) or_return)
		rgb    = (short >> 8 & 15) * 0x110000 | (short >> 4 & 15) * 0x1100 | (short & 15) * 0x11
	case:
		found := false
		for n in NAMES { if n.name == value { rgb, found = n.rgb, true } }
		if !found { return }
	}
	// Pure colors don't occur on buildings, so the range is limited.
	for &c, i in color { c = u8(clamp(math.round(math.sqrt(pack.to_linear(f32(rgb >> uint(16 - 8 * i) & 255) / 255) * 0.85 + 0.015) * 255), 1, 255)) }
	return color, true
}

// Degrees clockwise from north, from a number or a compass point such as NNW.
@(private="file")
compass :: proc(value: string) -> (degrees: f64, ok: bool) {
	POINTS := [16]string{"N", "NNE", "NE", "ENE", "E", "ESE", "SE", "SSE", "S", "SSW", "SW", "WSW", "W", "WNW", "NW", "NNW"}
	for point, i in POINTS { if strings.equal_fold(point, value) { return f64(i) * 22.5, true } }
	degrees = strconv.parse_f64(strings.trim_space(value)) or_return
	return math.mod(math.mod(degrees, 360) + 360, 360), !math.is_nan(degrees) && !math.is_inf(degrees)
}

@(private="file")
building_use :: proc(value: string) -> terrain.Building_Use {
	switch value {
	case "house", "detached", "semidetached_house", "terrace", "bungalow", "farm", "cabin", "villa", "residential_house", "chalet": return .House
	case "apartments", "residential", "hotel", "dormitory":                                                                  return .Apartments
	case "retail", "commercial", "supermarket", "kiosk", "shop":                                                             return .Shop
	case "office":                                                                                                           return .Office
	case "industrial", "warehouse", "manufacture":                                                                          return .Industry
	case "greenhouse":                                                                                                       return .Greenhouse
	case "barn", "farm_auxiliary", "cowshed", "stable":                                                                      return .Barn
	case "storage_tank", "silo", "gasometer", "water_tower":                                                                 return .Tank
	case "hangar":                                                                                                           return .Hangar
	case "terminal", "airport_terminal":                                                                                     return .Terminal
	case "school", "public", "hospital", "university", "civic", "government", "train_station", "sports_hall", "college", "transportation", "kindergarten", "museum":
		return .Public
	case "stadium", "grandstand":                                                                                           return .Stadium
	case "church", "chapel", "cathedral", "mosque", "temple", "synagogue", "monastery", "religious":                         return .Church
	case "shed", "garage", "garages", "hut", "service", "outbuilding", "sty", "transformer_tower", "static_caravan": return .Shed
	case "roof", "carport", "canopy":                                                                                        return .Roof
	}
	return .Unknown
}

// For buildings with an unspecific building tag. Only values that imply the use of the entire building.
@(private="file")
use_from_tag :: proc(tag: Osm_Tag) -> terrain.Building_Use {
	switch tag.key {
	case "amenity", "healthcare", "leisure":
		switch tag.value {
		case "school", "kindergarten", "university", "college", "hospital", "clinic", "townhall", "library", "theatre", "cinema", "fire_station", "police",
		     "courthouse", "community_centre", "arts_centre", "prison", "sports_centre", "sports_hall": return .Public
		case "stadium": return .Stadium
		}
	case "tourism":
		switch tag.value {
		case "hotel", "motel", "hostel": return .Apartments
		case "museum", "gallery":        return .Public
		}
	case "shop":
		switch tag.value {
		case "supermarket", "mall", "department_store", "doityourself", "furniture", "car", "car_repair", "garden_centre", "wholesale", "trade": return .Shop
		}
	case "man_made":
		switch tag.value {
		case "storage_tank", "silo", "gasometer", "water_tower":           return .Tank
		case "works", "wastewater_plant", "pumping_station", "water_works": return .Industry
		}
	case "historic": if tag.value == "ruins" { return .Ruins }
	}
	return .Unknown
}

// Parses the number formats in use: 12, 12.5 m, 12,5 or 40'6". NaN if invalid.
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
	id:        i64, // way ID, or negative relation ID
	order:     int, // index, for relations with several outer rings
	tags:      Building_Tags,
	rings:     [][]buildings.Point, // projected, see `to_map`. The outer ring, followed by courtyards.
	size:      f64,             // m², excluding courtyards
	middle:    buildings.Point, // interior point
	low, high: buildings.Point,
	height:    f64, // m
	known:     terrain.Building_Height,
	gone:      bool, // discarded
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
	// Extracts overlap, and the thread order is not deterministic. Sorted and deduplicated for reproducible output.
	slice.sort_by(all[:], proc(a, b: Outline) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	list = slice.unique_proc(all[:], proc(a, b: Outline) -> bool { return a.id == b.id && a.order == b.order })

	if !uses_from_land(list, files) { return }
	choose_parts(list)
	find_heights(list)
	estimate_roofs(list)
	return list, true
}

@(private="file")
land_tags :: proc(tags: []Osm_Tag) -> (use: terrain.Building_Use, wanted: bool) {
	for tag in tags {
		if tag.key != "landuse" { continue }
		switch tag.value {
		case "industrial", "port": return .Industry, true
		case "retail":             return .Shop, true
		}
	}
	return
}

// Large untyped buildings in industrial and retail areas get the use of the area. Those with more than two floors are excluded, as they can be offices.
@(private="file")
uses_from_land :: proc(list: []Outline, files: []Osm_File) -> (ok: bool) {
	SIZE  :: 1000.0 // cell size
	LARGE :: 200.0  // m²
	rings: [dynamic]Osm_Ring(terrain.Building_Use)
	for &file in files { osm_rings(&file, &rings, land_tags, only_near = true) or_return }
	slice.sort_by(rings[:], proc(a, b: Osm_Ring(terrain.Building_Use)) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	cells: map[Cell][dynamic]int
	defer { for _, some in cells { delete(some) }; delete(cells) }
	for ring, i in rings {
		low, high := buildings.bounds(ring.points)
		from, to  := cell_at(low, SIZE), cell_at(high, SIZE)
		for y in from.y..=to.y {
			for x in from.x..=to.x {
				cell := Cell{x, y}
				if cell not_in cells { cells[cell] = {} }
				append(&cells[cell], i)
			}
		}
	}
	count := 0
	for &b in list {
		if b.tags.use != .Unknown || b.size < LARGE || b.tags.floors > 2 { continue }
		for i in cells[cell_at(b.middle, SIZE)] {
			if !buildings.inside(rings[i].points, b.middle) { continue }
			b.tags.use = rings[i].kind
			count += 1
			break
		}
	}
	fmt.printfln("Use of %d buildings from industrial and retail areas", count)
	return true
}

/*
Only a few percent of the houses have a roof:shape tag, but its values differ by region: 93% are pitched around Barcelona, and 22% on El Hierro. The
other houses get a shape at random, with the proportions of the tagged ones in their surroundings. Remains unknown if there are too few.
*/
@(private="file")
estimate_roofs :: proc(list: []Outline) {
	SIZE   :: 2000.0 // m, cell size
	REACH  :: 5      // cells
	SPREAD :: 2.0    // cells, standard deviation of the weights
	LEAST  :: 10     // tagged houses in the region
	REGION :: 5.0    // weight of the proportions of the region, in houses
	Counts :: [terrain.Building_Shape]f64
	add :: proc(to: ^Counts, from: Counts, weight: f64) { for n, shape in from { to[shape] += n * weight } }
	sum :: proc(c: Counts) -> (total: f64) { for n in c { total += n }; return }
	is_house :: proc(b: Outline) -> bool {
		return !b.gone && (b.tags.use == .House || b.tags.use == .Unknown) && b.height < 10 && b.size > 25 && b.size < 380
	}
	cells: map[Cell]Counts
	defer delete(cells)
	all: Counts
	for b in list {
		if b.tags.shape == .Unknown || b.tags.shape >= .Round || !is_house(b) { continue } // domes are always tagged individually
		cell := cell_at(b.middle, SIZE * map_scale(b.middle))
		counts := cells[cell]
		counts[b.tags.shape] += 1
		cells[cell] = counts
		all[b.tags.shape] += 1
	}
	total := sum(all)
	if total < LEAST {
		fmt.printfln("Roof shapes: only %.0f tagged houses, not estimated", total)
		return
	}
	known: map[Cell]Counts // weighted sums
	defer delete(known)
	estimated: Counts
	for &b in list {
		if b.tags.shape != .Unknown || !is_house(b) { continue }
		cell := cell_at(b.middle, SIZE * map_scale(b.middle))
		if cell not_in known {
			here: Counts
			add(&here, all, REGION / total)
			for y in -REACH..=REACH {
				for x in -REACH..=REACH {
					if near, found := cells[cell + {i32(x), i32(y)}]; found { add(&here, near, math.exp(-f64(x * x + y * y) / (2 * SPREAD * SPREAD))) }
				}
			}
			known[cell] = here
		}
		here   := known[cell]
		random := u64(b.id) * 0x9E3779B97F4A7C15 + u64(b.order) * 0xC2B2AE3D27D4EB4F
		random  = (random ~ random >> 32) * 0xD6E8FEB86659FD93
		left   := f64(random >> 40) / (1 << 24) * sum(here)
		for n, shape in here {
			if n == 0 { continue }
			b.tags.shape = shape
			left -= n
			if left <= 0 { break }
		}
		estimated[b.tags.shape] += 1
	}
	fmt.printf("Roof shapes of %.0f houses estimated from %.0f tagged ones:", sum(estimated), total)
	for n, shape in estimated { if n > 0 { fmt.printf(" %.0f%% %v", n * 100 / sum(estimated), shape) } }
	fmt.println()
}

// Assigns roof colors, and distributes the buildings to tiles.
buildings_load :: proc(list: []Outline, satellite: Satellite_Source, max_level: u8) -> Buildings {
	BATCH :: 512
	Found :: struct { tile: terrain.Tile, building: terrain.Building }
	Job :: struct {
		list:      []Outline,
		satellite: Satellite_Source,
		max_level: u8,
		found:     [][dynamic]Found, // per batch
	}
	job := Job{list = list, satellite = satellite, max_level = max_level, found = make([][dynamic]Found, (len(list) + BATCH - 1) / BATCH)}
	defer delete(job.found)
	parallel(len(job.found), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		found := &job.found[index]
		for b in job.list[index * BATCH:min((index + 1) * BATCH, len(job.list))] {
			if b.gone { continue }
			color := roof_color(job.satellite, b)
			for level := min(job.max_level, terrain.BUILDINGS_LEVEL); level >= terrain.BUILDINGS_MIN_LEVEL; level -= 1 {
				if max(b.height, math.sqrt(b.size)) < terrain.BUILDINGS_FROM[level] { break }
				tile, _  := terrain.tile_at(from_map(b.middle), level)
				building := building_in_tile(b, tile, WALL_TOLERANCE[level]) or_break
				building.color = color
				if b.tags.roof_color != {} {
					building.color   = b.tags.roof_color
					building.tagged += {.Roof_Color}
				}
				append(found, Found{tile, building})
			}
		}
	})
	// Not parallel, for a deterministic order.
	result: Buildings
	for found in job.found {
		for f in found {
			if f.tile not_in result { result[f.tile] = {} }
			append(&result[f.tile], f.building)
		}
		delete(found)
	}

	count: int
	known: [terrain.Building_Height]int
	for b in list { if !b.gone { count += 1; known[b.known] += 1 } }
	percent :: proc(some, all: int) -> f64 { return f64(some) * 100 / f64(max(all, 1)) }
	fmt.printfln("%d buildings. Height source: %.0f%% height tag, %.0f%% levels, %.0f%% estimated", count, percent(known[.Mapped], count), percent(known[.Floors], count), percent(known[.Guess], count))
	return result
}

@(private="file")
outlines_in_file :: proc(file: ^Osm_File, area: terrain.Area, all: ^[dynamic]Outline) -> (ok: bool) {
	relations := osm_relations(file, Building_Tags, building_tags) or_return
	members: [dynamic]i64
	outer:   map[i64]struct{} // Outer ways of relations, to discard those that are also tagged as buildings themselves.
	defer { delete(members); delete(outer) }
	for relation in relations {
		for m in relation.members {
			append(&members, m.way)
			if !m.inner { outer[m.way] = {} }
		}
	}
	slice.sort(members[:])
	ways := osm_ways(file, Building_Tags, building_tags, members[:], only_near = true) or_return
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

// Assembles rings from ways that share end points.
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

// Only closed rings with complete geometry.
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
	// Tiles extend beyond the area.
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

/*
Building parts replace the outline if they cover it. Otherwise both are kept, such as for a tower on a podium. A courtyard is often only mapped in the
outline, so it is also cut out of the parts around it.
*/
choose_parts :: proc(list: []Outline) {
	SIZE     :: 200.0 // cell size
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
					for hole in b.rings[1:] { if ring_inside(hole, part.rings[0]) { outline_cut(part, hole) } }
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
	// Open areas such as patios are only required for the coverage test.
	for &b in list { if b.tags.part && b.tags.floors == 0 && b.tags.height == 0 { b.gone = true } }
}

// Whether `inner` lies entirely inside of `outer`.
ring_inside :: proc(inner, outer: []buildings.Point) -> bool {
	for p in inner { if !buildings.inside(outer, p) { return false } }
	return true
}

// Adds a courtyard, unless there already is one.
outline_cut :: proc(b: ^Outline, hole: []buildings.Point) {
	middle := buildings.point_inside(hole)
	for ring in b.rings[1:] { if buildings.inside(ring, middle) { return } }
	rings := make([][]buildings.Point, len(b.rings) + 1)
	copy(rings, b.rings)
	rings[len(b.rings)] = slice.clone(hole)
	b.rings = rings
	scale  := map_scale(b.middle)
	b.size -= abs(buildings.area(hole)) / (scale * scale)
}

/*
Building heights, by decreasing accuracy:

	1. height tag, in meters
	2. number of levels
	3. estimate: median of nearby buildings of similar size, or else a typical value
*/
@(private="file")
find_heights :: proc(list: []Outline) {
	SIZE  :: 400.0 // cell size
	LARGE :: 150.0 // m². Small buildings are compared separately from large ones.
	Neighbors :: struct { heights: [2][dynamic]f32 }
	cells: map[Cell]Neighbors
	defer { for _, n in cells { for h in n.heights { delete(h) } }; delete(cells) }

	for &b in list {
		if b.gone { continue }
		switch {
		case b.tags.height > 0:
			b.height, b.known = f64(b.tags.height), .Mapped
		case b.tags.floors > 0 && b.tags.use != .Hangar: // a hangar level has the height of an aircraft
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
		case .Greenhouse: b.height = 4.5
		case .Barn:       b.height = 6
		case .Tank:       b.height = clamp(math.sqrt(b.size), 6, 18)
		case .Ruins:      b.height = 3.5
		case .Stadium:    b.height = clamp(math.sqrt(b.size) * 0.12, 5, 25)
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
						sum   += f64(heights[len(heights) / 2]) // the median is robust against towers
						count += 1
					}
				}
				if count > 0 { break search }
			}
			if count > 0 { b.height = sum / count }
		}
		// Deterministic variation per building.
		random := f64((u64(b.id) * 0x9E3779B97F4A7C15) >> 48) / 65536
		b.height *= 0.88 + 0.24 * random
	}
}

// Mean satellite albedo. At a resolution of 20 m it includes adjacent streets.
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
			continue // small courtyard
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
		walls   = b.tags.walls,
		cover   = b.tags.cover,
		shape   = b.tags.shape,
		ridge   = b.tags.ridge,
		lowest  = u16(clamp(math.round(f64(b.tags.lowest) * 10), 0, 9000)) if f64(b.tags.lowest) < b.height - 0.5 else 0,
		wall_color = b.tags.wall_color,
		tagged  = ({.Wall_Color} if b.tags.wall_color != {} else {}) + ({.Part} if b.tags.part else {}),
		known   = b.known,
		corners = corners[:],
		ends    = ends[:],
	}, true
}

// Sorted along a space-filling order, as small deltas compress better.
buildings_sorted :: proc(list: []terrain.Building) -> []terrain.Building {
	slice.stable_sort_by(list, proc(a, b: terrain.Building) -> bool {
		CELL :: terrain.ROAD_STEPS / 32
		p, q := a.corners[0], b.corners[0]
		if p.y / CELL != q.y / CELL { return p.y < q.y }
		return p.x < q.x if p.x != q.x else p.y < q.y
	})
	return list
}
