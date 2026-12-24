package flight

/*
How strips affect each other, and planes the ground: the "lifting line" theory of Prandtl, from 1918, solved with numbers.

A wing makes lift because air goes faster over it than below it, which is the same as air that goes around it: a vortex
along the wing. How much goes around is the "circulation", and lift is proportional to it. But a vortex can't just end
in the air. Where the lift changes from one strip to the next, and most of all at the tips, it bends and continues
behind the plane. So every strip is a horseshoe: one part along the wing, and two legs that go back forever. The legs of
neighbours with the same lift cancel out.

Each horseshoe moves the air everywhere around it ("Biot-Savart", the same law as for the magnetism around a wire). That
gives us, without any extra rules:
	- Less lift near the tips, and "induced drag": the wing flies in air that it pushes down itself.
	- Downwash on the tail, depending on where the tail is.
	- Ground effect: the ground stops that air from going down.

The lift of a strip depends on the air around it, and the air on the lift of all strips. See `circulation_advance`.
*/

import "core:math"
import "core:math/linalg"

/*
How fast the air moves at `point` because of a horseshoe with a circulation of 1 m²/s. It goes from far behind to `a`,
along the wing to `b`, and back again. `behind` has length 1. Multiply by the circulation.

Close to an infinitely thin vortex air would move infinitely fast. Real ones have a core, where it slows down again.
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

// The ends of a strip. The air goes around it from the first to the second like the fingers of a right hand.
@(private)
strip_ends :: proc(strip: ^Strip) -> (a, b: [3]f64) {
	half := strip.along * strip.width / 2 * strip.side
	return strip.position - half, strip.position + half
}

// The ground below, in the plane's axes. It acts like a mirror: as if there was another plane below it, upside down.
@(private)
Mirror :: struct {
	exists: bool,
	up:     [3]f64,
	height: f64,
}

@(private)
mirror_make :: proc(state: State, model: ^Model, environment: Environment) -> Mirror {
	g := environment.ground
	if g.up == 0 || g.height > 2 * model.wing_span { return {} } // too far away to matter
	return {true, to_body(state, g.up), max(g.height, 0)}
}

@(private)
mirror_point  :: proc(m: Mirror, p: [3]f64) -> [3]f64 { return p - m.up * 2 * (linalg.dot(m.up, p) + m.height) }
@(private)
mirror_vector :: proc(m: Mirror, v: [3]f64) -> [3]f64 { return v - m.up * 2 * linalg.dot(m.up, v) }

// Where the air goes that leaves the wings, in the plane's axes.
@(private)
wake_direction :: proc(state: State, environment: Environment) -> [3]f64 {
	r := readings(state, environment.air)
	return -r.velocity / r.airspeed if r.airspeed > 0.1 else {0, -1, 0}
}

/*
How much of a vortex a strip makes, 0 to 1. `cos` is that of the angle between where it goes and where the air comes from.

Only air from the front leaves a wing smoothly. From behind or from the side, as when parked in the wind, it breaks away. The strip
still feels that wind, but it makes no clean vortex. Ours would blow over the wing itself, get stronger from that, and explode.
*/
@(private)
vortex_formed :: proc(cos: f64) -> f64 {
	ALL :: 0.5 // at 60 degrees
	return math.smoothstep(0, ALL, cos)
}

/*
How fast the plane makes the air move at some point, in m/s. Both are in the plane's axes, relative to its center of
mass. Only for looking at it: this treats all strips as if they were of other wings.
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

STALL_REACH :: 0.65 // chords, how far a stall disturbs the air along the wing. Chosen so that it spreads evenly.

CORE :: 0.25 // size of a vortex, in chords of the wing that makes it

// How much the circulation of a strip (row) would change with that of any other (column), because of the air it moves.
@(private)
Influence :: [MAX_STRIPS][MAX_STRIPS]f64

/*
How fast the air moves at every strip because of all of them, in the plane's axes.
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
			// The part along the wing doesn't move the air on the wing itself, as that is on the same line. And there the legs
			// are always half a strip away, so they only need a core for when the air comes from the side.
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
Moves the circulation of every strip towards what its lift says it should be. `amount` is how far: in reality the wake
needs a moment to form, about the time to fly a few chords, and a very large number finds the end at once.

Just moving each strip by itself doesn't work. More lift on one means less on its neighbours, which then means more on
that one again, and with narrow strips that grows until it explodes. So we solve for the change of all strips together,
so that it's right for the circulation *after* the change ("implicit"). That is stable for any step.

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
		A strip that stalls loses lift, which makes its neighbours fly in better air, so they don't stall. Then every other
		strip stalls, and it stays like that. Real air doesn't, as what comes loose from the wing also disturbs the air next to
		it. So stalled strips share their circulation with their neighbours, and the stall spreads along the wing.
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
		// Gaussian elimination. The diagonal is large, as a strip affects itself the most, so no need to reorder rows.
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

// As if the plane had been flying like this for a while. Call it after putting a plane in the middle of the air.
settle :: proc(state: ^State, model: ^Model, controls: Controls, environment: Environment) {
	state.surfaces = controls
	if model.engine.propeller.blades > 0 {
		velocity, air := velocity_through_air(state^, model.engine.position, environment)
		state.propeller_speed = propeller_speed_for(model.engine, velocity, controls.throttle, air.density)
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
