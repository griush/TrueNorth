package terrain_tool

import "../../airports"
import "../../buildings"
import "../../earth"
import "../../roads"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

/*
Where planes park and wait, and windsocks. Large airports have most of this on the map. For the others:

	- holding positions go on every taxiway that reaches a runway, as far from it as the ICAO wants
	- if there are no stands at all, small planes park in rows along the edges of the aprons
	- one windsock next to the start of the longest runway
*/
Airport_Marks :: struct {
	leads:  []Lead,
	points: []Osm_Point(Mark),
}

// The yellow line that leads a plane from the taxiway to where it parks.
Lead :: struct {
	id:     i64,
	name:   string, // of the stand, such as 215
	points: []buildings.Point, // on the map
}

Mark :: struct {
	type: enum { Stand, Hold, Windsock },
	name: string,
	hold: enum { Unknown, Runway, Ils, Intermediate },
}

airport_marks_load :: proc(files: []Osm_File) -> (marks: Airport_Marks, ok: bool) {
	leads:  [dynamic]Lead
	points: [dynamic]Osm_Point(Mark)
	for &file in files {
		ways := osm_ways(&file, Mark, mark_tags) or_return
		ids: [dynamic]i64
		for way in ways { append(&ids, ..way.nodes) }
		slice.sort(ids[:])
		numbers := slice.unique(ids[:])
		places  := make([][2]f64, len(numbers))
		for &p in places { p = math.nan_f64() }
		osm_nodes(file, numbers, places) or_return
		next: for way in ways {
			on_map := make([]buildings.Point, len(way.nodes))
			for &p, i in on_map {
				n, _ := slice.binary_search(numbers, way.nodes[i])
				if math.is_nan(places[n].x) { continue next }
				p = to_map(places[n])
			}
			switch way.info.type {
			case .Stand: append(&leads, Lead{way.id, way.info.name, on_map})
			case .Hold: // drawn as the line across the taxiway
				first, _ := slice.binary_search(numbers, way.nodes[0])
				last, _  := slice.binary_search(numbers, way.nodes[len(way.nodes) - 1])
				append(&points, Osm_Point(Mark){-way.id, (places[first] + places[last]) / 2, way.info})
			case .Windsock:
			}
		}
		some := osm_points(&file, Mark, mark_tags) or_return
		append(&points, ..some)
	}
	slice.sort_by(leads[:], proc(a, b: Lead) -> bool { return a.id < b.id })
	slice.sort_by(points[:], proc(a, b: Osm_Point(Mark)) -> bool { return a.id < b.id })
	marks.leads  = slice.unique_proc(leads[:], proc(a, b: Lead) -> bool { return a.id == b.id })
	marks.points = slice.unique_proc(points[:], proc(a, b: Osm_Point(Mark)) -> bool { return a.id == b.id })
	return marks, true
}

@(private="file")
mark_tags :: proc(tags: []Osm_Tag) -> (mark: Mark, wanted: bool) {
	name: string
	for tag in tags {
		switch tag.key {
		case "aeroway":
			switch tag.value {
			case "parking_position": mark.type = .Stand
			case "holding_position": mark.type = .Hold
			case "windsock":         mark.type = .Windsock
			case:                    return
			}
			wanted = true
		case "ref": name = tag.value
		case "holding_position:type":
			switch tag.value {
			case "runway":       mark.hold = .Runway
			case "ILS", "ils":   mark.hold = .Ils
			case "intermediate": mark.hold = .Intermediate
			}
		}
	}
	if wanted {
		clean, _ := strings.replace_all(name, "\t", " ", context.temp_allocator)
		mark.name = strings.clone(clean)
	}
	return
}

// A short piece of a taxiway, as those are easy to calculate with.
@(private="file")
Piece :: struct {
	from, to: [2]f64, // on the map
	width:    f64,    // m
}

@(private="file") Pieces :: struct {
	all:   []Piece,
	lines: [][2]int, // the first one of each taxiway, and the one after its last
}

@(private="file")
pieces_make :: proc(airport: airports.Airport) -> (p: Pieces) {
	LONGEST :: 4.0 // m
	all:   [dynamic]Piece
	lines: [dynamic][2]int
	for t in airport.taxiways {
		first := len(all)
		width := t.width if t.width > 0 else airports.usual_taxiway_width(airport)
		for q, i in t.points[:len(t.points) - 1] {
			arc   := roads.Arc{location_on_map(q.location), location_on_map(t.points[i + 1].location), q.bend}
			count := max(int(math.ceil(roads.arc_length(arc) / map_scale(arc.from) / LONGEST)), 1)
			from  := arc.from
			for j in 1..=count {
				to := roads.arc_point(arc, f64(j) / f64(count))
				if to != from { append(&all, Piece{from, to, width}) }
				from = to
			}
		}
		append(&lines, [2]int{first, len(all)})
	}
	return {all[:], lines[:]}
}

@(private="file")
closest_on :: proc(from, to, at: [2]f64) -> [2]f64 {
	step := to - from
	return from + step * clamp(linalg.dot(at - from, step) / max(linalg.dot(step, step), 1e-12), 0, 1)
}

// `away` is in meters, from the line in its middle.
@(private="file")
closest_piece :: proc(p: Pieces, at: [2]f64, scale: f64) -> (piece: Piece, place: [2]f64, away: f64) {
	away = math.inf_f64(1)
	for q in p.all {
		here := closest_on(q.from, q.to, at)
		if d := linalg.distance(here, at) / scale; d < away { piece, place, away = q, here, d }
	}
	return
}

@(private="file")
ring_distance :: proc(ring: []buildings.Point, at: [2]f64, scale: f64) -> (away: f64) {
	away = math.inf_f64(1)
	for p, i in ring { away = min(away, linalg.distance(closest_on(p, ring[(i + 1) % len(ring)], at), at) / scale) }
	return
}

@(private="file")
heading_of :: proc(direction: [2]f64) -> f64 { return math.mod(math.atan2(direction.x, direction.y) + math.TAU, math.TAU) }

// m from its edge, for a place on the map.
@(private="file")
from_runway :: proc(shape: airports.Shape, at: [2]f64) -> f64 {
	return airports.distance_outside(shape, airports.to_runway(shape, earth.position(from_map(at))))
}

airports_add_marks :: proc(list: []airports.Airport, areas: []Airport_Area, marks: Airport_Marks, outlines: []Outline) {
	leads  := make([][dynamic]Lead, len(list))
	points := make([][dynamic]Osm_Point(Mark), len(list))
	for l in marks.leads { if owner := airport_of(list, areas, l.points[0]); owner >= 0 { append(&leads[owner], l) } }
	for p in marks.points { if owner := airport_of(list, areas, to_map(p.place)); owner >= 0 { append(&points[owner], p) } }

	drawn, added: struct { stands, holds, windsocks: int }
	for &airport, number in list {
		pieces := pieces_make(airport)
		scale  := map_scale(location_on_map(airport.location))
		shapes := make([]airports.Shape, len(airport.runways))
		for &s, i in shapes { s = airports.shape_make(airport.runways[i]) }

		stands:    [dynamic]airports.Stand
		holds:     [dynamic]airports.Hold
		windsocks: [dynamic]earth.Location
		for l in leads[number] { if stand, ok := stand_from_lead(l, pieces, scale); ok { append(&stands, stand) } }
		for p in points[number] {
			at := to_map(p.place)
			switch p.info.type {
			case .Stand:    if stand, ok := stand_from_point(p.info.name, at, airport, stands[:], pieces, scale); ok { append(&stands, stand) }
			case .Hold:     if hold, ok := hold_from_point(p.info, at, shapes, pieces, scale); ok { append(&holds, hold) }
			case .Windsock: append(&windsocks, from_map(at))
			}
		}
		drawn.stands += len(stands); drawn.holds += len(holds); drawn.windsocks += len(windsocks)

		before := [3]int{len(stands), len(holds), len(windsocks)}
		for shape in shapes { holds_for_runway(shape, pieces, scale, &holds) }
		if len(stands) == 0 { stands_along_aprons(airport, pieces, outlines, scale, &stands) }
		if len(windsocks) == 0 { if at, ok := usual_windsock(airport, shapes, pieces, scale); ok { append(&windsocks, at) } }
		added.stands += len(stands) - before[0]; added.holds += len(holds) - before[1]; added.windsocks += len(windsocks) - before[2]
		airport.stands, airport.holds, airport.windsocks = stands[:], holds[:], windsocks[:]
	}
	fmt.printfln("%d stands, %d holding positions and %d windsocks are on the map, and we added %d, %d and %d",
		drawn.stands, drawn.holds, drawn.windsocks, added.stands, added.holds, added.windsocks)
}

@(private="file")
stand_from_lead :: proc(l: Lead, pieces: Pieces, scale: f64) -> (stand: airports.Stand, ok: bool) {
	points := make([]roads.Point, len(l.points))
	length := 0.0
	for p, i in l.points {
		points[i].at = p
		if i > 0 { length += linalg.distance(p, l.points[i - 1]) / scale }
	}
	if length < 3 || length > 500 { return }
	// People draw them in both directions, but planes always come from the taxiway. If both ends are at one, they also leave forwards.
	_, _, first := closest_piece(pieces, points[0].at, scale)
	_, _, last  := closest_piece(pieces, points[len(points) - 1].at, scale)
	if first > last + 3 { slice.reverse(points) }
	stand.name = l.name
	knots := roads.fit(points, 0.2, scale)
	if len(knots) < 2 || len(knots) > airports.MOST_POINTS { return }
	stand.lead = make([]airports.Lead_Point, len(knots))
	for &p, i in stand.lead { p = {from_map(knots[i].at), knots[i].bend if i < len(knots) - 1 else 0} }
	return stand, true
}

@(private="file")
straight_stand :: proc(name: string, from, to: [2]f64) -> airports.Stand {
	lead := make([]airports.Lead_Point, 2)
	lead[0].location, lead[1].location = from_map(from), from_map(to)
	return {name, lead}
}

@(private="file") SHORT_LEAD :: 6.0 // m, for small planes

// Some maps only have the place, and not from where planes come.
@(private="file")
stand_from_point :: proc(name: string, at: [2]f64, airport: airports.Airport, known: []airports.Stand, pieces: Pieces, scale: f64) -> (stand: airports.Stand, ok: bool) {
	for s in known {
		away := linalg.distance(location_on_map(s.lead[len(s.lead) - 1].location), at) / scale
		if away < 5 || away < 80 && name != "" && s.name == name { return }
	}
	_, place, away := closest_piece(pieces, at, scale)
	if away < 1 || away > 150 { return }
	in_ := (at - place) / linalg.distance(at, place) // from the taxiway
	// Airliners stop in front of the terminal. Small planes are pushed back, so that they can leave on their own.
	if airports.usual_taxiway_width(airport) >= 18 && away > 20 { return straight_stand(name, place, at), true }
	return straight_stand(name, at + in_ * SHORT_LEAD * scale, at), true
}

@(private="file")
hold_from_point :: proc(mark: Mark, at: [2]f64, shapes: []airports.Shape, pieces: Pieces, scale: f64) -> (hold: airports.Hold, ok: bool) {
	piece, place, away := closest_piece(pieces, at, scale)
	if away > 15 { return }
	along := linalg.normalize(piece.to - piece.from)
	nearest, closest := math.inf_f64(1), -1
	for s, i in shapes { if d := from_runway(s, place); d < nearest { nearest, closest = d, i } }
	switch mark.hold {
	case .Runway:       hold.kind = .Runway
	case .Ils:          hold.kind = .Ils
	case .Intermediate: hold.kind = .Intermediate
	case .Unknown:      hold.kind = .Runway if nearest < 120 else .Intermediate
	}
	if hold.kind != .Intermediate && closest >= 0 {
		STEP :: 5.0 // m
		if from_runway(shapes[closest], place + along * STEP * scale) > from_runway(shapes[closest], place - along * STEP * scale) { along = -along }
	}
	hold.location = from_map(place)
	hold.heading  = heading_of(along)
	hold.width    = piece.width
	return hold, true
}

// On every taxiway that touches the runway and has none.
@(private="file")
holds_for_runway :: proc(shape: airports.Shape, pieces: Pieces, scale: f64, holds: ^[dynamic]airports.Hold) {
	// From the center line. Larger planes have longer wings, and are faster when they miss the runway.
	distance := 90.0 if shape.length >= 1800 else 75 if shape.length >= 1200 else 40 if shape.length >= 800 else 30
	distance  = max(distance - shape.half_width, 12) // from the edge
	for line in pieces.lines {
		some := pieces.all[line[0]:line[1]]
		touches := make([]f64, len(some) + 1, context.temp_allocator)
		for &d, i in touches { d = from_runway(shape, some[i].from if i < len(some) else some[len(some) - 1].to) }
		for direction in ([2]int{1, -1}) {
			i := 0 if direction > 0 else len(some)
			on := false
			walk: for ; i >= 0 && i <= len(some); i += direction {
				if touches[i] < 2 { on = true; continue }
				if !on { continue }
				last := i + direction < 0 || i + direction > len(some)
				if touches[i] < distance && !last { continue }
				on = false
				// If it ends sooner, it's at another taxiway. Planes that wait here must leave that one free.
				at := i
				if touches[i] < distance {
					for left := some[0].width / 2 + 5; left > 0 && touches[at] > 8; {
						piece := some[at - 1 if direction > 0 else at]
						left  -= linalg.distance(piece.from, piece.to) / scale
						at    -= direction
					}
				}
				if touches[at] <= 8 { continue }
				piece := some[at - 1 if direction > 0 else at]
				place := piece.to if direction > 0 else piece.from
				along := linalg.normalize(piece.from - piece.to) * f64(direction) // to the runway
				for h in holds {
					away := linalg.distance(location_on_map(h.location), place) / scale
					if away < 25 || h.kind != .Intermediate && away < 120 && from_runway(shape, location_on_map(h.location)) < distance + 80 { continue walk }
				}
				append(holds, airports.Hold{.Runway, from_map(place), heading_of(along), piece.width})
			}
		}
	}
}

@(private="file")
stands_along_aprons :: proc(airport: airports.Airport, pieces: Pieces, outlines: []Outline, scale: f64, stands: ^[dynamic]airports.Stand) {
	SPACING :: 15.0 // m, what the ICAO wants for the smallest planes, code A
	MOST    :: 40
	rings:   [dynamic][]buildings.Point
	hangars: [dynamic][]buildings.Point
	for apron in airport.aprons { append(&rings, ring_to_map(apron.rings[0])) }
	middle := location_on_map(airport.location)
	for b in outlines { if b.tags.use == .Hangar && !b.gone && linalg.distance(b.middle, middle) < 5000 * scale { append(&hangars, b.rings[0]) } }
	places: [dynamic][2]f64
	for ring in rings {
		side := 1.0 if buildings.area(ring) > 0 else -1.0
		for p, i in ring {
			q      := ring[(i + 1) % len(ring)]
			length := linalg.distance(p, q) / scale
			count  := int((length - 4) / SPACING)
			along  := (q - p) / max(linalg.distance(p, q), 1e-9)
			in_    := [2]f64{-along.y, along.x} * side
			next: for j in 0..<count {
				edge := p + along * (length / 2 + (f64(j) - f64(count - 1) / 2) * SPACING) * scale
				at   := edge + in_ * 9 * scale
				if !buildings.inside(ring, at) || !buildings.inside(ring, at + in_ * 12 * scale) { continue }
				for other in rings { if buildings.inside(other, edge - in_ * 3 * scale) { continue next } } // not the end of the pavement
				piece, _, away := closest_piece(pieces, at, scale)
				if away < piece.width / 2 + 9 { continue }
				for hangar in hangars { if buildings.inside(hangar, at) || ring_distance(hangar, at, scale) < 35 { continue next } } // their doors
				for other in places { if linalg.distance(other, at) < 14.5 * scale { continue next } }
				append(&places, at)
				append(stands, straight_stand(fmt.aprintf("%d", len(stands) + 1), at - in_ * SHORT_LEAD * scale, at))
				if len(stands) == MOST { return }
			}
		}
	}
}

@(private="file")
usual_windsock :: proc(airport: airports.Airport, shapes: []airports.Shape, pieces: Pieces, scale: f64) -> (at: earth.Location, ok: bool) {
	longest := -1
	for s, i in shapes { if longest < 0 || s.length > shapes[longest].length { longest = i } }
	if longest < 0 { return }
	s := shapes[longest]
	// Pilots look for it on their left, close to where they land.
	for along in ([4]f64{150, 250, 350, 80}) {
		for across in ([4]f64{-35, 35, -55, 55}) {
			at = airports.from_runway(s, {min(along, s.length / 2), across + math.sign(across) * s.half_width})
			on_map := location_on_map(at)
			free   := !on_aprons(airport.aprons, at)
			for other in shapes { free &&= from_runway(other, on_map) > 25 }
			if piece, _, away := closest_piece(pieces, on_map, scale); away < piece.width / 2 + 15 { free = false }
			if free { return at, true }
		}
	}
	return {}, false
}
