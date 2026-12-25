package terrain_tool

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

/*
Files with everything that OpenStreetMap knows about a country or a part of it, by Geofabrik. Its servers for questions, as in airports_osm.odin,
are too slow for all roads of a region.

The format ("PBF") is a list of compressed blocks of about 8000 things each. Nodes are places, and ways are lists of nodes with tags, which are
pairs of texts such as highway = primary. Inside, numbers are written as in Google's "protocol buffers".
*/
GEOFABRIK_CACHE :: "geofabrik"
GEOFABRIK_INDEX :: "https://download.geofabrik.de/index-v1.json"

Osm_File :: struct {
	data:   []u8,
	blocks: []Osm_Block,
}

Osm_Block :: struct {
	content:  []u8,
	has_ways: bool, // known after `osm_ways`
	has_nodes: bool,
}

Osm_Tag :: struct { key, value: string }

Osm_Way :: struct($Info: typeid) {
	id:    i64,
	nodes: []i64,
	info:  Info,
}

// ---- which files

// The smallest files that have all land of the area. This downloads them unless we have them already.
osm_files_for :: proc(area: terrain.Area, heights: Source) -> (paths: []string, ok: bool) {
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

	// Which one has each of many places in the area.
	PLACES :: 64
	found: [dynamic]string
	for row in 0..=PLACES {
		next: for column in 0..=PLACES {
			place := [2]f64{math.lerp(area.west, area.east, f64(column) / PLACES), math.lerp(area.south, area.north, f64(row) / PLACES)}
			height := source_height(heights, earth.location_degrees(place.y, place.x, 0), 200)
			if math.is_nan(height) || height == 0 { continue }
			for e in extracts {
				inside := false
				for polygon in e.geometry.coordinates {
					for ring in polygon {
						for p, i in ring {
							q := ring[(i + 1) % len(ring)]
							if (p.y > place.y) != (q.y > place.y) && place.x < (q.x - p.x) * (place.y - p.y) / (q.y - p.y) + p.x { inside = !inside }
						}
					}
				}
				if !inside { continue }
				if !slice.contains(found[:], e.properties.urls.pbf) { append(&found, e.properties.urls.pbf) }
				continue next
			}
		}
	}

	list: [dynamic]string
	for url in found {
		path := strings.clone(cached(fmt.tprintf(GEOFABRIK_CACHE + "/%s", url[strings.last_index_byte(url, '/') + 1:])))
		if osm_again || !os.exists(path) {
			// Keep the old one until we have the new one.
			fmt.printfln("Getting %s, which can be large...", url)
			fresh := fmt.aprintf("%s.new", path)
			download(url, fresh) or_return
			if os.rename(fresh, path) != nil { return }
		}
		append(&list, path)
	}
	return list[:], true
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
				field, value, _ := next_field(&info) or_return
				if field == 32 { osm_oldest = min(osm_oldest, u32(value)) if osm_oldest > 0 else u32(value) }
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

// All ways for which `parse` returns true. The tags only exist until it returns.
osm_ways :: proc(file: ^Osm_File, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool)) -> (ways: []Osm_Way(Info), ok: bool) {
	Job :: struct {
		file:   ^Osm_File,
		parse:  proc(tags: []Osm_Tag) -> (info: Info, wanted: bool),
		ways:   [dynamic]Osm_Way(Info),
		failed: bool,
		mutex:  sync.Mutex,
	}
	job := Job{file = file, parse = parse}
	parallel(len(file.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := &job.file.blocks[index]
		found := make([dynamic]Osm_Way(Info), context.temp_allocator)
		good  := ways_in_block(block, Info, job.parse, &found)
		sync.guard(&job.mutex)
		if !good { job.failed = true }
		append(&job.ways, ..found[:])
	})
	return job.ways[:], !job.failed
}

@(private="file")
ways_in_block :: proc(block: ^Osm_Block, $Info: typeid, parse: proc(tags: []Osm_Tag) -> (info: Info, wanted: bool), found: ^[dynamic]Osm_Way(Info)) -> (ok: bool) {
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
			if kind == 1 || kind == 2 { block.has_nodes = true }
			if kind != 3 { continue }
			block.has_ways = true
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
			info := parse(tags[:]) or_continue
			list: [dynamic]i64
			last: i64
			for len(nodes) > 0 {
				take_delta(&nodes, &last) or_return
				append(&list, last)
			}
			if len(list) >= 2 { append(found, Osm_Way(Info){id, list[:], info}) } else { delete(list) }
		}
	}
	return true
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
	step := 100.0 // in billionths of a degree
	corner: [2]f64
	for rest := all; len(rest) > 0; {
		field, value, _ := next_field(&rest) or_return
		switch field {
		case 17: step     = f64(value)
		case 19: corner.y = f64(i64(value))
		case 20: corner.x = f64(i64(value))
		}
	}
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
