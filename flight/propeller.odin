package flight

/*
The engine and its propeller.

A propeller is a set of small wings that go around, so its blades are cut into strips as well. Every ring that they
sweep takes in air and pushes it back faster. How fast is not known at first: the faster, the less lift the blades have
left, and the more push the air needs. We look for the speed where both agree ("blade element momentum theory").

The plane notices more than the pull. That's why a plane with a propeller in front wants to turn left with full power:
	- The engine turns the propeller to the right, so it turns the plane to the left.
	- The air behind the propeller also turns, and hits the fin from the left.
	- With the nose up, the blade that goes down on the right meets more air than the one that goes up. It pulls more.
	- What spins keeps its direction. Push the nose down, and it answers to the side, like a gyroscope.
*/

import "core:math"
import "core:math/linalg"

RINGS     :: 6
HUB       :: 0.2 // of the radius, where blades start to have the right shape
@(private)
DIRECTIONS :: 8  // where we look at a blade during one turn

// Blades are usually like this: round above and flat below.
@(private)
BLADE :: Section{
	lift_slope = 6.0, zero_lift_angle = -4 * math.RAD_PER_DEG, stall_angle = 10 * math.RAD_PER_DEG,
	zero_lift_drag = 0.010, lift_drag = 0.008, aspect_ratio = math.INF_F64, span_efficiency = 1,
}

// What the propeller does to the plane and to the air.
Propeller_State :: struct {
	force, torque: [3]f64, // N and Nm on the plane, in its axes, around the hub. Without the part that the engine must overcome:
	load:          f64,    // Nm
	velocity:      [3]f64, // of the hub through the air
	push:          [RINGS]f64, // m/s, how much faster the air goes back, at the propeller. Far behind it's twice this.
	swirl:         [RINGS]f64, // m/s, how fast it goes around behind it
}

@(private)
ring_radius :: proc(p: Propeller, i: int) -> f64 { return p.radius * (HUB + (1 - HUB) * (f64(i) + 0.5) / RINGS) }

// Forward and backward (against the turning) force of all blades in a ring, that move at these speeds through the air.
@(private)
blade_force :: proc(p: Propeller, r, forward, around, density: f64) -> (pull, resist: f64) {
	// Widest in the middle.
	t     := r / p.radius
	chord := p.blade_chord * (1 - 1.2 * (t - 0.5) * (t - 0.5))
	flow  := math.atan2(forward, around)
	angle := math.atan(p.pitch / (math.TAU * r)) - flow
	lift  := lift_coefficient(BLADE, angle)
	drag  := drag_coefficient(BLADE, angle, lift)
	base  := 0.5 * density * (forward * forward + around * around) * chord * f64(p.blades) * p.radius * (1 - HUB) / RINGS
	sin, cos := math.sincos(flow)
	return base * (lift * cos - drag * sin), base * (lift * sin + drag * cos)
}

propeller_make :: proc(p: Propeller, velocity: [3]f64, speed, density: f64) -> (s: Propeller_State) {
	s.velocity = velocity
	for i in 0..<RINGS {
		r      := ring_radius(p, i)
		around := speed * r
		width  := p.radius * (1 - HUB) / RINGS

		low, high := -40.0, 60.0
		for _ in 0..<18 {
			push    := (low + high) / 2
			through := velocity.y + push
			pull, _ := blade_force(p, r, through, around, density)
			// Air escapes around the ends of the blades too, by Prandtl.
			flow := max(abs(math.sin(math.atan2(through, around))), 0.02)
			kept := 2 / math.PI * math.acos(math.exp(-f64(p.blades) / 2 * (p.radius - r) / (r * flow)))
			if pull > 4 * math.PI * r * width * density * kept * abs(through) * push { low = push } else { high = push }
		}
		s.push[i] = (low + high) / 2
		through  := velocity.y + s.push[i]

		// Blades meet more or less air on the way around if the air comes from the side or from below.
		resisted: f64
		for d in 0..<DIRECTIONS {
			sin, cos := math.sincos(f64(d) / DIRECTIONS * math.TAU) // clockwise from the top, as the pilot sees it
			outward  := [3]f64{sin, 0, cos}
			motion   := [3]f64{cos, 0, -sin}
			pull, resist := blade_force(p, r, through, around + linalg.dot(velocity, motion), density)
			pull     /= DIRECTIONS
			resist   /= DIRECTIONS
			force    := [3]f64{0, pull, 0} - motion * resist
			s.force  += force
			s.torque += linalg.cross(outward * r, force)
			resisted += resist
		}
		s.load += resisted * r
		// All that turning ends up in the air that goes through.
		s.swirl[i] = clamp(resisted / (density * math.TAU * r * width * max(abs(through), 3)), -30, 30)
	}
	s.torque.y = 0 // the engine passes on its own instead
	return
}

/*
How the propeller moves the air at some place behind it, in the plane's axes. It goes faster and faster at first, so the
stream gets narrower, and it drifts away if the plane doesn't fly straight ahead.
*/
slipstream :: proc(engine: Engine, s: ^Propeller_State, position: [3]f64) -> (air: [3]f64) {
	SWIRL_LEFT :: 0.5 // an estimate: the wing and the body stop a part of it
	p      := engine.propeller
	behind := engine.position.y - position.y
	if p.blades == 0 || behind <= 0 { return 0 }

	mean: f64
	for push, i in s.push { mean += push * ring_radius(p, i) }
	mean /= RINGS * p.radius * (1 + HUB) / 2
	growth  := 1 + behind / math.sqrt(behind * behind + p.radius * p.radius)
	at_hub  := max(s.velocity.y + mean, 3)
	here    := max(s.velocity.y + mean * growth, 3)

	offset  := position - engine.position + s.velocity * (behind / here) // the air goes the other way than the plane
	offset.y = 0
	r       := linalg.length(offset)
	from    := r * math.sqrt(here / at_hub) // where this air went through the propeller
	/*
	The edge is not sharp. The stream mixes with the air around it, in a zone that gets wider on the way back: by 18% of the
	distance if that air stands still, and less the more it moves along (Brown and Roshko measured this in 1974). So most of
	the tail gets a much weaker wind on the ground than in flight.
	*/
	MIXING  :: 0.18
	outside := max(s.velocity.y, 0)
	edge    := MIXING * behind * abs(here - outside) / (here + outside) // m
	edge     = max(edge * math.sqrt(here / at_hub) / p.radius, 0.3)
	inside  := clamp((1 - from / p.radius) / edge + 0.5, 0, 1)
	if inside == 0 { return 0 }

	x    := clamp((from / p.radius - HUB) / (1 - HUB) * RINGS - 0.5, 0, RINGS - 1)
	i    := min(int(x), RINGS - 2)
	push := math.lerp(s.push[i], s.push[i + 1], x - f64(i))
	turn := math.lerp(s.swirl[i], s.swirl[i + 1], x - f64(i)) * SWIRL_LEFT
	around := [3]f64{offset.z, 0, -offset.x} / max(r, 0.3)
	return (around * turn - {0, push * growth, 0}) * inside
}

/*
How much of the slipstream's speed is left behind the body. The cabin is about as large as the whole stream, and its drag is
momentum that the air loses. That's the same share at any speed, as both grow with its square.
*/
@(private)
behind_body :: proc(model: ^Model) -> f64 {
	radius := model.engine.propeller.radius
	if radius == 0 { return 1 }
	stream := math.PI * radius * radius / 2 // far behind the propeller the air is twice as fast, so it needs half the area
	return math.sqrt(max(1 - 0.5 * model.body.drag_area.y / stream, 0))
}

/*
How much lift is left for a wing in a narrow stream. In open air, a wing pushes on a lot of air above and below it. Here
that air stands still, or moves slower, and gives way at the edge of the stream. A stream in still air costs the most, and
one that is as fast as the air around it, nothing. That difference is what Koning found for propellers in 1935.
*/
@(private)
lift_in_stream :: proc(velocity, wash: [3]f64) -> f64 {
	// For a wing as wide as the stream, this doubles the air that it pushes down itself. With an aspect ratio of 1.3, like
	// the part of a tail in the stream, the slope of its lift goes from 2.4 to 1.5.
	LOST :: 0.37
	outside := linalg.dot(velocity, velocity)
	inside  := linalg.dot(velocity - wash, velocity - wash)
	if inside <= outside { return 1 }
	return 1 - LOST * (inside - outside) / (inside + outside)
}

@(private) FRICTION :: 0.15 // of the full torque, that the engine needs for itself
@(private) IDLE     :: 0.20 // how much of the air it still gets with a closed throttle

/*
A piston engine's torque depends on how much air it gets into its cylinders each turn, and hardly on how fast it turns.
So power grows with speed. High up there is less air, but the same friction.
*/
engine_torque :: proc(engine: Engine, throttle, density: f64) -> f64 {
	full := engine.max_power / engine.max_speed
	return full * ((IDLE + (1 - IDLE) * throttle) * (1 + FRICTION) * density / 1.225 - FRICTION)
}

// The throttle that gives this torque. More than 1 if the engine can't.
@(private)
throttle_for :: proc(engine: Engine, torque, density: f64) -> f64 {
	full := engine.max_power / engine.max_speed
	return ((torque / full + FRICTION) / ((1 + FRICTION) * density / 1.225) - IDLE) / (1 - IDLE)
}

// The speed where the propeller needs exactly the torque that the engine gives.
propeller_speed_for :: proc(engine: Engine, velocity: [3]f64, throttle, density: f64) -> f64 {
	torque := engine_torque(engine, throttle, density)
	low, high := 0.0, 2 * engine.max_speed
	for _ in 0..<16 {
		speed := (low + high) / 2
		if propeller_make(engine.propeller, velocity, speed, density).load < torque { low = speed } else { high = speed }
	}
	return (low + high) / 2
}
