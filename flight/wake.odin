package flight

import "core:math"
import "core:math/linalg"

/*
Free wake of an aircraft: trailing vortex filaments advected by their mutual induction.

The flight model itself uses straight trailing legs, which is sufficient near the aircraft. In reality the vortex sheet descends and rolls up into two
counter-rotating wing tip vortices, the cause of wake turbulence.

Currently for visualization only. It could provide wake turbulence for other aircraft.

Each row is a cross-section of the wake, shed at one time. Induction is computed in 2D per cross-section, assuming slow longitudinal variation, which
reduces the cost significantly.
*/
Wake :: struct {
	rows:  [MAX_WAKE_ROWS]Wake_Row, // ring buffer
	count: int,
	next:  int,
	since: f64, // s, since the last row
}

MAX_WAKE_ROWS :: 100
WAKE_INTERVAL :: 0.05 // s, between rows

Wake_Row :: struct {
	points:  [MAX_WAKE_POINTS]Wake_Point,
	count:   int,
	behind:  [3]f64, // world
	age:     f64, // s
	waiting: f64, // s, accumulated time step
}

MAX_WAKE_POINTS :: MAX_STRIPS + 2 * MAX_WINGS

Wake_Point :: struct {
	position:    [3]f64, // world
	circulation: f64,    // m²/s, about `behind`
	starts:      bool,   // not connected to the previous point
}

// The row at the trailing edge of the wing.
wake_row :: proc(state: State, model: ^Model, environment: Environment) -> (row: Wake_Row) {
	row.behind = to_world(state, wake_direction(state, environment))
	strips := model.strips[:model.strip_count]
	for strip, i in strips {
		half := strip.along * strip.width / 2
		// Strips are ordered from root to tip, so a new wing starts where the wing index or the side changes.
		if i == 0 || strips[i - 1].wing != strip.wing || strips[i - 1].side != strip.side {
			row.points[row.count] = {position = state.position + to_world(state, strip.position - half), starts = true}
			row.count += 1
		}
		row.points[row.count - 1].circulation -= state.circulation[i] * strip.side
		row.points[row.count] = {position = state.position + to_world(state, strip.position + half), circulation = state.circulation[i] * strip.side}
		row.count += 1
	}
	// Both sides share the root position, where their circulation mostly cancels.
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
		// Staggered update, as rows have different ages.
		if row.waiting < MOVE_STEP { continue }
		wake_row_move(&row, environment.air.velocity, row.waiting)
		row.waiting = 0
	}
}

@(private="file")
wake_row_move :: proc(row: ^Wake_Row, wind: [3]f64, dt: f64) {
	CORE_SIZE :: 0.5 // m, vortex core radius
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
