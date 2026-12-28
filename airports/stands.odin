package airports

import "../earth"
import "../roads"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

// Aircraft stand with its lead-in line, composed of arcs.
Stand :: struct {
	name: string, // designator such as 215. Can be empty.
	lead: []Lead_Point, // the last point is the nose wheel stop position
}

Lead_Point :: struct {
	location: earth.Location, // the height is 0
	bend:     f64,            // of the arc that starts here, as in roads.Knot
}

// A holding position marking across a taxiway.
Hold :: struct {
	kind:     Hold_Kind,
	location: earth.Location, // midpoint, on the taxiway centerline
	heading:  f64,            // radians, direction of approach towards the runway, or either direction for Intermediate
	width:    f64,            // m
}

Hold_Kind :: enum u8 {
	Runway,       // Runway holding position: requires clearance to pass. Two solid and two dashed lines.
	Ils,          // ILS critical area holding position, farther from the runway. Ladder pattern.
	Intermediate, // Intermediate holding position at taxiway intersections. One dashed line.
}

MOST_POINTS :: 1000

@(private)
parse_stand :: proc(rest: ^string, allocator := context.allocator) -> (s: Stand, ok: bool) {
	s.name = strings.split_iterator(rest, "\t") or_return
	VALUES :: 3
	count := (strings.count(rest^, "\t") + 1) / VALUES
	if count < 2 || count > MOST_POINTS { return }
	lead := make([]Lead_Point, count, allocator)
	defer if !ok { delete(lead, allocator) }
	for &p in lead {
		p.location = parse_location(rest) or_return
		p.bend     = parse_number(rest) or_return
		if !(abs(p.bend) <= 1) { return }
	}
	s.lead = lead
	return s, true
}

@(private)
parse_hold :: proc(rest: ^string) -> (h: Hold, ok: bool) {
	kind := strconv.parse_int(strings.split_iterator(rest, "\t") or_return) or_return
	if kind < 0 || kind > int(max(Hold_Kind)) { return }
	h.kind     = Hold_Kind(kind)
	h.location = parse_location(rest) or_return
	h.heading  = math.to_radians(parse_number(rest) or_return)
	h.width    = parse_number(rest) or_return
	return h, abs(h.heading) <= math.TAU && h.width >= 1 && h.width <= 2 * MAX_TAXIWAY_WIDTH
}

@(private)
write_stands :: proc(b: ^strings.Builder, airport: Airport) {
	for s in airport.stands {
		fmt.sbprintf(b, "S\t%s", s.name)
		for p in s.lead {
			degrees_exact(b, p.location)
			if p.bend == 0 { strings.write_string(b, "\t0") } else { fmt.sbprintf(b, "\t%.5f", p.bend) }
		}
		strings.write_byte(b, '\n')
	}
	for h in airport.holds {
		fmt.sbprintf(b, "Q\t%d", int(h.kind))
		degrees_exact(b, h.location)
		fmt.sbprintf(b, "\t%.2f\t%.1f\n", math.to_degrees(h.heading), h.width)
	}
	for w in airport.windsocks {
		strings.write_byte(b, 'V')
		degrees_exact(b, w)
		strings.write_byte(b, '\n')
	}
}

// Stop position and heading of a parked aircraft, in radians clockwise from north.
stand_place :: proc(s: Stand) -> (location: earth.Location, heading: f64) {
	last   := s.lead[len(s.lead) - 1]
	before := s.lead[len(s.lead) - 2]
	axes   := earth.axes(earth.position(last.location))
	from   := earth.position(before.location) - earth.position(last.location)
	// Tangent direction at the end of an arc, estimated from two points on it.
	arc    := roads.Arc{{linalg.dot(from, axes.east), linalg.dot(from, axes.north)}, {}, before.bend}
	along  := -roads.arc_point(arc, 0.99)
	return last.location, math.mod(math.atan2(along.x, along.y) + math.TAU, math.TAU)
}
