/*
Turns the points of a road into smooth curves.

Maps store a road as many points with straight lines between them, which looks jagged from close up. Real roads are mostly straight lines and
arcs of circles, so we look for the fewest arcs that stay close to the points. An arc also has a simple formula for how far something is from
it, which is what a shader needs to draw a road.

This works on any flat map where angles are right, such as Mercator, and doesn't care about the size of its units.
*/
package roads

import "core:math"
import "core:math/linalg"

Point :: struct {
	at:    [2]f64,
	fixed: bool, // the curve must go exactly through it, such as at a junction
}

// The curve goes from one of these to the next, with an arc in between.
Knot :: struct {
	at:     [2]f64,
	bend:   f64, // of the arc that starts here: the tangent of a quarter of its angle. 0 is straight, positive turns left, and 1 is half a circle.
	source: int, // which point it is, if that was fixed, or -1
}

// What we know about the points before looking for arcs.
@(private)
Corner :: struct {
	at:       [2]f64,
	in_, out: [2]f64, // directions of the curve before and after it. The same if it's smooth.
	source:   int,    // as in Knot
	between:  [2]f64, // in the middle between this and the next one, on the curve
	length:   f64,    // of the curve until the next one
}

@(private) LONGEST_ARC :: 150 * math.RAD_PER_DEG
@(private) SHARP       :: 50 * math.RAD_PER_DEG // a turn like this in one point is a corner, not a curve

/*
The curve is never much further than `tolerance` from a smooth line through the points. `scale` is how many units a meter is, for sizes that
depend on real roads. For a `closed` road, the first and the last point are the same place.
*/
fit :: proc(points: []Point, tolerance: f64, scale: f64 = 1, closed := false, allocator := context.allocator) -> []Knot {
	corners := smooth_corners(points, simplify(points, tolerance * scale * 0.6), scale, closed)
	knots   := make([dynamic]Knot, 0, len(corners), allocator)
	if len(corners) < 2 { return knots[:] }

	MOST_AHEAD :: 64
	MOST_FAILS :: 4
	for i := 0; i < len(corners) - 1; {
		best := i + 1
		arcs, count := connect(corners[i], corners[best])
		fails  := 0
		length := corners[i].length
		for j := i + 2; j < min(len(corners), i + MOST_AHEAD) && fails < MOST_FAILS; j += 1 {
			last := corners[j - 1]
			if last.source >= 0 || last.in_ != last.out { break }
			length += last.length
			if longer, n := connect(corners[i], corners[j]); is_close(longer, n, corners[i:j + 1], length, tolerance * scale) {
				best, arcs, count, fails = j, longer, n, 0
			} else {
				fails += 1
			}
		}
		append(&knots, Knot{arcs[0].from, arcs[0].bend, corners[i].source})
		if count == 2 { append(&knots, Knot{arcs[1].from, arcs[1].bend, -1}) }
		i = best
	}
	last := corners[len(corners) - 1]
	append(&knots, Knot{last.at, 0, last.source})
	return knots[:]
}

// The points that matter: without the others, the line moves less than `tolerance`. People can't draw a perfectly straight line on a map, and
// without this the curve would follow every small mistake. By Douglas and Peucker.
@(private)
simplify :: proc(points: []Point, tolerance: f64) -> (wanted: []bool) {
	wanted = make([]bool, len(points), context.temp_allocator)
	if len(points) == 0 { return }
	todo := make([dynamic][2]int, context.temp_allocator)
	before := 0
	for p, i in points {
		if !p.fixed && i != 0 && i != len(points) - 1 { continue }
		wanted[i] = true
		if i > before { append(&todo, [2]int{before, i}) }
		before = i
	}
	for len(todo) > 0 {
		range := pop(&todo)
		most, furthest := tolerance, -1
		for i in range[0] + 1..<range[1] {
			if d := arc_distance({points[range[0]].at, points[range[1]].at, 0}, points[i].at); d > most { most, furthest = d, i }
		}
		if furthest < 0 { continue }
		wanted[furthest] = true
		append(&todo, [2]int{range[0], furthest}, [2]int{furthest, range[1]})
	}
	return
}

/*
How the curve goes through each point, or around it:
	- in a curve with several points, it goes through all of them
	- a single bend between two straight lines becomes round, so the curve doesn't touch the point itself
	- a single bend that is fixed stays sharp
*/
@(private)
smooth_corners :: proc(points: []Point, wanted: []bool, scale: f64, closed: bool) -> []Corner {
	Place :: struct {
		using point: Point,
		source:      int,
		direction:   [2]f64, // to the next one
		length:      f64,
		turn:        f64,    // here, in radians. Positive is to the left.
		curve:       bool,
	}
	places := make([dynamic]Place, 0, len(points), context.temp_allocator)
	for p, i in points {
		if !wanted[i] { continue }
		if n := len(places); n > 0 && linalg.distance(places[n - 1].at, p.at) < 0.3 * scale {
			// Two points in the same place have no direction.
			if !p.fixed { continue }
			if !places[n - 1].fixed { pop(&places) } else if places[n - 1].at == p.at { continue }
		}
		append(&places, Place{point = p, source = i if p.fixed else -1})
	}
	n := len(places)
	if n < 2 { return nil }
	for i in 0..<n - 1 {
		step := places[i + 1].at - places[i].at
		places[i].length    = linalg.length(step)
		places[i].direction = step / places[i].length
	}
	is_loop := closed && n > 3
	for i in 0..<n {
		if (i == 0 || i == n - 1) && !is_loop { continue }
		places[i].turn = angle_between(places[i - 1 if i > 0 else n - 2].direction, places[i if i < n - 1 else 0].direction)
	}

	// Is the bend here a part of the same curve as the next one?
	same_curve :: proc(a, b: Place, scale: f64) -> bool {
		if a.turn * b.turn <= 0 || max(abs(a.turn), abs(b.turn)) > SHARP { return false }
		if max(abs(a.turn), abs(b.turn)) > 4 * min(abs(a.turn), abs(b.turn)) { return false }
		return (abs(a.turn) + abs(b.turn)) / 2 * a.length / 8 < 3 * scale // or a curve would go too far away from the line
	}
	for i in 0..<n - 1 {
		if same_curve(places[i], places[i + 1], scale) { places[i].curve, places[i + 1].curve = true, true }
	}

	corners := make([dynamic]Corner, 0, n * 2, context.temp_allocator)
	for p, i in places {
		is_end := i == 0 || i == n - 1
		before := places[i - 1 if i > 0 else n - 2]
		if is_end && !is_loop {
			direction := p.direction if i == 0 else before.direction
			append(&corners, Corner{at = p.at, in_ = direction, out = direction, source = p.source})
			continue
		}
		next := p if i < n - 1 else places[0]
		switch {
		case p.curve:
			// Long lines are usually straight parts of the road, so they decide more about the direction.
			direction := linalg.normalize(before.direction * before.length + next.direction * next.length)
			append(&corners, Corner{at = p.at, in_ = direction, out = direction, source = p.source})
		case p.fixed || is_end || abs(p.turn) < 1e-6:
			append(&corners, Corner{at = p.at, in_ = before.direction, out = next.direction, source = p.source})
		case:
			// As round as possible without going too far from the point. That is less for the corner of a street than for a bend in the
			// countryside, where the map isn't that exact. But no sharper than what a car can do.
			away := 0.5 if abs(p.turn) > SHARP else 1.5
			size := max(away / math.tan(abs(p.turn) / 4), 6) * scale
			size  = min(size, 0.45 * before.length, 0.45 * next.length)
			append(&corners, Corner{at = p.at - before.direction * size, in_ = before.direction, out = before.direction, source = -1})
			append(&corners, Corner{at = p.at + next.direction * size,   in_ = next.direction,   out = next.direction,   source = -1})
		}
	}
	// At the end of a road, a curve goes on until there.
	if !is_loop && n > 2 {
		bend_end :: proc(end, next: [2]f64, direction: [2]f64) -> [2]f64 { // mirrored, as in a circle
			along := linalg.normalize(next - end)
			return 2 * along * linalg.dot(along, direction) - direction
		}
		last := len(corners) - 1
		if places[1].curve     { d := bend_end(corners[0].at, corners[1].at, corners[1].in_);              corners[0].in_, corners[0].out = d, d }
		if places[n - 2].curve { d := bend_end(corners[last - 1].at, corners[last].at, corners[last - 1].out); corners[last].in_, corners[last].out = d, d }
	}
	for &c, i in corners[:len(corners) - 1] {
		arcs, count := connect(c, corners[i + 1])
		c.between = arcs[1].from if count == 2 else arc_point(arcs[0], 0.5)
		for arc in arcs[:count] { c.length += arc_length(arc) }
	}
	return corners[:]
}

Arc :: struct {
	from, to: [2]f64,
	bend:     f64, // as in Knot
}

/*
One arc, or two that touch smoothly (a "biarc"), from one place and direction to another. There are many such pairs, and we take the one where
both arcs start equally far from where their directions cross.
*/
@(private)
connect :: proc(a, b: Corner) -> (arcs: [2]Arc, count: int) {
	step := b.at - a.at
	if step == {} { return {0 = {a.at, b.at, 0}}, 1 }
	first, last := angle_between(a.out, step), angle_between(step, b.in_)
	if abs(first - last) < 0.07 { // as in a circle, except for up to 2 degrees at each end, which nobody sees. Also for straight lines.
		return {0 = {a.at, b.at, math.tan((first + last) / 4)}}, 1
	}
	sum   := a.out + b.in_
	apart := 2 * (1 - linalg.dot(a.out, b.in_))
	along := linalg.dot(step, sum)
	size  := linalg.dot(step, step)
	d: f64
	if apart > 1e-9 {
		d = (-along + math.sqrt(along * along + apart * size)) / apart
	} else if along > 1e-9 {
		d = size / (2 * along)
	} else {
		return {0 = {a.at, b.at, 0}}, 1
	}
	middle := (a.at + b.at + d * (a.out - b.in_)) / 2
	return {{a.at, middle, math.tan(angle_between(a.out, middle - a.at) / 2)}, {middle, b.at, math.tan(angle_between(b.at - middle, b.in_) / 2)}}, 2
}

// Do these arcs go along all of the curve?
@(private)
is_close :: proc(arcs: [2]Arc, count: int, corners: []Corner, length, tolerance: f64) -> bool {
	arcs  := arcs
	total := 0.0
	for arc in arcs[:count] {
		if abs(arc.bend) > math.tan(f64(LONGEST_ARC) / 4) { return false }
		total += arc_length(arc)
	}
	if abs(total - length) > tolerance * 2 { return false } // it must be a loop
	for c, i in corners[:len(corners) - 1] {
		away := math.inf_f64(1)
		if i > 0 {
			for arc in arcs[:count] { away = min(away, arc_distance(arc, c.at)) }
			if away > tolerance { return false }
		}
		away = math.inf_f64(1)
		for arc in arcs[:count] { away = min(away, arc_distance(arc, c.between)) }
		if away > tolerance { return false }
	}
	return true
}

// From direction `a` to `b`, in radians. Positive is to the left.
@(private)
angle_between :: proc(a, b: [2]f64) -> f64 { return math.atan2(a.x * b.y - a.y * b.x, linalg.dot(a, b)) }

@(private)
left_of :: proc(v: [2]f64) -> [2]f64 { return {-v.y, v.x} }

arc_length :: proc(arc: Arc) -> f64 {
	chord := linalg.distance(arc.from, arc.to)
	angle := 4 * math.atan(arc.bend)
	return chord if abs(angle) < 1e-6 else chord * (angle / 2) / math.sin(angle / 2)
}

// `t` is from 0 to 1.
arc_point :: proc(arc: Arc, t: f64) -> [2]f64 {
	step := arc.to - arc.from
	half := 2 * math.atan(arc.bend) // of its angle
	if abs(half) < 1e-6 { return arc.from + step * t }
	// We see the chord until there under half of the angle that is behind us.
	part := math.sin(half * t) / math.sin(half)
	turn := half * (1 - t) // to the right of the whole chord
	s, c := math.sincos(-turn)
	return arc.from + (step * c + left_of(step) * s) * part
}

arc_distance :: proc(arc: Arc, p: [2]f64) -> f64 {
	step, from := arc.to - arc.from, p - arc.from
	size := linalg.dot(step, step)
	if size == 0 { return linalg.length(from) }
	if abs(arc.bend) < 1e-6 { return linalg.length(from - step * clamp(linalg.dot(from, step) / size, 0, 1)) }
	// The center is on the line through the middle of the chord.
	b      := arc.bend
	center := step / 2 + left_of(step) * ((1 - b * b) / (4 * b))
	radius := math.sqrt(size) * (1 + b * b) / (4 * abs(b))
	// Is it in the slice of the arc? Its middle is on the other side of the chord than the center, for less than half a circle.
	middle := linalg.normalize(-left_of(step) * math.sign(b))
	out    := from - center
	if linalg.dot(out, middle) >= linalg.length(out) * math.cos(2 * math.atan(abs(b))) { return abs(linalg.length(out) - radius) }
	return min(linalg.length(from), linalg.distance(p, arc.to))
}
