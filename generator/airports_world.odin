package generator

import "../airports"
import "../earth"
import "core:encoding/csv"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strconv"
import "core:strings"

/*
Global airport list from ourairports.com (public domain). Less complete for small airfields than OpenStreetMap, but much smaller. Used as the list of
start positions.
*/
OUR_AIRPORTS   :: "https://davidmegginson.github.io/ourairports-data"
AIRPORTS_CACHE :: "ourairports"

generate_world_airports :: proc() -> (ok: bool) {
	path := essential("earth/airports.txt")
	list := our_airports() or_return
	b := strings.builder_make()
	runways := 0
	for airport in list {
		runways += len(airport.runways)
		airports.write(&b, airport)
	}
	if err := os.write_entire_file(path, strings.to_string(b)); err != nil {
		fmt.eprintfln("cannot write %s: %v", path, err)
		return
	}
	fmt.printfln("%s: %d airports with %d runways, %.1f MB", path, len(list), runways, f64(strings.builder_len(b)) / 1e6)
	return true
}

// Active airports with runways whose end coordinates are known. Persists until the process exits. Lit runways optionally get the standard light
// layout.
our_airports :: proc(with_lights := false) -> (list: []airports.Airport, ok: bool) {
	places, place_columns   := read_table("airports.csv") or_return
	runways, runway_columns := read_table("runways.csv") or_return
	FEET :: 0.3048 // m

	by_code: map[string][dynamic]airports.Runway
	for row in runways {
		get :: proc(row: []string, columns: map[string]int, name: string) -> string {
			i, exists := columns[name]
			return strings.trim_space(row[i]) if exists && i < len(row) else ""
		}
		if get(row, runway_columns, "closed") == "1" { continue }
		r: airports.Runway
		complete := true
		for &end, i in r.ends {
			side := "le" if i == 0 else "he" // column prefixes: low end and high end, such as 06 and 24
			latitude,  latitude_ok  := strconv.parse_f64(get(row, runway_columns, fmt.tprintf("%s_latitude_deg", side)))
			longitude, longitude_ok := strconv.parse_f64(get(row, runway_columns, fmt.tprintf("%s_longitude_deg", side)))
			complete &&= latitude_ok && longitude_ok && abs(latitude) <= 90 && abs(longitude) <= 180
			end.location  = earth.location_degrees(latitude, longitude, 0)
			end.name      = get(row, runway_columns, fmt.tprintf("%s_ident", side))
			end.displaced = leading_number(get(row, runway_columns, fmt.tprintf("%s_displaced_threshold_ft", side))) * FEET
		}
		if !complete { continue }
		length := airports.runway_length(r)
		if length < 100 || length > airports.MAX_LENGTH { continue }
		surface := get(row, runway_columns, "surface")
		if strings.has_prefix(strings.to_lower(surface, context.temp_allocator), "wat") { continue }
		for &end in r.ends { if end.displaced > length * 0.4 { end.displaced = 0 } }
		r.surface = surface_from(surface, length)
		r.width   = leading_number(get(row, runway_columns, "width_ft")) * FEET
		if r.width < 5 || r.width > 150 { r.width = usual_width(length) }

		if with_lights && get(row, runway_columns, "lighted") == "1" {
			rows: [dynamic]airports.Light_Row
			airports.lights_edges(r, &rows)
			r.lights = rows[:]
		}

		code := get(row, runway_columns, "airport_ident")
		if code not_in by_code { by_code[code] = {} }
		append(&by_code[code], r)
	}

	found: [dynamic]airports.Airport
	for row in places {
		code := row[place_columns["ident"]]
		own  := by_code[code] or_continue
		switch row[place_columns["type"]] {
		case "closed", "heliport", "seaplane_base", "balloonport": continue
		}
		latitude  := strconv.parse_f64(row[place_columns["latitude_deg"]])  or_continue
		longitude := strconv.parse_f64(row[place_columns["longitude_deg"]]) or_continue
		name, _ := strings.replace_all(strings.trim_space(row[place_columns["name"]]), "\t", " ")
		size := airports.Airport_Size.Small
		switch row[place_columns["type"]] {
		case "medium_airport": size = .Medium
		case "large_airport":  size = .Large
		}
		append(&found, airports.Airport{size = size, code = code, name = name, location = earth.location_degrees(latitude, longitude, 0), runways = own[:]})
	}
	return found[:], len(found) > 0
}

// CSV rows without the header, and the column index by name.
@(private="file")
read_table :: proc(name: string) -> (rows: [][]string, columns: map[string]int, ok: bool) {
	path := cached(fmt.tprintf(AIRPORTS_CACHE + "/%s", name))
	download(fmt.tprintf(OUR_AIRPORTS + "/%s", name), path) or_return
	file, file_err := os.read_entire_file(path, context.allocator)
	if file_err != nil { return }
	all, csv_err := csv.read_all_from_string(string(file))
	if csv_err != nil || len(all) < 2 {
		fmt.eprintfln("cannot read %s: %v", path, csv_err)
		return
	}
	for column, i in all[0] { columns[column] = i }
	for column in ([]string{"ident", "type", "name", "latitude_deg", "longitude_deg"} if name == "airports.csv" else {"airport_ident", "le_latitude_deg"}) {
		if column not_in columns { return }
	}
	return all[1:], columns, true
}

// Default runway width for a given length, in meters.
usual_width :: proc(length: f64) -> f64 { return 18 if length < 1000 else 30 if length < 1800 else 45 }

// The nearest airport within 3 km, or nil. In degrees: longitude, latitude.
nearest_airport :: proc(list: []airports.Airport, place: [2]f64) -> (nearest: ^airports.Airport) {
	closest := 3000.0
	here    := earth.position(earth.location_degrees(place.y, place.x, 0))
	for &airport in list {
		if abs(math.to_degrees(airport.location.latitude) - place.y) > 0.05 { continue }
		if d := linalg.distance(here, earth.position(airport.location)); d < closest { nearest, closest = &airport, d }
	}
	return
}
