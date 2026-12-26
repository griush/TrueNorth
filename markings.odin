package fsim

import "airports"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "earth"
import "forge:gpu"
import "roads"

/*
What is painted on taxiways and aprons, for the graphics card. shaders/common/markings.slang draws it, in the same way as roads: from a list of
arcs and lines, with a grid of squares that says which ones are close.
*/
Marking_Kind :: enum u32 {
	Line, // to follow
	Hold_Runway,
	Hold_Ils,
	Hold_Intermediate,
	Stop, // for the wheel at the nose
	Text,
}

Marking :: struct {
	from, to: earth.Location, // an arc for lines. The others go from left to right, for whoever comes to them.
	bend:     f64,
	kind:     Marking_Kind,
	text:     [2]u32, // 8 letters
}

// The same on a flat map, in meters.
Flat_Marking :: struct {
	from, to: [2]f64,
	bend:     f64,
	kind:     Marking_Kind,
	text:     [2]u32,
}

// These two must match shaders/common/markings.slang. After Markings_Grid come its markings, and then its lists.
Markings_Grid :: struct {
	markings: gpu.Address,
	lists:    gpu.Address,
	starts:   [ROAD_GRID * ROAD_GRID + 1]u32,
}

Gpu_Marking :: struct {
	from, to: [2]f32,
	bend:     f32,
	kind:     Marking_Kind,
	text:     [2]u32,
}

markings_make :: proc(airport: airports.Airport) -> []Marking {
	list := make([dynamic]Marking)
	for t in airport.taxiways {
		for p, i in t.points[:len(t.points) - 1] { append(&list, Marking{from = p.location, to = t.points[i + 1].location, bend = p.bend}) }
	}
	for h in airport.holds {
		kinds := [airports.Hold_Kind]Marking_Kind{.Runway = .Hold_Runway, .Ils = .Hold_Ils, .Intermediate = .Hold_Intermediate}
		append(&list, marking_across(h.location, h.heading, 0, -h.width / 2, h.width / 2, kinds[h.kind]))
	}
	for s in airport.stands {
		for p, i in s.lead[:len(s.lead) - 1] { append(&list, Marking{from = p.location, to = s.lead[i + 1].location, bend = p.bend}) }
		place, heading := airports.stand_place(s)
		length := linalg.distance(earth.position(s.lead[0].location), earth.position(place))
		large  := length > 25 // where airliners park
		half   := 1.5 if large else 0.6
		append(&list, marking_across(place, heading, 0, -half, half, .Stop))

		// The number is next to the line, before the plane that is parked there covers it.
		text: [2]u32
		count := min(len(s.name), 8)
		for i in 0..<count {
			c := s.name[i]
			if c >= 'a' && c <= 'z' { c -= 32 }
			text[i / 4] |= u32(c) << uint(i % 4 * 8)
		}
		if count == 0 { continue }
		height := 2.5 if large else 1.0
		width  := height / 9 * 3.7 * f64(count)
		at, along := lead_from_end(s, min(length * 0.55, 45))
		m := marking_across(at, along, 0, -width - 0.5, -0.5, .Text)
		m.text = text
		append(&list, m)
	}
	return list[:]
}

// A line across, seen by someone who looks in the direction of `heading`. `left` and `right` are m to the right.
@(private="file")
marking_across :: proc(at: earth.Location, heading, ahead, left, right: f64, kind: Marking_Kind) -> (m: Marking) {
	center  := earth.position(at)
	axes    := earth.axes(center)
	sine, cosine := math.sincos(heading)
	forward := axes.east * sine + axes.north * cosine
	side    := axes.east * cosine - axes.north * sine
	m.from  = earth.location(center + forward * ahead + side * left)
	m.to    = earth.location(center + forward * ahead + side * right)
	m.from.height, m.to.height = 0, 0
	m.kind  = kind
	return
}

// A place on the line to a stand, this many meters before its end, and which way planes look there.
@(private="file")
lead_from_end :: proc(s: airports.Stand, distance: f64) -> (at: earth.Location, heading: f64) {
	center := earth.position(s.lead[len(s.lead) - 1].location)
	axes   := earth.axes(center)
	flat   := make([][2]f64, len(s.lead), context.temp_allocator)
	for &p, i in flat {
		from := earth.position(s.lead[i].location) - center
		p = {linalg.dot(from, axes.east), linalg.dot(from, axes.north)}
	}
	left := distance
	#reverse for p, i in flat[:len(flat) - 1] {
		arc    := roads.Arc{p, flat[i + 1], s.lead[i].bend}
		length := roads.arc_length(arc)
		if left > length && i > 0 { left -= length; continue }
		t     := clamp(1 - left / max(length, 1e-6), 0, 0.99)
		here  := roads.arc_point(arc, t)
		along := roads.arc_point(arc, t + 0.01) - here
		at     = earth.location(center + axes.east * here.x + axes.north * here.y)
		at.height = 0
		return at, math.atan2(along.x, along.y)
	}
	return airports.stand_place(s)
}

// The bytes of a Markings_Grid, with addresses that start at 0. Nil if there are none.
markings_grid_make :: proc(all: []Flat_Marking, to_square: matrix[2, 2]f64, size: f64) -> []u8 {
	if len(all) == 0 { return nil }
	context.allocator = context.temp_allocator
	count   := min(len(all), int(max(u16)))
	entries := make([dynamic]Grid_Entry)
	list    := make([]Gpu_Marking, count)
	from_square := linalg.inverse(to_square)
	for m, i in all[:count] {
		list[i] = {linalg.array_cast(m.from, f32), linalg.array_cast(m.to, f32), f32(m.bend), m.kind, m.text}
		// Lines and the black around them, and what goes up to 2.5 m forwards from the line between the ends.
		reach := (0.3 if m.kind == .Line else 3)
		from, to := to_square * m.from, to_square * m.to
		around := (reach + abs(m.bend) * linalg.distance(m.from, m.to) / 2) / size * 1.1 + 0.01
		low    := linalg.min(from, to) - around
		high   := linalg.max(from, to) + around
		for y in max(int(math.floor(low.y)), 0)..=min(int(math.floor(high.y)), ROAD_GRID - 1) {
			for x in max(int(math.floor(low.x)), 0)..=min(int(math.floor(high.x)), ROAD_GRID - 1) {
				center := from_square * ([2]f64{f64(x), f64(y)} + 0.5)
				if roads.arc_distance({m.from, m.to, m.bend}, center) > reach + size * 0.75 { continue }
				append(&entries, Grid_Entry{u32(y * ROAD_GRID + x), u16(i)})
			}
		}
	}
	if len(entries) == 0 { return nil }
	bytes := make([]u8, mem.align_forward_int(size_of(Markings_Grid) + slice.size(list) + len(entries) * size_of(u16), 8))
	out   := (^Markings_Grid)(raw_data(bytes))
	out.markings = size_of(Markings_Grid)
	out.lists    = out.markings + gpu.Address(slice.size(list))
	copy(bytes[out.markings:], slice.to_bytes(list))
	grid_lists(entries[:], out.starts[:], slice.reinterpret([]u16, bytes[out.lists:][:len(entries) * size_of(u16)]))
	return bytes
}
