package generator

import "../airports"
import "../buildings"
import "../earth"
import "../roads"
import "core:fmt"
import "core:math"
import "core:math/linalg"

/*
In OpenStreetMap, aprons often only cover the parking area, without the pavement up to the adjacent taxiway, which can be 60 m away. An apron is
considered incomplete if no taxiway reaches it, or if the lead-in lines of its stands extend beyond it. In that case rays are cast outwards along its
edges, and the area up to the taxiway is added.
*/
Taxi_Arc :: struct {
	using arc: roads.Arc, // in map coordinates
	width:     f64,       // m
	low, high: [2]f64,
}

airports_connect_aprons :: proc(list: []airports.Airport, areas: []Airport_Area, leads: []Lead) {
	by_airport := make([][dynamic]Lead, len(list))
	for l in leads { if owner := airport_of(list, areas, l.points[0]); owner >= 0 { append(&by_airport[owner], l) } }

	connected, alone := 0, 0
	for &airport, number in list {
		arcs := taxi_arcs(airport)
		if len(arcs) == 0 { continue }
		all := make([dynamic]airports.Apron)
		append(&all, ..airport.aprons)
		outlines := make([][]buildings.Point, len(airport.aprons))
		for apron, i in airport.aprons { outlines[i] = ring_to_map(apron.rings[0]) }
		for ring, i in outlines {
			if has_way_out(ring, arcs, by_airport[number][:]) { continue }
			before := len(all)
			pave_until_taxiway(ring, i, outlines, arcs, &all)
			if len(all) > before { connected += 1 } else { alone += 1 }
		}
		airport.aprons = all[:]
	}
	fmt.printfln("%d aprons extended to the adjacent taxiway, %d without one", connected, alone)
}

taxi_arcs :: proc(airport: airports.Airport) -> []Taxi_Arc {
	arcs: [dynamic]Taxi_Arc
	for t in airport.taxiways {
		width := t.width if t.width > 0 else airports.usual_taxiway_width(airport)
		for p, i in t.points[:len(t.points) - 1] {
			a := Taxi_Arc{arc = {location_on_map(p.location), location_on_map(t.points[i + 1].location), p.bend}, width = width}
			a.low, a.high = linalg.min(a.from, a.to), linalg.max(a.from, a.to)
			extra := linalg.distance(a.from, a.to) * abs(a.bend) // bound of the lateral deviation of the arc
			a.low, a.high = a.low - extra, a.high + extra
			append(&arcs, a)
		}
	}
	return arcs[:]
}

ring_to_map :: proc(ring: []earth.Location) -> []buildings.Point {
	points := make([]buildings.Point, len(ring))
	for &p, i in points { p = location_on_map(ring[i]) }
	return points
}

// Whether it is already connected.
@(private="file")
has_way_out :: proc(ring: []buildings.Point, arcs: []Taxi_Arc, leads: []Lead) -> bool {
	low, high := buildings.bounds(ring)
	for l in leads {
		inside, outside := 0, 0
		for p, i in l.points[:len(l.points) - 1] {
			STEPS :: 10
			for s in 0..=STEPS { if buildings.inside(ring, math.lerp(p, l.points[i + 1], f64(s) / STEPS)) { inside += 1 } else { outside += 1 } }
		}
		if inside > 1 && outside * 5 > inside { return false }
	}
	for a in arcs {
		if a.low.x > high.x || a.high.x < low.x || a.low.y > high.y || a.high.y < low.y { continue }
		STEPS :: 16
		for s in 0..=STEPS { if buildings.inside(ring, roads.arc_point(a.arc, f64(s) / STEPS)) { return true } }
	}
	return false
}

@(private="file")
pave_until_taxiway :: proc(ring: []buildings.Point, own: int, outlines: [][]buildings.Point, arcs: []Taxi_Arc, all: ^[dynamic]airports.Apron) {
	STEP     :: 5.0 // m
	FURTHEST :: 3.6 // maximum distance to the taxiway centerline, relative to its width. Based on the required wing tip clearance.
	scale    := map_scale(ring[0])
	area     := 0.0
	for p, i in ring { q := ring[(i + 1) % len(ring)]; area += p.x * q.y - q.x * p.y }
	outward_sign := 1.0 if area > 0 else -1.0

	low, high := buildings.bounds(ring)
	reach     := FURTHEST * airports.MAX_TAXIWAY_WIDTH * scale
	near      := make([dynamic]Taxi_Arc, context.temp_allocator)
	for a in arcs { if a.low.x < high.x + reach && a.high.x > low.x - reach && a.low.y < high.y + reach && a.high.y > low.y - reach { append(&near, a) } }

	// A section of the apron edge and the opposite taxiway edge.
	Run :: struct { edge, front: [dynamic]roads.Point }
	run: Run
	run.edge.allocator, run.front.allocator = context.temp_allocator, context.temp_allocator
	finish :: proc(run: ^Run, scale: f64, all: ^[dynamic]airports.Apron) {
		defer { clear(&run.edge); clear(&run.front) }
		if len(run.edge) < 3 { return }
		outline := make([dynamic]earth.Location)
		for keep, i in roads.simplify(run.edge[:], 0.2 * scale) { if keep { append(&outline, from_map(run.edge[i].at)) } }
		keep := roads.simplify(run.front[:], 0.5 * scale)
		#reverse for p, i in run.front { if keep[i] { append(&outline, from_map(p.at)) } }
		rings := make([][]earth.Location, 1)
		rings[0] = outline[:]
		append(all, airports.Apron{.Asphalt, rings})
	}

	before: [2]f64 // direction of the previous edge
	missed := 0.0  // m along the edge without a taxiway
	for p, i in ring {
		q      := ring[(i + 1) % len(ring)]
		length := linalg.distance(p, q)
		if length < 0.1 * scale { continue }
		along   := (q - p) / length
		outward := [2]f64{along.y, -along.x} * outward_sign
		if linalg.dot(before, outward) < -0.05 { finish(&run, scale, all) } // concave corner: the rays of both edges would overlap
		before = along
		steps := max(int(length / (STEP * scale)), 1)
		for s in 0..=steps {
			at := math.lerp(p, q, f64(s) / f64(steps))
			distance := math.inf_f64(1)
			for a in near { distance = min(distance, distance_until(at, outward, a, FURTHEST * scale, scale)) }
			// Blocked by another apron.
			if distance < math.inf_f64(1) {
				for other, j in outlines {
					if j == own { continue }
					CHECKS :: 6
					for c in 1..=CHECKS { if buildings.inside(other, at + outward * distance * f64(c) / CHECKS) { distance = math.inf_f64(1); break } }
				}
			}
			if distance == math.inf_f64(1) {
				// Short gaps, such as at corners, are bridged to avoid isolated grass areas.
				missed += length / f64(steps) / scale
				if missed > 30 { finish(&run, scale, all) }
				continue
			}
			missed = 0
			append(&run.edge, roads.Point{at = at - outward * 0.5 * scale}) // small overlap, to avoid gaps
			append(&run.front, roads.Point{at = at + outward * distance})
		}
	}
	finish(&run, scale, all)
}

// Ray distance to the nearest taxiway pavement, or infinity.
@(private="file")
distance_until :: proc(at, direction: [2]f64, a: Taxi_Arc, furthest, scale: f64) -> f64 {
	limit := furthest * a.width
	end   := at + direction * limit
	low, high := linalg.min(at, end), linalg.max(at, end)
	if a.low.x > high.x || a.high.x < low.x || a.low.y > high.y || a.high.y < low.y { return math.inf_f64(1) }
	best := math.inf_f64(1)
	steps := 1 if a.bend == 0 else 8
	from  := a.from
	for i in 1..=steps {
		to   := roads.arc_point(a.arc, f64(i) / f64(steps))
		side := [2]f64{linalg.cross(direction, from - at), linalg.cross(direction, to - at)}
		if (side.x > 0) != (side.y > 0) {
			hit := math.lerp(from, to, side.x / (side.x - side.y))
			d   := linalg.dot(hit - at, direction)
			// Only taxiways parallel to the edge. A perpendicular one leads away from the apron.
			along := abs(linalg.dot(linalg.normalize(to - from), direction))
			if d > 0 && d < limit && along < 0.9 { best = min(best, max(d - (a.width / 2 - 1) * scale / math.sqrt(1 - along * along), 0)) }
		}
		from = to
	}
	return best
}
