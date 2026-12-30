/*
Airports and runways. Shared by the game and the generator (generator/, `truenorth terrain`).

Text format, one record per line with tab-separated values. Records belong to the preceding airport or runway:

	A  code  name  latitude  longitude
	B  latitude  longitude  latitude  longitude  ...
	R  name  name of the other end  latitude  longitude  latitude  longitude  width  surface  displaced  displaced  [heights]
	L  kind  colors  along  across  along  across  count  candela  [angle]
	T  name  width  surface  way or lane  latitude  longitude  bend  junction  latitude  longitude  bend  junction  ...
	P  surface  latitude  longitude  latitude  longitude  ...
	H  latitude  longitude  latitude  longitude  ...
	S  name  latitude  longitude  bend  latitude  longitude  bend  ...
	Q  kind  latitude  longitude  heading  width
	V  latitude  longitude
	N  kind  code  name  frequency  latitude  longitude

A: airport, B: aerodrome boundary, R: runway, L: light row (see `Light_Row`), T: taxiway, P: apron, H: hole in the preceding apron, S: aircraft stand,
Q: holding position, V: windsock, N: radio beacon, independent of any airport. Coordinates are in degrees, and all other values in meters. Records other
than A and R, and runway heights, only exist in detailed terrain.
*/
package airports

import "../earth"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"

Airport :: struct {
	code:     string, // ICAO code such as LEBL, or a local identifier. Can be empty.
	name:     string,
	location: earth.Location, // the height is 0
	runways:  []Runway,
	areas:    [][]earth.Location, // aerodrome boundaries. Can be empty.
	taxiways: []Taxiway,
	aprons:   []Apron,
	stands:   []Stand,
	holds:    []Hold,
	windsocks: []earth.Location,
	size:     Airport_Size, // only known to the generator, for the style of the terminals. Not serialized.
}

Airport_Size :: enum u8 { Small, Medium, Large } // as in OurAirports. Large ones have scheduled flights of jets.

Runway :: struct {
	ends:    [2]Runway_End,
	width:   f64,
	surface: Surface,
	// Centerline elevations from end 0 to end 1, equally spaced. Empty without detailed terrain.
	heights: []f64,
	lights:  []Light_Row,
}

Runway_End :: struct {
	name:      string, // runway designator: magnetic heading in tens of degrees, 06L is about 60 degrees
	location:  earth.Location, // the height is 0
	displaced: f64, // m, displaced threshold: not available for landing
}

Surface :: enum u8 {
	Asphalt,
	Concrete,
	Grass,
	Gravel,
	Dirt,
}

MAX_LENGTH  :: 10_000 // m. The longest runway is 5.5 km.
MAX_HEIGHTS :: 1000

// The strings are views into `text`. Invalid lines are skipped, as the input is untrusted.
parse :: proc(text: string, allocator := context.allocator) -> []Airport {
	airports := make([dynamic]Airport, allocator)
	Parts :: struct { // state for the current airport
		runways:   [dynamic]Runway,
		areas:     [dynamic][]earth.Location,
		lights:    [dynamic]Light_Row, // of the current runway
		taxiways:  [dynamic]Taxiway,
		rings:     [dynamic]Ring, // of the aprons
		stands:    [dynamic]Stand,
		holds:     [dynamic]Hold,
		windsocks: [dynamic]earth.Location,
	}
	parts: Parts
	parts.runways.allocator   = context.temp_allocator
	parts.areas.allocator     = context.temp_allocator
	parts.lights.allocator    = context.temp_allocator
	parts.taxiways.allocator  = context.temp_allocator
	parts.rings.allocator     = context.temp_allocator
	parts.stands.allocator    = context.temp_allocator
	parts.holds.allocator     = context.temp_allocator
	parts.windsocks.allocator = context.temp_allocator
	finish_runway :: proc(p: ^Parts, allocator := context.allocator) {
		if len(p.runways) > 0 && len(p.lights) > 0 { p.runways[len(p.runways) - 1].lights = slice.clone(p.lights[:], allocator) }
		clear(&p.lights)
	}
	finish :: proc(airports: [dynamic]Airport, p: ^Parts, allocator := context.allocator) {
		finish_runway(p, allocator)
		if len(airports) == 0 { return }
		a := &airports[len(airports) - 1]
		a.runways   = clone_all(&p.runways, allocator)
		a.areas     = clone_all(&p.areas, allocator)
		a.taxiways  = clone_all(&p.taxiways, allocator)
		a.aprons    = aprons_from_rings(p.rings[:], allocator)
		a.stands    = clone_all(&p.stands, allocator)
		a.holds     = clone_all(&p.holds, allocator)
		a.windsocks = clone_all(&p.windsocks, allocator)
		clear(&p.rings)
	}

	text := text
	for line in strings.split_lines_iterator(&text) {
		rest := line
		kind := strings.split_iterator(&rest, "\t") or_continue
		switch kind {
		case "A":
			airport := parse_airport(&rest) or_continue
			finish(airports, &parts, allocator)
			append(&airports, airport)
		case "B":
			if len(airports) == 0 { continue }
			area := parse_area(rest, allocator) or_continue
			append(&parts.areas, area)
		case "R":
			runway := parse_runway(&rest, allocator) or_continue
			if len(airports) == 0 {
				delete(runway.heights, allocator)
				continue
			}
			finish_runway(&parts, allocator)
			append(&parts.runways, runway)
		case "L":
			row := parse_lights(&rest) or_continue
			if len(parts.runways) > 0 { append(&parts.lights, row) }
		case "T":
			if len(airports) == 0 { continue }
			taxiway := parse_taxiway(&rest, allocator) or_continue
			append(&parts.taxiways, taxiway)
		case "P":
			if len(airports) == 0 { continue }
			surface := parse_surface(&rest) or_continue
			points  := parse_area(rest, allocator) or_continue
			append(&parts.rings, Ring{surface, false, points})
		case "H":
			if len(parts.rings) == 0 { continue }
			points := parse_area(rest, allocator) or_continue
			append(&parts.rings, Ring{is_hole = true, points = points})
		case "S":
			if len(airports) == 0 { continue }
			stand := parse_stand(&rest, allocator) or_continue
			append(&parts.stands, stand)
		case "Q":
			hold := parse_hold(&rest) or_continue
			append(&parts.holds, hold)
		case "V":
			windsock := parse_location(&rest) or_continue
			append(&parts.windsocks, windsock)
		}
	}
	finish(airports, &parts, allocator)
	return airports[:]
}

// Frees the result of `parse`.
destroy :: proc(airports: []Airport, allocator := context.allocator) {
	for a in airports {
		for r in a.runways {
			delete(r.heights, allocator)
			delete(r.lights, allocator)
		}
		for area in a.areas { delete(area, allocator) }
		delete(a.runways, allocator)
		delete(a.areas, allocator)
		pavement_destroy(a, allocator)
		for s in a.stands { delete(s.lead, allocator) }
		delete(a.stands, allocator)
		delete(a.holds, allocator)
		delete(a.windsocks, allocator)
	}
	delete(airports, allocator)
}

@(private)
parse_airport :: proc(rest: ^string) -> (a: Airport, ok: bool) {
	a.code     = strings.split_iterator(rest, "\t") or_return
	a.name     = strings.split_iterator(rest, "\t") or_return
	a.location = parse_location(rest) or_return
	return a, true
}

@(private)
parse_runway :: proc(rest: ^string, allocator := context.allocator) -> (r: Runway, ok: bool) {
	for &end in r.ends { end.name = strings.split_iterator(rest, "\t") or_return }
	for &end in r.ends { end.location = parse_location(rest) or_return }
	r.width = parse_number(rest) or_return
	surface := parse_number(rest) or_return
	for &end in r.ends { end.displaced = parse_number(rest) or_return }

	length := runway_length(r)
	if !(length >= 1 && length <= MAX_LENGTH && r.width >= 1 && r.width <= 500) { return }
	if !(surface >= 0 && surface <= f64(max(Surface))) { return }
	r.surface = Surface(surface)
	for end in r.ends { if !(end.displaced >= 0 && end.displaced < length) { return } }

	heights := strings.split_iterator(rest, "\t") or_else ""
	if heights == "" { return r, true }
	count := strings.count(heights, " ") + 1
	if count < 2 || count > MAX_HEIGHTS { return }
	r.heights = make([]f64, count, allocator)
	for &h in r.heights {
		h, ok = strconv.parse_f64(strings.split_iterator(&heights, " ") or_else "")
		if !ok || !(abs(h) < 10_000) {
			delete(r.heights, allocator)
			return {}, false
		}
	}
	return r, true
}

@(private)
parse_area :: proc(rest: string, allocator := context.allocator) -> (area: []earth.Location, ok: bool) {
	rest  := rest
	count := (strings.count(rest, "\t") + 1) / 2
	if count < 3 || count > 100_000 { return }
	area = make([]earth.Location, count, allocator)
	for &corner in area {
		corner, ok = parse_location(&rest)
		if !ok {
			delete(area, allocator)
			return nil, false
		}
	}
	return area, true
}

@(private)
parse_number :: proc(rest: ^string) -> (value: f64, ok: bool) {
	return strconv.parse_f64(strings.split_iterator(rest, "\t") or_return)
}

@(private)
parse_location :: proc(rest: ^string) -> (location: earth.Location, ok: bool) {
	latitude  := parse_number(rest) or_return
	longitude := parse_number(rest) or_return
	if !(abs(latitude) <= 90 && abs(longitude) <= 180) { return }
	return earth.location_degrees(latitude, longitude, 0), true
}

// 6 decimals correspond to 11 cm, and 7 to 1 cm.
@(private)
degrees :: proc(b: ^strings.Builder, l: earth.Location) {
	fmt.sbprintf(b, "\t%.6f\t%.6f", math.to_degrees(l.latitude), math.to_degrees(l.longitude))
}

// 1 cm precision, to avoid visible kinks between arcs.
@(private)
degrees_exact :: proc(b: ^strings.Builder, l: earth.Location) {
	fmt.sbprintf(b, "\t%.7f\t%.7f", math.to_degrees(l.latitude), math.to_degrees(l.longitude))
}

write :: proc(b: ^strings.Builder, airport: Airport) {
	fmt.sbprintf(b, "A\t%s\t%s", airport.code, airport.name)
	degrees(b, airport.location)
	strings.write_byte(b, '\n')
	for area in airport.areas {
		strings.write_byte(b, 'B')
		for corner in area { degrees(b, corner) }
		strings.write_byte(b, '\n')
	}
	for r in airport.runways {
		fmt.sbprintf(b, "R\t%s\t%s", r.ends[0].name, r.ends[1].name)
		degrees(b, r.ends[0].location)
		degrees(b, r.ends[1].location)
		fmt.sbprintf(b, "\t%.0f\t%d\t%.0f\t%.0f", r.width, int(r.surface), r.ends[0].displaced, r.ends[1].displaced)
		for h, i in r.heights { fmt.sbprintf(b, "%s%.2f", "\t" if i == 0 else " ", h) }
		strings.write_byte(b, '\n')
		for row in r.lights { write_lights(b, row) }
	}
	write_pavement(b, airport)
	write_stands(b, airport)
}

// ---- Geometry

runway_length :: proc(r: Runway) -> f64 {
	return linalg.distance(earth.position(r.ends[0].location), earth.position(r.ends[1].location))
}

/*
Precomputed runway frame in world space. A position on it has the coordinates `along`, in meters from end 0, and `across`, in meters to the right of
the centerline in that direction.
*/
Shape :: struct {
	start:         [3]f64, // end 0, at sea level
	along, across: [3]f64, // unit vectors
	length:        f64,
	half_width:    f64,
	heights:       []f64,
}

/*
Terrain below a runway is lowered by this offset, to prevent intersection. A graded shoulder connects the runway to the terrain.
*/
ABOVE_TERRAIN :: 0.3 // m
SLOPE_WIDTH   :: 12.0 // m. Taxiways cross it, which limits the gradient.
SLOPE_DROP    :: 0.6 // m, at the outer edge of the shoulder

shape_make :: proc(r: Runway) -> (s: Shape) {
	s.start = earth.position(r.ends[0].location)
	end    := earth.position(r.ends[1].location)
	s.length     = linalg.distance(s.start, end)
	s.along      = (end - s.start) / s.length
	s.across     = linalg.normalize(linalg.cross(s.along, earth.axes((s.start + end) / 2).up))
	s.half_width = r.width / 2
	s.heights    = r.heights
	return
}

// `x` is along, and `y` across. Independent of height.
to_runway :: proc(s: Shape, position: [3]f64) -> [2]f64 {
	from := position - s.start
	return {linalg.dot(from, s.along), linalg.dot(from, s.across)}
}

// Surface position for the coordinates along and across, at sea level.
from_runway :: proc(s: Shape, place: [2]f64) -> earth.Location {
	location := earth.location(s.start + s.along * place.x + s.across * place.y)
	location.height = 0
	return location
}

// Distance to the edge, 0 on the runway.
distance_outside :: proc(s: Shape, place: [2]f64) -> f64 {
	return linalg.length([2]f64{max(-place.x, place.x - s.length, 0), max(abs(place.y) - s.half_width, 0)})
}

// Centerline elevation, extrapolated linearly beyond the ends.
height_along :: proc(s: Shape, along: f64) -> f64 {
	last := len(s.heights) - 1
	x    := clamp(along, -100, s.length + 100) / s.length * f64(last)
	i    := clamp(int(x), 0, last - 1)
	return math.lerp(s.heights[i], s.heights[i + 1], x - f64(i))
}

// Height of the runway or its shoulder. Not ok outside of both, or without elevation data.
surface_height :: proc(s: Shape, position: [3]f64) -> (height: f64, outside: f64, ok: bool) {
	if len(s.heights) < 2 { return }
	place  := to_runway(s, position)
	outside = distance_outside(s, place)
	if outside > SLOPE_WIDTH { return }
	return height_along(s, place.x) - outside / SLOPE_WIDTH * SLOPE_DROP, outside, true
}

// Whether two runways overlap, by the separating axis theorem.
overlap :: proc(a, b: Shape) -> bool {
	middle_a, middle_b := a.start + a.along * a.length / 2, b.start + b.along * b.length / 2
	if linalg.distance(middle_a, middle_b) > (a.length + b.length) / 2 + a.half_width + b.half_width { return false }
	for side in ([4][3]f64{a.along, a.across, b.along, b.across}) {
		reach :: proc(s: Shape, side: [3]f64) -> f64 {
			return abs(linalg.dot(s.along, side)) * s.length / 2 + abs(linalg.dot(s.across, side)) * s.half_width
		}
		if abs(linalg.dot(middle_a - middle_b, side)) > reach(a, side) + reach(b, side) { return false }
	}
	return true
}

// True heading in radians, for takeoff from this end.
heading :: proc(r: Runway, end: int) -> f64 {
	from, to := earth.position(r.ends[end].location), earth.position(r.ends[1 - end].location)
	return math.mod(earth.heading(earth.axes(from), to - from) + math.TAU, math.TAU)
}

// ---- Search

// Case folding and removal of diacritics, for keyboard-independent search.
simplify :: proc(text: string, allocator := context.allocator) -> string {
	return strings.to_lower(plain(text, context.temp_allocator), allocator)
}

// Reduces to ASCII, for fonts with limited glyph coverage.
plain :: proc(text: string, allocator := context.allocator) -> string {
	latin := "aaaaaaaceeeeiiiidnooooo*ouuuuypsaaaaaaaceeeeiiiidnooooo/ouuuuypy" // U+00C0 to U+00FF
	// Likewise for U+0100 to U+017F.
	more := "aaaaaaccccccccddddeeeeeeeeeegggggggghhhhiiiiiiiiiiiijjkkkllllllllllnnnnnnnnnoooooooorrrrrrssssssssttttttuuuuuuuuuuuuwwyyyzzzzzzs"
	// Base letter, preserving the case.
	write_like :: proc(b: ^strings.Builder, c: rune, letter: u8) {
		strings.write_byte(b, letter - 32 if unicode.is_upper(c) && letter >= 'a' else letter)
	}
	b := strings.builder_make(0, len(text), allocator)
	for c in text {
		switch c {
		case 0..<0x80:            strings.write_rune(&b, c)
		case 0xC0..=0xFF:         write_like(&b, c, latin[c - 0xC0])
		case 0x100..=0x17F:       write_like(&b, c, more[c - 0x100])
		case '\u2018', '\u2019':  strings.write_byte(&b, '\'')
		case '\u2013', '\u2014':  strings.write_byte(&b, '-')
		}
	}
	return strings.to_string(b)
}
