package generator

import "../terrain"
import "core:compress/deflate"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

/*
Detects changes of roads, buildings, parking lots and sports pitches since the download, from the daily OsmChange diffs (XML) by Geofabrik, without downloading the full extract
again.

Most changes are irrelevant, such as names, so the parsed representation of each element is compared before and after.
*/
Osm_Feature :: struct {
	road:        terrain.Road_Kind,
	building:    Building_Tags,
	parking:     Parking_Tags, // lots and individual spaces. Aisles are roads.
	is_road:     bool,
	is_building: bool,
	is_parking:  bool,
	pitch:       Pitch_Tags,
	is_pitch:    bool,
}

osm_feature :: proc(tags: []Osm_Tag) -> (info: Osm_Feature, wanted: bool) {
	info.road,     info.is_road     = road_kind(tags)
	info.building, info.is_building = building_tags(tags)
	if !info.is_road     { info.road     = {} }
	if !info.is_building { info.building = {} }
	info.parking, info.is_parking = parking_tags(tags)
	info.pitch, info.is_pitch = pitch_tags(tags)
	if !info.is_pitch { info.pitch = {} }
	return info, info.is_road || info.is_building || info.is_parking || info.is_pitch
}

Changes :: struct { added, changed, deleted: int }

Change_Type :: enum { Road, Building, Parking, Pitch }

Changes_By_Type :: [Change_Type]Changes

@(private="file")
Changed_Way :: struct {
	nodes:   []i64,
	info:    Osm_Feature,
	wanted:  bool,
	deleted: bool,
}

@(private="file")
Changed_Files :: struct {
	nodes:     map[i64][2]f64, // current positions, as longitude and latitude in degrees
	ways:      map[i64]Changed_Way,
	relations: map[i64]Changed_Relation,
}

@(private="file")
Changed_Relation :: struct {
	members: []i64,
	info:    Osm_Feature,
	wanted:  bool,
	deleted: bool,
}

// Compares the region to the current Geofabrik data and prints the result. The cache is not modified.
osm_file_changes :: proc(region: terrain.Region, path: string) -> (changed, ok: bool) {
	area := region.header.area
	info, info_err := os.stat(path, context.temp_allocator)
	if info_err != nil { return }

	urls := osm_urls_for(area, land_in_region(region)) or_return
	counts: Changes_By_Type
	newest := u32(0)
	for url in urls {
		file_path := osm_file_path(url)
		name      := file_path[strings.last_index_any(file_path, "/\\") + 1:]
		cached_info, err := os.stat(file_path, context.temp_allocator)
		if err != nil {
			fmt.printfln("  roads, buildings and parking: %s is not cached, comparison not possible", name)
			return true, true
		}
		if time.diff(info.modification_time, cached_info.modification_time) > 0 {
			fmt.printfln("  roads, buildings and parking: the cached %s is newer than this region", name)
			return true, true
		}
		file := osm_open(file_path, area) or_return
		defer osm_close(&file)
		until := count_changes(&file, area, &counts) or_return
		newest = max(newest, until)
	}
	NAMES := [Change_Type]string{.Road = "roads", .Building = "buildings", .Parking = "parking lots and spaces", .Pitch = "sports pitches"}
	for c, type in counts {
		fmt.printfln("  %s: %d changes (%d added, %d modified, %d deleted)", NAMES[type], c.added + c.changed + c.deleted, c.added, c.changed, c.deleted)
		if c != {} { changed = true }
	}
	year, month, day := time.date(time.unix(i64(newest), 0))
	hour, minute, _  := time.clock(time.unix(i64(newest), 0))
	fmt.printfln("  Diffs are published daily: changes to roads, buildings, parking and pitches after %d-%02d-%02d %02d:%02d UTC are not included.", year, int(month), day, hour, minute)
	return changed, true
}

// As `is_land` for `osm_urls_for`.
@(private="file")
land_in_region :: proc(region: terrain.Region) -> []bool {
	is_land := make([]bool, OSM_PLACES * OSM_PLACES)
	level   := clamp(u8(8), u8(region.header.min_level), u8(region.header.max_level))
	heights := new(terrain.Heights)
	defer free(heights)
	last: terrain.Tile
	known: bool
	for &land, i in is_land {
		tile, sample := terrain.tile_at(osm_place(region.header.area, i), level)
		if tile != last || i == 0 {
			known = terrain.region_read_tile(region, tile, heights) == nil
			last  = tile
			free_all(context.temp_allocator)
		}
		height := terrain.height_in_tile(region.header, heights, sample)
		land = known && !math.is_nan(height) && height != 0
	}
	return is_land
}

@(private="file")
count_changes :: proc(file: ^Osm_File, area: terrain.Area, counts: ^Changes_By_Type) -> (newest: u32, ok: bool) {
	if file.updates == "" {
		print_broken(file.path)
		return
	}
	last: int
	last, newest = change_state(fmt.tprintf("%s/state.txt", file.updates)) or_return
	if last <= file.number { return file.time, true }
	fmt.printfln("  fetching diffs for %d day%s of %s...", last - file.number, "" if last == file.number + 1 else "s", file.path[strings.last_index_any(file.path, "/\\") + 1:])

	all: Changed_Files
	moved_nodes: [dynamic]i64 // sorted, including new nodes
	defer delete(moved_nodes)
	for number in file.number + 1..=last {
		url  := fmt.tprintf("%s/%03d/%03d/%03d.osc.gz", file.updates, number / 1_000_000, number / 1000 % 1000, number % 1000)
		path := cached(GEOFABRIK_CACHE + "/changes.osc.gz")
		os.remove(path)
		download(url, path) or_return
		defer os.remove(path)
		text: [dynamic]u8
		defer delete(text)
		packed, err := os.read_entire_file(path, context.allocator)
		defer delete(packed)
		if err != nil || deflate.decompress_gzip(&text, packed) != nil {
			print_broken(path)
			return
		}
		read_changes(string(text[:]), &all)
	}

	// Nodes can also change without moving, for example when tagged as a crossing.
	{
		ids := make([dynamic]i64, 0, len(all.nodes))
		defer delete(ids)
		for id in all.nodes { append(&ids, id) }
		slice.sort(ids[:])
		before := make([][2]f64, len(ids))
		defer delete(before)
		osm_nodes(file^, ids[:], before) or_return
		for id, i in ids { if linalg.distance(before[i], all.nodes[id]) > 1e-7 { append(&moved_nodes, id) } }
	}

	// Cached elements. Member ways of building and parking relations have no relevant tags of their own.
	also: [dynamic]i64
	defer delete(also)
	for _, r in all.relations { append(&also, ..r.members) }
	old_relations := osm_relations(file, Osm_Feature, osm_feature) or_return
	for r in old_relations { for m in r.members { append(&also, m.way) } }
	slice.sort(also[:])
	ways := osm_ways(file, Osm_Feature, osm_feature, also[:]) or_return

	Found :: struct {
		info:  Osm_Feature,
		nodes: []i64, // to test for the area
		kind:  enum { New, Different, Deleted },
	}
	found: [dynamic]Found
	defer delete(found)
	old := make(map[i64]int, len(ways) * 2)
	defer delete(old)
	moved: map[i64]struct{} // ways with modified geometry
	defer delete(moved)
	for way, i in ways {
		old[way.id] = i
		now, in_file := all.ways[way.id]
		is_moved := in_file && !now.deleted && !slice.equal(now.nodes, way.nodes)
		if !in_file || !is_moved { 
			for node in way.nodes {
				if is_moved { break }
				_, is_moved = slice.binary_search(moved_nodes[:], node)
			}
		}
		if is_moved { moved[way.id] = {} }
		if !way.wanted { continue }
		switch {
		case in_file && (now.deleted || !now.wanted):  append(&found, Found{way.info, way.nodes, .Deleted})
		case is_moved || in_file && now.info != way.info: append(&found, Found{way.info, way.nodes, .Different})
		}
	}
	for id, way in all.ways { if way.wanted && id not_in old { append(&found, Found{way.info, way.nodes, .New}) } }

	nodes_of :: proc(way: i64, ways: []Osm_Way(Osm_Feature), old: map[i64]int, all: Changed_Files) -> []i64 {
		if now, in_file := all.ways[way]; in_file && !now.deleted { return now.nodes }
		if i, known := old[way]; known { return ways[i].nodes }
		return nil
	}
	known_relations: map[i64]struct{}
	defer delete(known_relations)
	for r in old_relations {
		if !(r.info.is_building || r.info.is_parking || r.info.is_pitch) || len(r.members) == 0 { continue }
		known_relations[r.id] = {}
		now, in_file := all.relations[r.id]
		nodes := nodes_of(r.members[0].way, ways, old, all)
		switch {
		case in_file && (now.deleted || !now.wanted): append(&found, Found{r.info, nodes, .Deleted})
		case in_file && now.info != r.info:           append(&found, Found{r.info, nodes, .Different})
		case:
			different := in_file && len(now.members) != len(r.members)
			for m in r.members { different ||= m.way in moved }
			if different { append(&found, Found{r.info, nodes, .Different}) }
		}
	}
	for id, r in all.relations {
		if !r.wanted || !(r.info.is_building || r.info.is_parking || r.info.is_pitch) || id in known_relations || len(r.members) == 0 { continue }
		append(&found, Found{r.info, nodes_of(r.members[0], ways, old, all), .New})
	}

	// Determines which of them are in the area, by the position of their first node.
	ids: [dynamic]i64
	defer delete(ids)
	for f in found { if len(f.nodes) > 0 { append(&ids, f.nodes[0]) } }
	slice.sort(ids[:])
	unique := slice.unique(ids[:])
	places := make([][2]f64, len(unique))
	defer delete(places)
	for &p in places { p = math.nan_f64() }
	osm_nodes(file^, unique, places) or_return
	for f in found {
		if len(f.nodes) == 0 { continue }
		place, is_new := all.nodes[f.nodes[0]]
		if !is_new {
			index, _ := slice.binary_search(unique, f.nodes[0])
			place = places[index]
		}
		if !(place.x >= area.west && place.x <= area.east && place.y >= area.south && place.y <= area.north) { continue }
		is_type := [Change_Type]bool{.Road = f.info.is_road, .Building = f.info.is_building, .Parking = f.info.is_parking, .Pitch = f.info.is_pitch}
		for &changes, type in counts {
			if !is_type[type] { continue }
			switch f.kind {
			case .New:       changes.added   += 1
			case .Different: changes.changed += 1
			case .Deleted:   changes.deleted += 1
			}
		}
	}
	return newest, true
}

// Sequence number and date of the latest diff.
@(private="file")
change_state :: proc(url: string) -> (number: int, date: u32, ok: bool) {
	path := cached(GEOFABRIK_CACHE + "/state.txt")
	os.remove(path)
	download(url, path) or_return
	defer os.remove(path)
	content, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil { return }
	text := string(content)
	for line in strings.split_lines_iterator(&text) {
		if strings.has_prefix(line, "sequenceNumber=") { number = strconv.parse_int(line[len("sequenceNumber="):]) or_return }
		if strings.has_prefix(line, "timestamp=") {
			clean, _ := strings.remove_all(line[len("timestamp="):], "\\", context.temp_allocator)
			when_, _ := time.rfc3339_to_time_utc(clean)
			date = u32(max(time.time_to_unix(when_), 0))
		}
	}
	return number, date, number > 0
}

// Minimal XML tokenizer for the output of Geofabrik.
@(private="file")
read_changes :: proc(text: string, all: ^Changed_Files) {
	attribute :: proc(tag, name: string) -> string {
		key   := fmt.tprintf(` %s="`, name)
		start := strings.index(tag, key)
		if start < 0 { return "" }
		value := tag[start + len(key):]
		return value[:max(strings.index_byte(value, '"'), 0)]
	}
	number :: proc(text: string) -> i64 { return strconv.parse_i64(text) or_else 0 }

	deleted: bool
	id:      i64
	list:    [dynamic]i64 // node references or members
	tags:    [dynamic]Osm_Tag
	defer delete(tags)
	rest := text
	for {
		start := strings.index_byte(rest, '<')
		if start < 0 { break }
		rest = rest[start + 1:]
		end := strings.index_byte(rest, '>')
		if end < 0 { break }
		tag := rest[:end]
		rest = rest[end + 1:]
		name := tag[:strings.index_any(tag, " ") if strings.contains(tag, " ") else len(tag)]
		closed := strings.has_suffix(tag, "/")

		switch name {
		case "create", "modify": deleted = false
		case "delete":           deleted = true
		case "node", "way", "relation":
			id   = number(attribute(tag, "id"))
			list = {}
			clear(&tags)
			if name == "node" && !deleted {
				latitude, longitude := strconv.parse_f64(attribute(tag, "lat")) or_else 0, strconv.parse_f64(attribute(tag, "lon")) or_else 0
				all.nodes[id] = {longitude, latitude}
			}
		case "nd": append(&list, number(attribute(tag, "ref")))
		case "member":
			if attribute(tag, "type") == "way" { append(&list, number(attribute(tag, "ref"))) }
		case "tag":
			value, _ := strings.replace_all(attribute(tag, "v"), "&quot;", `"`, context.temp_allocator)
			value, _  = strings.replace_all(value, "&apos;", "'", context.temp_allocator)
			append(&tags, Osm_Tag{attribute(tag, "k"), value})
		}
		if name == "/way" || name == "way" && closed {
			info, wanted := osm_feature(tags[:])
			all.ways[id] = {list[:], info, wanted && !deleted, deleted}
		}
		if name == "/relation" || name == "relation" && closed {
			info, wanted := osm_feature(tags[:])
			all.relations[id] = {list[:], info, wanted && !deleted, deleted}
		}
	}
}
