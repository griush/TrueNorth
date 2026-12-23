package flight

import "core:math"
import "core:math/linalg"

/*
The air that a plane leaves behind, as lines that follow the legs of its vortices.

The flight model itself uses straight legs, which is good enough close to the plane. In reality the legs also move each
other. So the sheet of air behind a wing sinks and curls up at its edges, until only two large vortices are left: the
ones that small planes must keep away from behind a large one.

This is only to look at, for now. It's also what other planes would have to fly through.

Every row is a slice through the wake, left behind at one moment. A slice only moves within itself, as if the wake
went on in the same way before and after it, which makes this a lot less work.
*/
Wake :: struct {
	rows:  [MAX_WAKE_ROWS]Wake_Row, // a ring: the oldest gets replaced
	count: int,
	next:  int,
	since: f64, // s, since the last row
}

MAX_WAKE_ROWS :: 100
WAKE_INTERVAL :: 0.05 // s, between rows

Wake_Row :: struct {
	points:     [MAX_WAKE_POINTS]Wake_Point,
	count:      int,
	behind:     [3]f64, // world
	age:        f64, // s
	waiting:    f64, // s, not moved yet
}

MAX_WAKE_POINTS :: MAX_STRIPS + 2 * MAX_WINGS

Wake_Point :: struct {
	position:    [3]f64, // world
	circulation: f64,    // m²/s, around `behind`
	starts:      bool,   // not connected to the one before it
}

// The row at the plane itself.
wake_row :: proc(state: State, model: ^Model, environment: Environment) -> (row: Wake_Row) {
	to_world :: proc(state: State, v: [3]f64) -> [3]f64 { return linalg.quaternion256_mul_vector3(state.orientation, v) }

	row.behind = to_world(state, wake_direction(state, environment))
	strips := model.strips[:model.strip_count]
	for strip, i in strips {
		half := strip.along * strip.width / 2
		// Strips go from the root to the tip, so a wing starts where the wing or the side changes.
		if i == 0 || strips[i - 1].wing != strip.wing || strips[i - 1].side != strip.side {
			row.points[row.count] = {position = state.position + to_world(state, strip.position - half), starts = true}
			row.count += 1
		}
		row.points[row.count - 1].circulation -= state.circulation[i] * strip.side
		row.points[row.count] = {position = state.position + to_world(state, strip.position + half), circulation = state.circulation[i] * strip.side}
		row.count += 1
	}
	// Both sides of a wing start at the same place, where most of their circulation cancels out.
	points := row.points[:row.count]
	for &p, i in points {
		if !p.starts { continue }
		for &other in points[:i] {
			if other.starts && linalg.distance(other.position, p.position) < 0.001 {
				other.circulation += p.circulation
				p.circulation = 0
				break
			}
		}
	}
	return
}

wake_update :: proc(wake: ^Wake, state: State, model: ^Model, environment: Environment, dt: f64) {
	MOVE_STEP :: 1.0 / 40 // s

	wake.since += dt
	if wake.since >= WAKE_INTERVAL {
		wake.since = 0
		wake.rows[wake.next] = wake_row(state, model, environment)
		wake.next  = (wake.next + 1) % MAX_WAKE_ROWS
		wake.count = min(wake.count + 1, MAX_WAKE_ROWS)
	}
	for &row in wake.rows[:wake.count] {
		row.age     += dt
		row.waiting += dt
		// They were made at different times, so they also don't all move in the same frame.
		if row.waiting < MOVE_STEP { continue }
		wake_row_move(&row, environment.air.velocity, row.waiting)
		row.waiting = 0
	}
}

@(private="file")
wake_row_move :: proc(row: ^Wake_Row, wind: [3]f64, dt: f64) {
	CORE_SIZE :: 0.5 // m
	velocities: [MAX_WAKE_POINTS][3]f64
	#no_bounds_check {
		for i in 0..<row.count {
			for j in 0..<row.count {
				r := row.points[i].position - row.points[j].position
				velocities[i] += r * (row.points[j].circulation / (linalg.dot(r, r) + CORE_SIZE * CORE_SIZE))
			}
		}
		for i in 0..<row.count {
			row.points[i].position += (wind + linalg.cross(row.behind, velocities[i]) / math.TAU) * dt
		}
	}
}
