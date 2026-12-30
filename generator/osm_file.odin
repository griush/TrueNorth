package generator

import "../buildings"
import "../earth"
import "../terrain"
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
Reader for OpenStreetMap extracts by Geofabrik. The Overpass API, as used in airports_osm.odin, is not suited for the amount of road and building
data in a region.

The PBF format consists of compressed blocks with about 8000 elements each, encoded as Protocol Buffers. Nodes are positions, ways are lists of nodes,
and relations are lists of members, such as buildings with courtyards. All have key-value tags.
*/
GEOFABRIK_CACHE :: "geofabrik"
GEOFABRIK_INDEX :: "https://download.geofabrik.de/index-v1.json"

Osm_File :: struct {
	path:   string,
	data:   []u8,
	blocks: []Osm_Block,
	near:   []i64,      // sorted IDs of the nodes in the area, including OSM_MARGIN
	tagged: []Osm_Node, // those with tags

	time:    u32,    // Unix timestamp of the data
	updates: string, // URL of the daily diffs, see osm_changes.odin
	number:  int,    // sequence number of the last included diff
}

Osm_Block :: struct {
	content:       []u8,
	first, last:   i64, // range of the node IDs. Empty if there are none.
	has_ways:      bool,
	has_relations: bool,
}

// Node with tags.
Osm_Node :: struct {
	id:    i64,
	place: [2]f64, // longitude and latitude in degrees
	tags:  []Osm_Tag,
}

// m around the area. Must exceed the margin of the buildings (0.2 degrees), and the distance of the volcanoes that are relevant for rocks.odin.
OSM_MARGIN :: 25_000.0

Osm_Tag :: struct { key, value: string }

Osm_Way :: struct($Info: typeid) {
	id:    i64,
	nodes: []i64,
	info:  Info,
	wanted: bool, // selected by its tags
}

Osm_Relation :: struct($Info: typeid) {
	id:      i64,
	members: []Osm_Member, // ways only
	info:    Info,
}

Osm_Member :: struct {
	way:   i64,
	inner: bool, // inner ring
}

// ---- File selection

OSM_PLACES :: 65 // per axis

// Sample points for `osm_urls_for`: OSM_PLACES x OSM_PLACES positions in the area, row-major.
osm_place :: proc(area: terrain.Area, index: int) -> earth.Location {
	column, row := f64(index % OSM_PLACES) / (OSM_PLACES - 1), f64(index / OSM_PLACES) / (OSM_PLACES - 1)
	return earth.location_degrees(math.lerp(area.south, area.north, row), math.lerp(area.west, area.east, column), 0)
}

// The smallest set of extracts that covers all land in the area. `is_land` contains the result for each `osm_place`.
osm_urls_for :: proc(area: terrain.Area, is_land: []bool) -> (urls: []string, ok: bool) {
	Feature :: struct {
		properties: struct { id, parent: string, urls: struct { pbf: string } },
		geometry:   struct { coordinates: [][][][2]f64 }, // polygons, rings, positions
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

// Opens the extracts of the area, downloading them if they aren't cached. They stay in memory until `osm_close`.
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
			// The cached file is only replaced after a complete download.
			fmt.printfln("Downloading %s, this can be large...", url)
			fresh := fmt.aprintf("%s.new", path)
			download(url, fresh) or_return
			// The modification time is that of the server, but `osm_file_changes` requires the time relative to the region file.
			_ = os.change_times(fresh, time.now(), time.now())
			if os.rename(fresh, path) != nil { return }
		}
		files[i] = osm_open(path, area) or_return
		if files[i].time > 0 { osm_oldest = min(osm_oldest, files[i].time) if osm_oldest > 0 else files[i].time }
	}
	return files, true
}

// ---- PBF format

// Reads the next Protocol Buffers field. Either `value` or `content` is valid, depending on the wire type.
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

// Packed lists are delta-encoded with ZigZag varints.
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

// Also indexes the blocks and the nodes near the area, as the other procedures would otherwise decompress the entire file for each kind of element.
osm_open :: proc(path: string, area: terrain.Area) -> (file: Osm_File, ok: bool) {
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
			// Timestamp of the data.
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
	osm_index(&file, area) or_return
	return file, true
}

osm_close :: proc(file: ^Osm_File) {
	delete(file.data)
	delete(file.blocks)
	delete(file.near)
	for node in file.tagged {
		for tag in node.tags { delete(tag.key); delete(tag.value) }
		delete(node.tags)
	}
	delete(file.tagged)
	file^ = {}
}

// Iterates over the elements of a decompressed block. `failed` is set if it is corrupt.
@(private="file")
Elements :: struct {
	rest, group: []u8,
	failed:      bool,
}

@(private="file") DENSE_NODES :: 2 // values of `kind`. Geofabrik only uses the dense encoding for nodes.
@(private="file") WAY         :: 3
@(private="file") RELATION    :: 4

@(private="file")
next_element :: proc(e: ^Elements) -> (kind: int, element: []u8, ok: bool) {
	defer e.failed ||= !ok && len(e.rest) + len(e.group) > 0
	for len(e.group) == 0 {
		field, _, content := next_field(&e.rest) or_return
		if field == 2 { e.group = content }
	}
	kind, _, element = next_field(&e.group) or_return
	return kind, element, true
}

// String table of a block, which tags and roles refer to.
@(private="file")
texts_of_block :: proc(content: []u8) -> (texts: []string, ok: bool) {
	list := make([dynamic]string, context.temp_allocator)
	for rest := content; len(rest) > 0; {
		field, _, table := next_field(&rest) or_return
		if field != 1 { continue }
		for len(table) > 0 {
			_, _, text := next_field(&table) or_return
			append(&list, string(text))
		}
		break
	}
	return list[:], true
}

@(private="file")
read_tags :: proc(keys, values: []u8, texts: []string, tags: ^[dynamic]Osm_Tag) -> (ok: bool) {
	keys, values := keys, values
	clear(tags)
	for len(keys) > 0 {
		key, value := take_varint(&keys) or_return, take_varint(&values) or_return
		if key >= u64(len(texts)) || value >= u64(len(texts)) { return }
		append(tags, Osm_Tag{texts[key], texts[value]})
	}
	return true
}

// Iterates over the nodes of a DENSE_NODES element. Coordinates are relative to the block offset, in units of 1e-9 degrees.
@(private="file")
Dense_Nodes :: struct {
	ids, latitudes, longitudes: []u8,
	tags:   []u8, // key and value indices, terminated by 0 per node. Empty if no node has tags.
	id:     i64,
	at:     [2]i64,
	step:   f64,
	corner: [2]f64,
}

@(private="file")
dense_nodes :: proc(block, element: []u8) -> (nodes: Dense_Nodes, ok: bool) {
	nodes.step = 100
	for rest := block; len(rest) > 0; {
		field, value, _ := next_field(&rest) or_return
		switch field {
		case 17: nodes.step     = f64(value)
		case 19: nodes.corner.y = f64(i64(value))
		case 20: nodes.corner.x = f64(i64(value))
		}
	}
	for rest := element; len(rest) > 0; {
		part, _, bytes := next_field(&rest) or_return
		switch part {
		case 1:  nodes.ids        = bytes
		case 8:  nodes.latitudes  = bytes
		case 9:  nodes.longitudes = bytes
		case 10: nodes.tags       = bytes
		}
	}
	return nodes, true
}

// Longitude and latitude in degrees.
@(private="file")
next_node :: proc(n: ^Dense_Nodes) -> (place: [2]f64, ok: bool) {
	take_delta(&n.ids, &n.id)          or_return
	take_delta(&n.latitudes, &n.at.y)  or_return
	take_delta(&n.longitudes, &n.at.x) or_return
	return (n.corner + n.step * [2]f64{f64(n.at.x), f64(n.at.y)}) * 1e-9, true
}

@(private="file")
osm_index :: proc(file: ^Osm_File, area: terrain.Area) -> (ok: bool) {
	Found :: struct { near: [dynamic]i64, tagged: [dynamic]Osm_Node }
	Job :: struct {
		file:      ^Osm_File,
		low, high: [2]f64,
		found:     []Found, // per block
		failed:    bool,
	}
	margin := OSM_MARGIN / earth.meters_per_degree(math.to_radians(max(abs(area.south), abs(area.north))))
	job := Job{
		file  = file,
		low   = [2]f64{area.west, area.south} - margin,
		high  = [2]f64{area.east, area.north} + margin,
		found = make([]Found, len(file.blocks)),
	}
	defer delete(job.found)
	index_block :: proc(job: ^Job, block: ^Osm_Block, found: ^Found) -> (ok: bool) {
		content := unpack(block.content) or_return
		texts   := texts_of_block(content) or_return
		tags    := make([dynamic]Osm_Tag, context.temp_allocator)
		block.first, block.last = max(i64), min(i64)
		elements := Elements{rest = content}
		for {
			kind, element := next_element(&elements) or_break
			block.has_ways      ||= kind == WAY
			block.has_relations ||= kind == RELATION
			if kind != DENSE_NODES { continue }
			nodes := dense_nodes(content, element) or_return
			for len(nodes.ids) > 0 {
				place := next_node(&nodes) or_return
				block.first, block.last = min(block.first, nodes.id), max(block.last, nodes.id)
				clear(&tags)
				for len(nodes.tags) > 0 {
					key := take_varint(&nodes.tags) or_return
					if key == 0 { break }
					value := take_varint(&nodes.tags) or_return
					if key >= u64(len(texts)) || value >= u64(len(texts)) { return }
					append(&tags, Osm_Tag{texts[key], texts[value]})
				}
				if place.x < job.low.x || place.y < job.low.y || place.x > job.high.x || place.y > job.high.y { continue }
				append(&found.near, nodes.id)
				if len(tags) == 0 { continue }
				for &tag in tags { tag = {strings.clone(tag.key), strings.clone(tag.value)} }
				append(&found.tagged, Osm_Node{nodes.id, place, slice.clone(tags[:])})
			}
		}
		return !elements.failed
	}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		if !index_block(job, &job.file.blocks[index], &job.found[index]) { sync.atomic_store(&job.failed, true) }
	})
	near:   [dynamic]i64
	tagged: [dynamic]Osm_Node
	for found in job.found {
		append(&near,   ..found.near[:])
		append(&tagged, ..found.tagged[:])
		delete(found.near)
		delete(found.tagged)
	}
	if !slice.is_sorted(near[:]) { slice.sort(near[:]) }
	file.near, file.tagged = near[:], tagged[:]
	return !job.failed
}

/*
All ways for which `parse` returns true, and those with an ID in `also`, which must be sorted. With `only_near`, ways without a node near the area are
omitted. Not applicable to large polygons, as they can enclose the area. Tags are only valid during `parse`.
*/
osm_ways :: proc(
	file: ^Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), also: []i64 = nil, only_near := false,
) -> (ways: []Osm_Way(Info), ok: bool) {
	Job :: struct {
		file:      ^Osm_File,
		parse:     proc(tags: []Osm_Tag) -> (info: Info, wanted: bool),
		also:      []i64,
		only_near: bool,
		ways:      [dynamic]Osm_Way(Info),
		failed:    bool,
		mutex:     sync.Mutex,
	}
	job := Job{file = file, parse = parse, also = also, only_near = only_near}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := job.file.blocks[index]
		if !block.has_ways { return }
		found := make([dynamic]Osm_Way(Info), context.temp_allocator)
		good  := ways_in_block(block, Info, job.parse, job.also, job.file.near if job.only_near else nil, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.ways, ..found[:])
	})
	return job.ways[:], !job.failed
}

// `near` is nil to include all ways.
@(private="file")
ways_in_block :: proc(
	block: Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), also, near: []i64, found: ^[dynamic]Osm_Way(Info),
) -> (ok: bool) {
	content := unpack(block.content) or_return
	texts   := texts_of_block(content) or_return
	tags    := make([dynamic]Osm_Tag, context.temp_allocator)
	list    := make([dynamic]i64, context.temp_allocator)
	elements := Elements{rest = content}
	for {
		kind, way := next_element(&elements) or_break
		if kind != WAY { continue }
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
		read_tags(keys, values, texts, &tags) or_return
		info, wanted := parse(tags[:])
		if !wanted {
			if _, is_also := slice.binary_search(also, id); !is_also { continue }
		}
		clear(&list)
		last: i64
		is_near := near == nil
		for len(nodes) > 0 {
			take_delta(&nodes, &last) or_return
			append(&list, last)
			if !is_near { _, is_near = slice.binary_search(near, last) }
		}
		if len(list) >= 2 && is_near { append(found, Osm_Way(Info){id, slice.clone(list[:]), info, wanted}) }
	}
	return !elements.failed
}

// All relations for which `parse` returns true. See `osm_ways`.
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
		block := job.file.blocks[index]
		if !block.has_relations { return }
		found := make([dynamic]Osm_Relation(Info), context.temp_allocator)
		good  := relations_in_block(block, Info, job.parse, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.relations, ..found[:])
	})
	return job.relations[:], !job.failed
}

@(private="file")
relations_in_block :: proc(block: Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), found: ^[dynamic]Osm_Relation(Info)) -> (ok: bool) {
	content := unpack(block.content) or_return
	texts   := texts_of_block(content) or_return
	tags    := make([dynamic]Osm_Tag, context.temp_allocator)
	elements := Elements{rest = content}
	for {
		kind, relation := next_element(&elements) or_break
		if kind != RELATION { continue }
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
		read_tags(keys, values, texts, &tags) or_return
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
	return !elements.failed
}

Osm_Point :: struct($Info: typeid) {
	id:    i64,
	place: [2]f64, // longitude and latitude in degrees
	info:  Info,
}

// All tagged nodes near the area for which `parse` returns true.
osm_points :: proc(file: Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool)) -> []Osm_Point(Info) {
	points: [dynamic]Osm_Point(Info)
	for node in file.tagged {
		if info, wanted := parse(node.tags); wanted { append(&points, Osm_Point(Info){node.id, node.place, info}) }
	}
	return points[:]
}

// Resolves node IDs to longitude and latitude in degrees. `ids` must be sorted. Positions of nodes missing from this file are not modified.
osm_nodes :: proc(file: Osm_File, ids: []i64, places: [][2]f64) -> (ok: bool) {
	Job :: struct {
		file:   Osm_File,
		ids:    []i64,
		places: [][2]f64,
		failed: bool,
	}
	job := Job{file, ids, places, false}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		if !nodes_in_block(job.file.blocks[index], job.ids, job.places) { sync.atomic_store(&job.failed, true) }
	})
	return !job.failed
}

@(private="file")
nodes_in_block :: proc(block: Osm_Block, ids: []i64, places: [][2]f64) -> (ok: bool) {
	start, _ := slice.binary_search(ids, block.first)
	if start == len(ids) || ids[start] > block.last { return true } // none of them, so there is no need to decompress it
	content  := unpack(block.content) or_return
	elements := Elements{rest = content}
	for {
		kind, element := next_element(&elements) or_break
		if kind != DENSE_NODES { continue }
		nodes  := dense_nodes(content, element) or_return
		next   := start
		before := min(i64)
		for len(nodes.ids) > 0 {
			place := next_node(&nodes) or_return
			// Merge of two sorted lists.
			if nodes.id < before { next, _ = slice.binary_search(ids, nodes.id) }
			before = nodes.id
			for next < len(ids) && ids[next] < nodes.id { next += 1 }
			if next < len(ids) && ids[next] == nodes.id { places[next] = place }
		}
	}
	return !elements.failed
}
