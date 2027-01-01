package truenorth

import "core:math/linalg"

/*
Finds the control of the aircraft that a ray reaches, such as the switch below the cursor. Both vectors are in the world, and `at` is the pose of the aircraft.

Only the interior can be clicked. The nearest surface counts, so guards and sticks cover what is behind them, but glass doesn't.
*/
aircraft_control_at :: proc(model: ^Aircraft_Model, at: Pose, from, direction: [3]f64) -> (control: int, ok: bool) {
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
		return part.control, model.controls.list[part.control].kind != .Lever // these need dragging
	}
	return
}

// Moves it as its key does. A button stays pressed until `model.held` is -1 again.
aircraft_control_click :: proc(model: ^Aircraft_Model, control: int) {
	switch model.controls.list[control].kind {
	case .Switch: model.targets[control] = 1 - model.targets[control]
	case .Button: model.held = control
	case .Lever:
	}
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
