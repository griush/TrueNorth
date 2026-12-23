package terrain_tool

import "../../airports"
import "../../earth"
import "../../terrain"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

/*
Runways from OpenStreetMap, a map of the world that everybody can edit. We ask a public server for only those in the
area. Volunteers draw runways as lines, often in several pieces, and don't always say how wide they are. So this puts the
pieces together, and fills in what is missing.
*/
@(rodata)
OVERPASS := [?]string{"https://overpass-api.de/api/interpreter", "https://overpass.private.coffee/api/interpreter"} // by volunteers
OSM_CACHE  :: "data/cache/openstreetmap"
OSM_NOTICE :: `Coastlines and airports: © OpenStreetMap contributors, available under the Open Database License. See openstreetmap.org/copyright.`

SHORTEST_RUNWAY :: 250 // m. Shorter ones are for model planes.

Osm_Element :: struct {
	tags:     map[string]string,
	lat, lon: f64, // of a node
	bounds:   struct { minlat, minlon, maxlat, maxlon: f64 },
	geometry: []struct { lat, lon: f64 },
}

// Downloads with a query, unless we already have the answer.
osm_download :: proc(filter, path: string, area: terrain.Area) -> (elements: []Osm_Element, ok: bool) {
	if !os.exists(path) {
		query := fmt.tprintf("data=[out:json][timeout:60];%s(%v,%v,%v,%v);out tags geom;", filter, area.south, area.west, area.north, area.east)
		unfinished := fmt.tprintf("%s.unfinished", path)
		TRIES :: 6
		for try in 0..<TRIES {
			state, _, message, err := os.process_exec({command = {
				"curl", "--fail", "--silent", "--show-error", "--max-time", "60", "--user-agent", "terrain-generator/1.0",
				"--data-urlencode", query, "--output", unfinished, OVERPASS[try % len(OVERPASS)],
			}}, context.temp_allocator)
			if err == nil && state.exit_code == 0 { break }
			if try == TRIES - 1 || err != nil {
				fmt.eprintfln("cannot download from OpenStreetMap, as its servers are often busy. Try again later. %s %v", strings.trim_space(string(message)), err)
				return
			}
			fmt.println("  a server is busy, trying another...")
			time.sleep(5 * time.Second)
		}
		if os.rename(unfinished, path) != nil { return }
	}
	file, err := os.read_entire_file(path, context.allocator)
	if err != nil { return }
	answer: struct { elements: []Osm_Element, remark: string }
	if json.unmarshal(file, &answer) != nil || strings.contains(answer.remark, "error") {
		fmt.eprintfln("cannot read %s. If you delete it, it will be downloaded again.", path)
		return
	}
	return answer.elements, true
}

// A straight piece of runway. In degrees: longitude, latitude.
@(private="file")
Piece :: struct {
	ends:      [2][2]f64,
	displaced: [2]f64,
	ref:       string,
	width:     f64, // 0 if we don't know
	surface:   string,
	used:      bool,
}

// Everything here stays in memory until the program ends.
osm_airports :: proc(area: terrain.Area) -> (list: []airports.Airport, ok: bool) {
	if err := os.make_directory_all(OSM_CACHE); err != nil && err != .Exist { return }
	fmt.println("Getting airports...")
	name := fmt.tprintf("%v_%v_%v_%v", area.south, area.west, area.north, area.east)
	ways   := osm_download(`way["aeroway"="runway"]`,      fmt.tprintf(OSM_CACHE + "/runways_%s.json", name),  area) or_return
	places := osm_download(`nwr["aeroway"="aerodrome"]`,   fmt.tprintf(OSM_CACHE + "/airports_%s.json", name), area) or_return
	known  := our_airports() or_return // by others, to fill in what is missing

	pieces: [dynamic]Piece
	for way in ways {
		if way.tags["abandoned"] == "yes" || way.tags["sport"] == "model_aerodrome" { continue }
		if kind := way.tags["runway"]; kind == "blast_pad" || kind == "stopway" { continue }
		if piece, piece_ok := osm_piece(way); piece_ok { append(&pieces, piece) }
	}
	join_pieces(pieces[:])

	found: [dynamic]airports.Airport
	runways: [dynamic][dynamic]airports.Runway // of each
	owners: map[int]int // from `places` to `found`

	// The longest first, as other shapes on top of them are the same runway again.
	slice.sort_by(pieces[:], proc(a, b: Piece) -> bool { return piece_length(a) > piece_length(b) })
	for piece, i in pieces {
		length := piece_length(piece)
		if piece.used || length < SHORTEST_RUNWAY || length > airports.MAX_LENGTH { continue }
		middle := (piece.ends[0] + piece.ends[1]) / 2
		if middle.y < area.south || middle.y > area.north || middle.x < area.west || middle.x > area.east { continue }
		duplicate := false
		for other in pieces[:i] {
			duplicate ||= !other.used && piece_length(other) >= SHORTEST_RUNWAY && same_runway(other, piece)
		}
		if duplicate { continue }

		// The smallest airport around it, but rather one with an official code: there can be a heliport in the middle.
		owner, smallest := -1, math.inf_f64(1)
		for place, p in places {
			b := place.bounds
			if b == {} { b = {place.lat - 0.01, place.lon - 0.013, place.lat + 0.01, place.lon + 0.013} }
			MARGIN :: 0.003 // degrees
			if middle.y < b.minlat - MARGIN || middle.y > b.maxlat + MARGIN || middle.x < b.minlon - MARGIN || middle.x > b.maxlon + MARGIN { continue }
			size := (b.maxlat - b.minlat) * (b.maxlon - b.minlon)
			if place.tags["icao"] == "" { size += 1000 }
			if size < smallest { owner, smallest = p, size }
		}

		near := nearest_airport(known, middle)
		index, exists := -1, false
		if owner >= 0 { index, exists = owners[owner] }
		if !exists {
			airport: airports.Airport
			if owner >= 0 {
				tags := places[owner].tags
				airport.name = tags["name"]
				for key in ([]string{"icao", "ref", "local_ref"}) {
					if airport.code == "" { airport.code = tags[key] }
				}
			}
			if near != nil && (airport.code == "" || airport.code == near.code) {
				airport.code = near.code
				if airport.name == "" { airport.name = near.name }
			}
			// Two of these are the same airport if they have the same code.
			for f, k in found { if airport.code != "" && f.code == airport.code { index, exists = k, true } }
			if !exists {
				if airport.name == "" { airport.name = "Airfield" }
				airport.code, _ = strings.replace_all(airport.code, "\t", " ")
				airport.name, _ = strings.replace_all(airport.name, "\t", " ")
				airport.location = earth.location_degrees(middle.y, middle.x, 0)
				index = len(found)
				append(&found, airport)
				append(&runways, [dynamic]airports.Runway{})
			}
			if owner >= 0 { owners[owner] = index }
		}
		append(&runways[index], osm_runway(piece, near))
	}
	count := 0
	for &airport, i in found {
		airport.runways = runways[i][:]
		count += len(airport.runways)
	}
	fmt.printfln("%d airports with %d runways", len(found), count)
	return found[:], true
}

@(private="file")
osm_piece :: proc(way: Osm_Element) -> (piece: Piece, ok: bool) {
	n := len(way.geometry)
	if n < 2 { return }
	points := make([][2]f64, n, context.temp_allocator)
	for g, i in way.geometry { points[i] = {g.lon, g.lat} }

	piece.ref     = way.tags["ref"]
	if piece.ref == "" { piece.ref = way.tags["name"] }
	piece.surface = way.tags["surface"]
	piece.width   = leading_number(way.tags["width"])
	if piece.width < 5 || piece.width > 150 { piece.width = 0 }
	if points[0] != points[n - 1] {
		piece.ends = {points[0], points[n - 1]}
		if way.tags["runway"] == "displaced_threshold" { piece.displaced = piece_length(piece) }
		return piece, true
	}

	// Someone drew around it. Of all rectangles along one of the sides, the smallest one is the runway.
	scale := [2]f64{math.cos(math.to_radians(points[0].y)), 1} * 111_200
	best  := math.inf_f64(1)
	for i in 1..<n {
		side := (points[i] - points[i - 1]) * scale
		if linalg.length(side) < 1 { continue }
		along  := linalg.normalize(side)
		across := [2]f64{-along.y, along.x}
		low, high: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
		for p in points {
			q := (p - points[0]) * scale
			v := [2]f64{linalg.dot(q, along), linalg.dot(q, across)}
			low, high = linalg.min(low, v), linalg.max(high, v)
		}
		size := high - low
		if size.x * size.y >= best || size.x < size.y { continue }
		best   = size.x * size.y
		center := across * (low.y + high.y) / 2
		piece.ends  = {points[0] + (along * low.x + center) / scale, points[0] + (along * high.x + center) / scale}
		piece.width = clamp(size.y, 5, 150)
	}
	return piece, best < math.inf_f64(1)
}

@(private="file")
to_meters :: proc(from, to: [2]f64) -> [2]f64 {
	return (to - from) * [2]f64{math.cos(math.to_radians((from.y + to.y) / 2)), 1} * 111_200
}

@(private="file")
piece_length :: proc(p: Piece) -> f64 { return linalg.length(to_meters(p.ends[0], p.ends[1])) }

// Puts the pieces of a runway together: those that touch, and point in the same direction.
@(private="file")
join_pieces :: proc(pieces: []Piece) {
	again := true
	for again {
		again = false
		for &a, i in pieces {
			for &b in pieces[i + 1:] {
				if a.used || b.used { continue }
				pairs: for end_a in 0..<2 {
					for end_b in 0..<2 {
						if linalg.length(to_meters(a.ends[end_a], b.ends[end_b])) > 5 { continue }
						one := linalg.normalize0(to_meters(a.ends[1 - end_a], a.ends[end_a]))
						two := linalg.normalize0(to_meters(b.ends[end_b], b.ends[1 - end_b]))
						if linalg.dot(one, two) < math.cos(f64(math.to_radians(3.0))) { continue }

						// The displaced part of the end is all of a piece that is only that.
						displaced := b.displaced[1 - end_b]
						if a.displaced[0] > 0 && a.displaced[0] == a.displaced[1] && b.displaced == 0 {
							a.displaced[end_a] = 0
							a.ref, a.surface = b.ref, b.surface
						}
						a.ends[end_a]      = b.ends[1 - end_b]
						a.displaced[end_a] = displaced
						if a.ref == ""     { a.ref = b.ref }
						if a.surface == "" { a.surface = b.surface }
						a.width = max(a.width, b.width)
						b.used  = true
						again   = true
						break pairs
					}
				}
			}
		}
	}
}

// Is `b` drawn on top of `a`?
@(private="file")
same_runway :: proc(a, b: Piece) -> bool {
	along  := linalg.normalize0(to_meters(a.ends[0], a.ends[1]))
	middle := to_meters(a.ends[0], (b.ends[0] + b.ends[1]) / 2)
	far    := abs(middle.x * along.y - middle.y * along.x)
	at     := linalg.dot(middle, along)
	turned := abs(linalg.dot(along, linalg.normalize0(to_meters(b.ends[0], b.ends[1]))))
	return at > 0 && at < piece_length(a) && far < max(a.width, b.width, 20) / 2 && turned > math.cos(f64(math.to_radians(10.0)))
}

@(private="file")
osm_runway :: proc(piece: Piece, near: ^airports.Airport) -> (r: airports.Runway) {
	for end, i in piece.ends {
		r.ends[i].location  = earth.location_degrees(end.y, end.x, 0)
		r.ends[i].displaced = piece.displaced[i]
	}
	length    := airports.runway_length(r)
	direction := math.to_degrees(airports.heading(r, 0))
	for &end in r.ends { end.displaced = min(end.displaced, length * 0.4) }

	// The names, such as "06L/24R". Each belongs to the end where you start in that direction. That is a magnetic
	// one, which in most places is less than 20 degrees off.
	ref := strings.trim_prefix(piece.ref, "RWY ")
	separator := strings.index_any(ref, "/-")
	names: [2]string
	if separator > 0 { names = {strings.trim_space(ref[:separator]), strings.trim_space(ref[separator + 1:])} }
	first := leading_number(names[0])
	valid := first >= 1 && first <= 36 && len(names[0]) <= 3 && len(names[1]) <= 3
	if valid {
		if angle_between(first * 10, direction) > 90 { names = {names[1], names[0]} }
	}
	r.width   = piece.width
	surface  := piece.surface

	// Maybe the other list knows more.
	if near != nil {
		for other in near.runways {
			turned := math.to_degrees(airports.heading(other, 0))
			swap   := angle_between(turned, direction) > 90
			if min(angle_between(turned, direction), 180 - angle_between(turned, direction)) > 8 { continue }
			middle := earth.position(other.ends[0].location) / 2 + earth.position(other.ends[1].location) / 2
			place  := airports.to_runway(airports.shape_make(airports.Runway{ends = r.ends, width = 1}), middle)
			if abs(place.y) > 60 || place.x < 0 || place.x > length { continue }
			if r.width == 0  { r.width = other.width }
			if surface == "" { r.surface = other.surface }
			if surface == "" { surface = "known" }
			if !valid {
				names = {other.ends[1 if swap else 0].name, other.ends[0 if swap else 1].name}
				valid = true
			}
			break
		}
	}
	if !valid {
		number := int(math.round(direction / 10)) %% 36
		names = {fmt.aprintf("%02d", number if number > 0 else 36), fmt.aprintf("%02d", (number + 17) % 36 + 1)}
	}
	for &end, i in r.ends { end.name = names[i] }
	if leading_number(names[0]) > leading_number(names[1]) { r.ends = {r.ends[1], r.ends[0]} } // 06/24, not 24/06

	if r.width == 0 { r.width = 18 if length < 1000 else 30 if length < 1800 else 45 }
	if surface != "known" { r.surface = surface_from(surface, length) }
	return
}

@(private="file")
angle_between :: proc(a, b: f64) -> f64 { return abs(math.mod(a - b + 540 + 360, 360) - 180) }

// "45 m" is 45, and 0 if it doesn't start with a number.
leading_number :: proc(text: string) -> f64 {
	end := 0
	for end < len(text) && (text[end] >= '0' && text[end] <= '9' || text[end] == '.') { end += 1 }
	return strconv.parse_f64(text[:end]) or_else 0
}

// Both lists have many words for the same. Without any, most short runways are grass.
surface_from :: proc(text: string, length: f64) -> airports.Surface {
	has :: proc(text: string, words: ..string) -> bool {
		for word in words { if strings.contains(text, word) { return true } }
		return false
	}
	low := strings.to_lower(text, context.temp_allocator)
	switch {
	case has(low, "unpaved", "compacted", "dirt", "earth", "ground", "clay", "sand", "soil", "mud", "terre"): return .Dirt
	case has(low, "asp", "paved", "bit", "tar", "pem", "mac", "hard"):                                        return .Asphalt
	case has(low, "con", "cement"):                                                                            return .Concrete
	case has(low, "gravel", "grvl", "gvl", "gre", "stone", "coral", "lat"):                                    return .Gravel
	case has(low, "gras", "grs", "turf", "herb", "sod"):                                                       return .Grass
	}
	return .Asphalt if length > 1000 else .Grass
}

// Which tile keeps which airports. See terrain.Layer.
airports_by_tile :: proc(list: []airports.Airport, level: u8) -> map[terrain.Tile]string {
	texts: map[terrain.Tile]string
	for airport in list {
		tile, _ := terrain.tile_at(airport.location, level)
		b := strings.builder_make()
		strings.write_string(&b, texts[tile])
		airports.write(&b, airport)
		texts[tile] = strings.to_string(b)
	}
	return texts
}
