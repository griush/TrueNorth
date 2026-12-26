package airports

import "../earth"
import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

/*
Where planes roll and park. Taxiways are curves with a width, made of arcs as in package roads, because the yellow lines on them need a direction.
Aprons, which are the large areas in front of terminals, are outlines.
*/
Taxiway :: struct {
	name:    string, // the letter on its signs, such as A or N3. Can be empty.
	width:   f64,    // 0 if an outline already has its pavement, so that this is only the line on it
	surface: Surface,
	is_lane: bool,   // goes along parking places, so planes are slow there
	points:  []Taxiway_Point,
}

Taxiway_Point :: struct {
	location: earth.Location, // the height is 0
	bend:     f64,            // of the arc that starts here, as in roads.Knot
	junction: bool,           // others start, end or cross here
}

Apron :: struct {
	surface: Surface,
	rings:   [][]earth.Location, // the outline, and then its holes
}

MAX_TAXIWAY_WIDTH :: 63.0 // m, what fits in terrain.Road_Kind

@(private)
Ring :: struct {
	surface: Surface,
	is_hole: bool, // in the last one that isn't
	points:  []earth.Location,
}

@(private)
parse_surface :: proc(rest: ^string) -> (surface: Surface, ok: bool) {
	number := parse_number(rest) or_return
	if !(number >= 0 && number <= f64(max(Surface))) { return }
	return Surface(number), true
}

@(private)
parse_taxiway :: proc(rest: ^string, allocator := context.allocator) -> (t: Taxiway, ok: bool) {
	t.name    = strings.split_iterator(rest, "\t") or_return
	t.width   = parse_number(rest) or_return
	t.surface = parse_surface(rest) or_return
	t.is_lane = (strings.split_iterator(rest, "\t") or_return) == "lane"
	if !(t.width >= 0 && t.width <= MAX_TAXIWAY_WIDTH) { return }
	VALUES :: 4
	count := (strings.count(rest^, "\t") + 1) / VALUES
	if count < 2 || count > 10_000 { return }
	points := make([]Taxiway_Point, count, allocator)
	defer if !ok { delete(points, allocator) }
	for &p in points {
		p.location = parse_location(rest) or_return
		p.bend     = parse_number(rest) or_return
		p.junction = (strconv.parse_int(strings.split_iterator(rest, "\t") or_return) or_return) != 0
		if !(abs(p.bend) <= 1) { return }
	}
	t.points = points
	return t, true
}

// Puts holes together with their outlines.
@(private)
aprons_from_rings :: proc(rings: []Ring, allocator := context.allocator) -> []Apron {
	aprons := make([dynamic]Apron, allocator)
	for first := 0; first < len(rings); {
		last := first + 1
		for last < len(rings) && rings[last].is_hole { last += 1 }
		all := make([][]earth.Location, last - first, allocator)
		for &ring, i in all { ring = rings[first + i].points }
		append(&aprons, Apron{rings[first].surface, all})
		first = last
	}
	return aprons[:]
}

@(private)
write_pavement :: proc(b: ^strings.Builder, airport: Airport) {
	// 1 cm, or lines would have visible corners where two arcs meet.
	exact :: proc(b: ^strings.Builder, l: earth.Location) {
		fmt.sbprintf(b, "\t%.7f\t%.7f", math.to_degrees(l.latitude), math.to_degrees(l.longitude))
	}
	for t in airport.taxiways {
		fmt.sbprintf(b, "T\t%s\t%.2f\t%d\t%s", t.name, t.width, int(t.surface), "lane" if t.is_lane else "way")
		for p in t.points {
			exact(b, p.location)
			if p.bend == 0 { strings.write_string(b, "\t0") } else { fmt.sbprintf(b, "\t%.5f", p.bend) }
			strings.write_string(b, "\t1" if p.junction else "\t0")
		}
		strings.write_byte(b, '\n')
	}
	for apron in airport.aprons {
		for ring, i in apron.rings {
			if i == 0 { fmt.sbprintf(b, "P\t%d", int(apron.surface)) } else { strings.write_byte(b, 'H') }
			for corner in ring { exact(b, corner) }
			strings.write_byte(b, '\n')
		}
	}
}

@(private)
pavement_destroy :: proc(airport: Airport, allocator := context.allocator) {
	for t in airport.taxiways { delete(t.points, allocator) }
	for apron in airport.aprons {
		for ring in apron.rings { delete(ring, allocator) }
		delete(apron.rings, allocator)
	}
	delete(airport.taxiways, allocator)
	delete(airport.aprons, allocator)
}

// What most taxiways of an airport are like, if the map doesn't say how wide they are: it depends on the planes that fit on its runways.
usual_taxiway_width :: proc(airport: Airport) -> f64 {
	widest := 0.0
	for r in airport.runways { widest = max(widest, r.width) }
	return 23 if widest >= 45 else 18 if widest >= 40 else 15 if widest >= 30 else 10.5 if widest >= 20 else 7.5
}

@(private)
clone_all :: proc(list: ^[dynamic]$T, allocator := context.allocator) -> []T {
	defer clear(list)
	return slice.clone(list[:], allocator)
}
