package truenorth

import "core:math"
import "core:math/linalg"
import "forge:platform"

// What a click moves.
Clickable :: struct {
	control: int, // in `Aircraft_Model.values`
	by:      int, // for what has several positions: a step forwards with 1, or backwards with -1
	cursor:  platform.Cursor,
}

/*
Finds the control of the aircraft that a ray reaches, such as the switch below the cursor. Both vectors are in the world, and `at` is the pose of the aircraft.

Only the interior can be clicked. The nearest surface counts, so guards and sticks cover what is behind them, but glass doesn't.
*/
aircraft_control_at :: proc(model: ^Aircraft_Model, at: Pose, from, direction: [3]f64) -> (found: Clickable, ok: bool) {
	poses   := aircraft_poses(model)
	nearest := max(f32)
	hit     := -1
	for part, i in model.parts {
		if len(part.solid) == 0 { continue }
		// In the axes of the part, where its triangles don't move.
		position := at.position + linalg.mul(at.rotation, poses[i].position)
		to_part  := conj(at.rotation * poses[i].rotation)
		start    := linalg.array_cast(linalg.mul(to_part, from - position), f32)
		along    := linalg.array_cast(linalg.mul(to_part, direction), f32)
		if !ray_meets_box(start, along, part.low, part.low + part.size) { continue }
		for n := 0; n < len(part.solid); n += 3 {
			distance, meets := ray_meets_triangle(start, along, part.solid[n], part.solid[n + 1], part.solid[n + 2])
			if meets && distance < nearest { nearest, hit = distance, i }
		}
	}
	// What is attached to a switch belongs to it.
	for i := hit; i >= 0; i = model.parts[i].parent {
		part := model.parts[i]
		if part.with != .Control { continue }
		found = {control = part.control, cursor = .Hand}
		if part.control == built_in_control(model, .Parking_Brake) { return found, true }
		if part.control > built_in_control(model, .Flaps) { return found, false }
		if part.control < len(model.controls.list) {
			// Through an opening of its cover, a click moves the cover.
			if guard, guarded := model.controls.list[part.control].guard.?; guarded && model.values[guard] < 0.5 { return {control = guard, cursor = .Hand}, true }
			#partial switch model.controls.list[part.control].kind {
			case .Lever:           return found, false // these need dragging
			case .Switch, .Button: return found, true
			}
		}
		to_plane := conj(at.rotation)
		found.by, found.cursor = part_side(part, part_value(model, part), poses[i], linalg.mul(to_plane, from - at.position), linalg.mul(to_plane, direction))
		return found, true
	}
	return
}

// Moves it as its key does. A button stays pressed until `model.held` is -1 again.
aircraft_control_click :: proc(model: ^Aircraft_Model, clicked: Clickable) {
	n := clicked.control
	if n == built_in_control(model, .Flaps) {
		model.flaps_steps = clicked.by
		return
	}
	if n == built_in_control(model, .Parking_Brake) {
		model.parking_clicked = true
		return
	}
	switch control := model.controls.list[n]; control.kind {
	case .Switch: model.targets[n] = 1 - model.targets[n]
	case .Button: model.held = n
	case .Lever:
	case .Selector:
		model.held = n
		selector_step(control, &model.targets[n], clicked.by)
	}
}

/*
A click above the middle of the travel of a part moves it up, and one below moves it down, as the pilot sees it. If its front can't move like that, because it
turns like a key or a knob, the right side turns it clockwise. At an end of its travel, all of it moves it back. `value` is where it is. The ray is in the axes
of the aircraft.
*/
@(private="file")
part_side :: proc(part: Aircraft_Part, value: f64, pose: Pose, from, direction: [3]f64) -> (by: int, cursor: platform.Cursor) {
	END  :: 0.01
	KNOB :: 0.5 // m/m, how little its middle moves per distance from the hinge
	axis   := linalg.mul(pose.rotation, part.axis)
	middle := linalg.mul(pose.rotation, linalg.array_cast(part.low + part.size / 2, f64)) // from the hinge, with the control at 0.5
	middle  = linalg.mul(linalg.quaternion_angle_axis_f64(part.angle * (0.5 - value), axis), middle) + axis * part.slide * (0.5 - value)
	// The point of the ray that is closest to it.
	away   := from - pose.position - middle
	away   -= direction * linalg.dot(away, direction) / linalg.dot(direction, direction)
	moves  := axis * part.slide // as the control increases
	if part.angle != 0 {
		moves = linalg.cross(axis, middle) * math.sign(part.angle)
		if linalg.length(moves) < KNOB * linalg.length(middle) {
			clockwise := 1 if axis.y * part.angle > 0 else -1
			by = clockwise if away.x > 0 else -clockwise
			if value < END { by = 1 } else if value > 1 - END { by = -1 }
			return by, .Right if by == clockwise else .Left
		}
	}
	by = 1 if linalg.dot(away, moves) > 0 else -1
	if value < END { by = 1 } else if value > 1 - END { by = -1 }
	moves *= f64(by)
	if abs(moves.z) >= abs(moves.x) { return by, .Up if moves.z > 0 else .Down }
	return by, .Right if moves.x > 0 else .Left
}

@(private="file")
ray_meets_box :: proc(from, along, low, high: [3]f32) -> bool {
	first, last := f32(0), max(f32)
	for c in 0..<3 {
		if along[c] == 0 {
			if from[c] < low[c] || from[c] > high[c] { return false }
			continue
		}
		a, b := (low[c] - from[c]) / along[c], (high[c] - from[c]) / along[c]
		first, last = max(first, min(a, b)), min(last, max(a, b))
	}
	return first <= last
}

// From both sides. Möller and Trumbore, "Fast, Minimum Storage Ray/Triangle Intersection".
@(private="file")
ray_meets_triangle :: proc(from, along, a, b, c: [3]f32) -> (distance: f32, ok: bool) {
	ab, ac := b - a, c - a
	p      := linalg.cross(along, ac)
	volume := linalg.dot(ab, p)
	if volume == 0 { return }
	s := from - a
	u := linalg.dot(s, p) / volume
	if u < 0 || u > 1 { return }
	q := linalg.cross(s, ab)
	v := linalg.dot(along, q) / volume
	if v < 0 || u + v > 1 { return }
	distance = linalg.dot(ac, q) / volume
	return distance, distance > 0
}
