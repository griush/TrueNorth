package terrain_tool

import "../../buildings"
import "../../earth"
import "../../terrain"
import "core:compress/deflate"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

/*
Files with everything that OpenStreetMap knows about a country or a part of it, by Geofabrik. Its servers for questions, as in airports_osm.odin,
are too slow for all roads and buildings of a region.

The format ("PBF") is a list of compressed blocks of about 8000 things each. Nodes are places, and ways are lists of nodes with tags, which are
pairs of texts such as highway = primary. Relations are lists of ways, also with tags: buildings with a courtyard, for example. Inside, numbers
are written as in Google's "protocol buffers".
*/
GEOFABRIK_CACHE :: "geofabrik"
GEOFABRIK_INDEX :: "https://download.geofabrik.de/index-v1.json"

Osm_File :: struct {
	path:   string,
	data:   []u8,
	blocks: []Osm_Block,

	time:    u32,    // it has all changes that people made until then, in seconds since 1970
	updates: string, // where the changes of every day since then are, see osm_changes.odin
	number:  int,    // of the last day that it has
}

Osm_Block :: struct {
	content:       []u8,
	has_nodes:     bool, // these are known after `osm_ways` or `osm_relations`
	has_ways:      bool,
	has_relations: bool,
	known:         bool,
}

Osm_Tag :: struct { key, value: string }

Osm_Way :: struct($Info: typeid) {
	id:    i64,
	nodes: []i64,
	info:  Info,
	wanted: bool, // because of its tags
}

Osm_Relation :: struct($Info: typeid) {
	id:      i64,
	members: []Osm_Member, // only the ways
	info:    Info,
}

Osm_Member :: struct {
	way:   i64,
	inner: bool, // the edge of a hole
}

// ---- which files

OSM_PLACES :: 65 // in each direction

// Where `osm_urls_for` looks: OSM_PLACES by OSM_PLACES places in the area, row by row.
osm_place :: proc(area: terrain.Area, index: int) -> earth.Location {
	column, row := f64(index % OSM_PLACES) / (OSM_PLACES - 1), f64(index / OSM_PLACES) / (OSM_PLACES - 1)
	return earth.location_degrees(math.lerp(area.south, area.north, row), math.lerp(area.west, area.east, column), 0)
}

// The smallest files that have all land of the area. `is_land` says that for each `osm_place`.
osm_urls_for :: proc(area: terrain.Area, is_land: []bool) -> (urls: []string, ok: bool) {
	Feature :: struct {
		properties: struct { id, parent: string, urls: struct { pbf: string } },
		geometry:   struct { coordinates: [][][][2]f64 }, // polygons, of rings, of longitudes and latitudes
	}
	index: struct { features: []Feature }
	index_path := cached(GEOFABRIK_CACHE + "/index-v1.json")
	download(GEOFABRIK_INDEX, index_path) or_return
	text, err := os.read_entire_file(index_path, context.allocator)
	if err != nil || json.unmarshal(text, &index) != nil {
		print_broken(index_path)
		return
	}

	Extract :: struct { using feature: ^Feature, size: f64 }
	extracts: [dynamic]Extract
	for &f in index.features {
		if f.properties.urls.pbf == "" { continue }
		size := 0.0
		for polygon in f.geometry.coordinates {
			sum := 0.0
			ring := polygon[0]
			for p, i in ring {
				q := ring[(i + 1) % len(ring)]
				sum += p.x * q.y - q.x * p.y
			}
			size += abs(sum) / 2
		}
		append(&extracts, Extract{&f, size})
	}
	slice.sort_by(extracts[:], proc(a, b: Extract) -> bool { return a.size < b.size })

	found: [dynamic]string
	next: for land, i in is_land {
		if !land { continue }
		here  := osm_place(area, i)
		place := [2]f64{math.to_degrees(here.longitude), math.to_degrees(here.latitude)}
		for e in extracts {
			inside := false
			for polygon in e.geometry.coordinates {
				for ring in polygon { inside ~= buildings.inside(ring, place) }
			}
			if !inside { continue }
			if !slice.contains(found[:], e.properties.urls.pbf) { append(&found, e.properties.urls.pbf) }
			continue next
		}
	}
	return found[:], true
}

osm_file_path :: proc(url: string) -> string {
	return strings.clone(cached(fmt.tprintf(GEOFABRIK_CACHE + "/%s", url[strings.last_index_byte(url, '/') + 1:])))
}

// Downloads the files for the area, unless we have them already, and opens them. They stay in memory until `osm_close`.
osm_files_load :: proc(area: terrain.Area, heights: Source) -> (files: []Osm_File, ok: bool) {
	is_land := make([]bool, OSM_PLACES * OSM_PLACES)
	defer delete(is_land)
	for &land, i in is_land {
		height := source_height(heights, osm_place(area, i), 200)
		land = !math.is_nan(height) && height != 0
	}
	urls := osm_urls_for(area, is_land) or_return
	files = make([]Osm_File, len(urls))
	for url, i in urls {
		path := osm_file_path(url)
		if osm_again || !os.exists(path) {
			// Keep the old one until we have the new one.
			fmt.printfln("Getting %s, which can be large...", url)
			fresh := fmt.aprintf("%s.new", path)
			download(url, fresh) or_return
			// It has the date of the server, but `osm_file_changes` wants to know if it's newer than a region file.
			_ = os.change_times(fresh, time.now(), time.now())
			if os.rename(fresh, path) != nil { return }
		}
		files[i] = osm_open(path) or_return
		if files[i].time > 0 { osm_oldest = min(osm_oldest, files[i].time) if osm_oldest > 0 else files[i].time }
	}
	return files, true
}

// ---- the format

// Takes the next field of a protocol buffer. Only one of `value` and `content` means something, depending on the type.
@(private="file")
next_field :: proc(bytes: ^[]u8) -> (field: int, value: u64, content: []u8, ok: bool) {
	if len(bytes) == 0 { return }
	key := take_varint(bytes) or_return
	field = int(key >> 3)
	switch key & 7 {
	case 0:
		value = take_varint(bytes) or_return
	case 1, 5:
		size := 8 if key & 7 == 1 else 4
		if len(bytes) < size { return }
		bytes^ = bytes[size:]
	case 2:
		size := take_varint(bytes) or_return
		if size > u64(len(bytes)) { return }
		content = bytes[:size]
		bytes^ = bytes[size:]
	case:
		return
	}
	return field, value, content, true
}

@(private="file")
take_varint :: proc(bytes: ^[]u8) -> (value: u64, ok: bool) {
	for b, i in bytes {
		if i == 10 { return }
		value |= u64(b & 127) << uint(7 * i)
		if b < 128 {
			bytes^ = bytes[i + 1:]
			return value, true
		}
	}
	return
}

// Lists of numbers only have the difference to the one before, with the sign in the lowest bit.
@(private="file")
take_delta :: proc(bytes: ^[]u8, sum: ^i64) -> bool {
	n, ok := take_varint(bytes)
	sum^ += i64(n >> 1) ~ -i64(n & 1)
	return ok
}

@(private="file")
unpack :: proc(block: []u8) -> (content: []u8, ok: bool) {
	block := block
	size: int
	compressed: []u8
	for len(block) > 0 {
		field, value, bytes := next_field(&block) or_return
		switch field {
		case 1: return bytes, true
		case 2: size = int(value)
		case 3: compressed = bytes
		}
	}
	if size <= 0 || size > 64 << 20 || compressed == nil { return }
	out := make([dynamic]u8, 0, size, context.temp_allocator)
	if deflate.decompress_zlib(&out, compressed, size, {max_output_size = size}, context.temp_allocator) != nil { return }
	return out[:], true
}

osm_open :: proc(path: string) -> (file: Osm_File, ok: bool) {
	defer if !ok { print_broken(path) }
	file.path = path
	err: os.Error
	file.data, err = os.read_entire_file(path, context.allocator)
	if err != nil { return }
	blocks: [dynamic]Osm_Block
	rest := file.data
	for len(rest) > 0 {
		if len(rest) < 4 { return }
		header_size := int((^u32be)(raw_data(rest))^)
		rest = rest[4:]
		if header_size > len(rest) { return }
		header := rest[:header_size]
		rest = rest[header_size:]
		type: string
		size := -1
		for len(header) > 0 {
			field, value, bytes := next_field(&header) or_return
			if field == 1 { type = string(bytes) }
			if field == 3 { size = int(value) }
		}
		if size < 0 || size > len(rest) { return }
		content := rest[:size]
		rest = rest[size:]
		if type == "OSMData" { append(&blocks, Osm_Block{content = content}) }
		if type == "OSMHeader" {
			// It has all changes that people made until this time.
			info := unpack(content) or_return
			for len(info) > 0 {
				field, value, text := next_field(&info) or_return
				switch field {
				case 32: file.time    = u32(value)
				case 33: file.number  = int(value)
				case 34: file.updates = strings.clone(string(text))
				}
			}
		}
	}
	file.blocks = blocks[:]
	return file, true
}

osm_close :: proc(file: ^Osm_File) {
	delete(file.data)
	delete(file.blocks)
	file^ = {}
}

// All ways for which `parse` returns true, and those with a number in `also`, which must be sorted. The tags only exist until `parse` returns.
osm_ways :: proc(file: ^Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), also: []i64 = nil) -> (ways: []Osm_Way(Info), ok: bool) {
	Job :: struct {
		file:   ^Osm_File,
		parse:  proc(tags: []Osm_Tag) -> (info: Info, wanted: bool),
		also:   []i64,
		ways:   [dynamic]Osm_Way(Info),
		failed: bool,
		mutex:  sync.Mutex,
	}
	job := Job{file = file, parse = parse, also = also}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := &job.file.blocks[index]
		if block.known && !block.has_ways { return }
		found := make([dynamic]Osm_Way(Info), context.temp_allocator)
		good  := ways_in_block(block, Info, job.parse, job.also, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.ways, ..found[:])
	})
	return job.ways[:], !job.failed
}

@(private="file")
ways_in_block :: proc(block: ^Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), also: []i64, found: ^[dynamic]Osm_Way(Info)) -> (ok: bool) {
	texts := make([dynamic]string, context.temp_allocator)
	tags  := make([dynamic]Osm_Tag, context.temp_allocator)
	all   := unpack(block.content) or_return
	for rest := all; len(rest) > 0; {
		field, _, group := next_field(&rest) or_return
		if field == 1 { // all texts in the block, which come before the rest
			for len(group) > 0 {
				_, _, text := next_field(&group) or_return
				append(&texts, string(text))
			}
		}
		if field != 2 { continue }
		for len(group) > 0 {
			kind, _, way := next_field(&group) or_return
			block.has_nodes     ||= kind == 1 || kind == 2
			block.has_ways      ||= kind == 3
			block.has_relations ||= kind == 4
			if kind != 3 { continue }
			id: i64
			keys, values, nodes: []u8
			for len(way) > 0 {
				part, value, bytes := next_field(&way) or_return
				switch part {
				case 1: id     = i64(value)
				case 2: keys   = bytes
				case 3: values = bytes
				case 8: nodes  = bytes
				}
			}
			clear(&tags)
			for len(keys) > 0 {
				key, value := take_varint(&keys) or_return, take_varint(&values) or_return
				if key >= u64(len(texts)) || value >= u64(len(texts)) { return }
				append(&tags, Osm_Tag{texts[key], texts[value]})
			}
			info, wanted := parse(tags[:])
			if !wanted {
				if len(also) == 0 { continue }
				if _, is_also := slice.binary_search(also, id); !is_also { continue }
			}
			list: [dynamic]i64
			last: i64
			for len(nodes) > 0 {
				take_delta(&nodes, &last) or_return
				append(&list, last)
			}
			if len(list) >= 2 { append(found, Osm_Way(Info){id, list[:], info, wanted}) } else { delete(list) }
		}
	}
	block.known = true
	return true
}

// All relations for which `parse` returns true. As `osm_ways`.
osm_relations :: proc(file: ^Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool)) -> (relations: []Osm_Relation(Info), ok: bool) {
	Job :: struct {
		file:      ^Osm_File,
		parse:     proc(tags: []Osm_Tag) -> (info: Info, wanted: bool),
		relations: [dynamic]Osm_Relation(Info),
		failed:    bool,
		mutex:     sync.Mutex,
	}
	job := Job{file = file, parse = parse}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := &job.file.blocks[index]
		if block.known && !block.has_relations { return }
		found := make([dynamic]Osm_Relation(Info), context.temp_allocator)
		good  := relations_in_block(block, Info, job.parse, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.relations, ..found[:])
	})
	return job.relations[:], !job.failed
}

@(private="file")
relations_in_block :: proc(block: ^Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), found: ^[dynamic]Osm_Relation(Info)) -> (ok: bool) {
	texts := make([dynamic]string, context.temp_allocator)
	tags  := make([dynamic]Osm_Tag, context.temp_allocator)
	all   := unpack(block.content) or_return
	for rest := all; len(rest) > 0; {
		field, _, group := next_field(&rest) or_return
		if field == 1 {
			for len(group) > 0 {
				_, _, text := next_field(&group) or_return
				append(&texts, string(text))
			}
		}
		if field != 2 { continue }
		for len(group) > 0 {
			kind, _, relation := next_field(&group) or_return
			block.has_nodes     ||= kind == 1 || kind == 2
			block.has_ways      ||= kind == 3
			block.has_relations ||= kind == 4
			if kind != 4 { continue }
			id: i64
			keys, values, roles, members, types: []u8
			for len(relation) > 0 {
				part, value, bytes := next_field(&relation) or_return
				switch part {
				case 1:  id      = i64(value)
				case 2:  keys    = bytes
				case 3:  values  = bytes
				case 8:  roles   = bytes
				case 9:  members = bytes
				case 10: types   = bytes
				}
			}
			clear(&tags)
			for len(keys) > 0 {
				key, value := take_varint(&keys) or_return, take_varint(&values) or_return
				if key >= u64(len(texts)) || value >= u64(len(texts)) { return }
				append(&tags, Osm_Tag{texts[key], texts[value]})
			}
			info := parse(tags[:]) or_continue
			list: [dynamic]Osm_Member
			last: i64
			for len(members) > 0 {
				take_delta(&members, &last) or_return
				type, role := take_varint(&types) or_return, take_varint(&roles) or_return
				if role >= u64(len(texts)) { return }
				if type == 1 { append(&list, Osm_Member{last, texts[role] == "inner"}) }
			}
			append(found, Osm_Relation(Info){id, list[:], info})
		}
	}
	block.known = true
	return true
}

Osm_Point :: struct($Info: typeid) {
	id:    i64,
	place: [2]f64, // longitude and latitude in degrees
	info:  Info,
}

// All nodes with tags for which `parse` returns true. As `osm_ways`.
osm_points :: proc(file: ^Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool)) -> (points: []Osm_Point(Info), ok: bool) {
	Job :: struct {
		file:   ^Osm_File,
		parse:  proc(tags: []Osm_Tag) -> (info: Info, wanted: bool),
		points: [dynamic]Osm_Point(Info),
		failed: bool,
		mutex:  sync.Mutex,
	}
	job := Job{file = file, parse = parse}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := job.file.blocks[index]
		if block.known && !block.has_nodes { return }
		found := make([dynamic]Osm_Point(Info), context.temp_allocator)
		good  := points_in_block(block, Info, job.parse, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.points, ..found[:])
	})
	return job.points[:], !job.failed
}

@(private="file")
points_in_block :: proc(block: Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), found: ^[dynamic]Osm_Point(Info)) -> (ok: bool) {
	all   := unpack(block.content) or_return
	texts := make([dynamic]string, context.temp_allocator)
	tags  := make([dynamic]Osm_Tag, context.temp_allocator)
	step, corner := map_of_block(all) or_return
	for rest := all; len(rest) > 0; {
		field, _, group := next_field(&rest) or_return
		if field == 1 {
			for len(group) > 0 {
				_, _, text := next_field(&group) or_return
				append(&texts, string(text))
			}
		}
		if field != 2 { continue }
		for len(group) > 0 {
			kind, _, nodes := next_field(&group) or_return
			if kind != 2 { continue }
			id_bytes, latitudes, longitudes, tag_bytes: []u8
			for len(nodes) > 0 {
				part, _, bytes := next_field(&nodes) or_return
				switch part {
				case 1:  id_bytes   = bytes
				case 8:  latitudes  = bytes
				case 9:  longitudes = bytes
				case 10: tag_bytes  = bytes // key, value, key, value, 0 for each node
				}
			}
			id, latitude, longitude: i64
			for len(id_bytes) > 0 && len(tag_bytes) > 0 {
				take_delta(&id_bytes, &id)          or_return
				take_delta(&latitudes, &latitude)   or_return
				take_delta(&longitudes, &longitude) or_return
				clear(&tags)
				for {
					key := take_varint(&tag_bytes) or_return
					if key == 0 { break }
					value := take_varint(&tag_bytes) or_return
					if key >= u64(len(texts)) || value >= u64(len(texts)) { return }
					append(&tags, Osm_Tag{texts[key], texts[value]})
				}
				if len(tags) == 0 { continue }
				if info, wanted := parse(tags[:]); wanted {
					append(found, Osm_Point(Info){id, (corner + step * [2]f64{f64(longitude), f64(latitude)}) * 1e-9, info})
				}
			}
		}
	}
	return true
}

// The numbers in a block are steps from a corner. In billionths of a degree.
@(private="file")
map_of_block :: proc(content: []u8) -> (step: f64, corner: [2]f64, ok: bool) {
	step = 100
	for rest := content; len(rest) > 0; {
		field, value, _ := next_field(&rest) or_return
		switch field {
		case 17: step     = f64(value)
		case 19: corner.y = f64(i64(value))
		case 20: corner.x = f64(i64(value))
		}
	}
	return step, corner, true
}

// Where the nodes with these numbers are: longitude and latitude in degrees. `ids` must be sorted. Those that aren't in this file stay as they are.
osm_nodes :: proc(file: Osm_File, ids: []i64, places: [][2]f64) -> (ok: bool) {
	Job :: struct {
		file:   Osm_File,
		ids:    []i64,
		places: [][2]f64,
		failed: bool,
	}
	job := Job{file, ids, places, false}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := job.file.blocks[index]
		if block.has_nodes && !nodes_in_block(block, job.ids, job.places) { sync.atomic_store(&job.failed, true) }
	})
	return !job.failed
}

@(private="file")
nodes_in_block :: proc(block: Osm_Block, ids: []i64, places: [][2]f64) -> (ok: bool) {
	all := unpack(block.content) or_return
	step, corner := map_of_block(all) or_return
	for rest := all; len(rest) > 0; {
		field, _, group := next_field(&rest) or_return
		if field != 2 { continue }
		for len(group) > 0 {
			kind, _, nodes := next_field(&group) or_return
			if kind != 2 { continue } // Geofabrik always uses this way to store them, "dense"
			id_bytes, latitudes, longitudes: []u8
			for len(nodes) > 0 {
				part, _, bytes := next_field(&nodes) or_return
				switch part {
				case 1: id_bytes   = bytes
				case 8: latitudes  = bytes
				case 9: longitudes = bytes
				}
			}
			id, latitude, longitude, before: i64
			next := 0
			for len(id_bytes) > 0 {
				take_delta(&id_bytes, &id)          or_return
				take_delta(&latitudes, &latitude)   or_return
				take_delta(&longitudes, &longitude) or_return
				// Both lists are sorted, so the next one we want is usually close.
				if id < before || next == 0 { next, _ = slice.binary_search(ids, id) }
				before = id
				for next < len(ids) && ids[next] < id { next += 1 }
				if next < len(ids) && ids[next] == id { places[next] = (corner + step * [2]f64{f64(longitude), f64(latitude)}) * 1e-9 }
			}
		}
	}
	return true
}
