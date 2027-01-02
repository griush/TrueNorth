package flight

/*
Numerical lifting line theory (Prandtl, 1918): mutual induction between strips, and ground effect.

Lift corresponds to a bound vortex along the wing, with a strength given by the circulation. As vortices can't end in the fluid, spanwise changes of
circulation are shed as trailing vortices. Each strip is modeled as a horseshoe vortex, with a bound segment and two semi-infinite trailing legs.

The induced velocities follow from the Biot-Savart law. Several effects result without additional models:
	- spanwise lift distribution and induced drag
	- downwash at the horizontal tail
	- ground effect

Lift and induced velocity are mutually dependent for all strips. For the solver, see `circulation_advance`.
*/

import "core:math"
import "core:math/linalg"

/*
Velocity induced at `point` by a horseshoe vortex of unit circulation. It runs from infinity to `a`, along the wing to `b`, and back to infinity.
`behind` is the unit vector of the trailing legs.

A viscous core model removes the singularity at the vortex line.
*/
@(private)
horseshoe :: proc(point, a, b, behind: [3]f64, core: f64, with_middle: bool) -> (velocity: [3]f64) {
	leg :: proc(point, start, behind: [3]f64, core: f64) -> [3]f64 {
		r      := point - start
		across := linalg.cross(behind, r)
		far    := linalg.length(r)
		if far < 1e-9 { return 0 }
		return across * (1 + linalg.dot(behind, r) / far) / (linalg.dot(across, across) + core * core)
	}
	velocity = leg(point, b, behind, core) - leg(point, a, behind, core)
	if with_middle {
		along  := linalg.normalize0(b - a)
		ra, rb := point - a, point - b
		across := linalg.cross(along, ra)
		angles := linalg.dot(ra, along) / max(linalg.length(ra), 1e-9) - linalg.dot(rb, along) / max(linalg.length(rb), 1e-9)
		velocity += across * angles / (linalg.dot(across, across) + core * core)
	}
	return velocity / (4 * math.PI)
}

// End points of the bound segment, ordered by the right-hand rule for the circulation.
@(private)
strip_ends :: proc(strip: ^Strip) -> (a, b: [3]f64) {
	half := strip.along * strip.width / 2 * strip.side
	return strip.position - half, strip.position + half
}

// Ground plane in body axes, modeled with mirror image vortices.
@(private)
Mirror :: struct {
	exists: bool,
	up:     [3]f64,
	height: f64,
}

@(private)
mirror_make :: proc(state: State, model: ^Model, environment: Environment) -> Mirror {
	g := environment.ground
	if g.up == 0 || g.height > 2 * model.wing_span { return {} } // negligible ground effect
	return {true, to_body(state, g.up), max(g.height, 0)}
}

@(private)
mirror_point  :: proc(m: Mirror, p: [3]f64) -> [3]f64 { return p - m.up * 2 * (linalg.dot(m.up, p) + m.height) }
@(private)
mirror_vector :: proc(m: Mirror, v: [3]f64) -> [3]f64 { return v - m.up * 2 * linalg.dot(m.up, v) }

// Direction of the trailing vortices, in body axes.
@(private)
wake_direction :: proc(state: State, environment: Environment) -> [3]f64 {
	r := readings(state, environment.air)
	return -r.velocity / r.airspeed if r.airspeed > 0.1 else {0, -1, 0}
}

/*
Fraction of the circulation that is shed as an organized vortex, 0 to 1. `cos` is the cosine of the angle between the strip velocity and the relative
wind.

With reversed or lateral inflow, as when parked in wind, the flow separates. The strip still experiences forces, but trailing vortices would pass over
the wing itself and cause a numerical instability.
*/
@(private)
vortex_formed :: proc(cos: f64) -> f64 {
	ALL :: 0.5 // at 60 degrees
	return math.smoothstep(0, ALL, cos)
}

/*
Velocity induced by the aircraft at a point, in m/s. Both are in body axes, relative to the center of mass. For visualization only, as it uses the
core model for distinct wings.
*/
air_moved_by_plane :: proc(state: State, model: ^Model, environment: Environment, point: [3]f64) -> (velocity: [3]f64) {
	behind := wake_direction(state, environment)
	mirror := mirror_make(state, model, environment)
	for &strip, i in model.strips[:model.strip_count] {
		a, b := strip_ends(&strip)
		core := CORE * strip.chord
		velocity += state.circulation[i] * horseshoe(point, a, b, behind, core, true)
		if mirror.exists {
			velocity += state.circulation[i] * mirror_vector(mirror, horseshoe(mirror_point(mirror, point), a, b, behind, core, true))
		}
	}
	return
}

STALL_REACH :: 0.65 // chords, spanwise range of stall coupling. Chosen for smooth propagation.

CORE :: 0.25 // vortex core radius, in chords of the generating wing

// Influence matrix: derivative of the circulation of a strip (row) with respect to that of another one (column).
@(private)
Influence :: [MAX_STRIPS][MAX_STRIPS]f64

/*
Induced velocity at every strip, in body axes.
*/
@(private)
induced_velocities :: proc(state: State, model: ^Model, environment: Environment, influence: ^Influence) -> (induced: [MAX_STRIPS][3]f64) {
	behind := wake_direction(state, environment)
	mirror := mirror_make(state, model, environment)
	a, b: [MAX_STRIPS][3]f64
	strips := model.strips[:model.strip_count]
	for &strip, i in strips { a[i], b[i] = strip_ends(&strip) }

	#no_bounds_check for &at, i in strips {
		image := mirror_point(mirror, at.position)
		for &from, j in strips {
			// The bound segment is collinear with the strips of the same wing, so it induces no velocity there. The trailing legs are at least half a strip
			// away, so a core is only needed for lateral inflow.
			same := at.wing == from.wing
			core := 0.05 * from.width if same else CORE * from.chord
			v    := horseshoe(at.position, a[j], b[j], behind, core, !same)
			if mirror.exists {
				v += mirror_vector(mirror, horseshoe(image, a[j], b[j], behind, CORE * from.chord, true))
			}
			induced[i] += v * state.circulation[j]
			if influence != nil {
				influence[i][j] = 0.5 * at.chord * at.section.lift_slope * linalg.dot(at.normal, v)
			}
		}
	}
	return
}

/*
Relaxes the circulation of every strip towards the value consistent with its lift. `amount` is the relaxation factor: the wake develops over several
chord lengths, and a very large value gives the steady state.

Explicit updates are unstable for narrow strips, due to the strong coupling between neighbors. The system is therefore solved implicitly for all
changes, which is unconditionally stable.

Row i of the equations:  (1 + amount) * change[i] - amount * sum(influence[i][j] * change[j]) = amount * (wanted[i] - now[i])
*/
@(private)
circulation_advance :: proc(state: ^State, model: ^Model, f: ^Forces, influence: ^Influence, amount: f64) -> (largest: f64) {
	n := model.strip_count
	change: [MAX_STRIPS]f64
	#no_bounds_check {
		for i in 0..<n {
			for j in 0..<n { influence[i][j] *= -amount }
			influence[i][i] += 1 + amount
			change[i] = amount * (f.strips[i].circulation - state.circulation[i])
		}
		/*
		In post-stall, lifting line theory has spurious solutions with alternating stalled strips, as a stalled strip reduces the induced angle of
		its neighbors. Separation spreads spanwise in reality, so the circulation of stalled strips is smoothed over their neighbors.
		*/
		for i in 1..<n {
			one, other := &model.strips[i - 1], &model.strips[i]
			if one.wing != other.wing || one.side != other.side { continue }
			reach  := STALL_REACH * other.chord / other.width // in strips
			shared := amount * reach * reach * max(f.strips[i - 1].stall, f.strips[i].stall)
			flow   := shared * (state.circulation[i - 1] - state.circulation[i])
			change[i]     += flow
			change[i - 1] -= flow
			influence[i][i]         += shared
			influence[i - 1][i - 1] += shared
			influence[i][i - 1]     -= shared
			influence[i - 1][i]     -= shared
		}
		// Gaussian elimination without pivoting, as the matrix is diagonally dominant.
		for k in 0..<n {
			pivot := 1 / influence[k][k]
			for i in k + 1..<n {
				factor := influence[i][k] * pivot
				if factor == 0 { continue }
				for j in k + 1..<n { influence[i][j] -= factor * influence[k][j] }
				change[i] -= factor * change[k]
			}
		}
		for k := n - 1; k >= 0; k -= 1 {
			for j in k + 1..<n { change[k] -= influence[k][j] * change[j] }
			change[k] /= influence[k][k]
		}
	}
	for i in 0..<n {
		state.circulation[i] += change[i]
		largest = max(largest, abs(change[i]))
	}
	return
}

// Initializes the circulation to the steady state. Call after placing an aircraft in flight.
settle :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment) {
	state.surfaces = controls
	if model.engine.propeller.blades > 0 {
		velocity, air := velocity_through_air(state^, model.engine.position, environment)
		state.propeller_speed = propeller_speed_for(model.engine, velocity, controls.throttle, air.density) if !state.engine_stopped else 0
	}
	settle_circulation(state, model, controls, environment)
}

@(private)
settle_circulation :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment) {
	influence: Influence = ---
	for _ in 0..<8 {
		f := forces(state^, model, controls, environment, &influence)
		if circulation_advance(state, model, &f, &influence, 100) < 1e-4 { break }
	}
}
