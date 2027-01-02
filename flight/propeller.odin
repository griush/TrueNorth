package flight

/*
Engine and propeller.

Blade element momentum theory: the propeller disk is divided into annuli. In each, thrust from the blade elements must equal the momentum change of the
air, which determines the induced velocity.

This also reproduces the asymmetric effects of a tractor propeller, which cause a left turning tendency at high power:
	- Torque reaction: opposite to the propeller rotation.
	- Spiraling slipstream: asymmetric flow at the vertical tail.
	- P-factor: at a high angle of attack, the descending blade has a higher angle of attack than the ascending one.
	- Gyroscopic precession: pitch rate causes a yawing moment, and vice versa.
*/

import "core:math"
import "core:math/linalg"

RINGS     :: 6
HUB       :: 0.2 // fraction of the radius without aerodynamic contribution
@(private)
DIRECTIONS :: 8  // azimuthal samples per revolution

// Typical flat-bottomed propeller airfoil.
@(private)
BLADE :: Section{
	lift_slope = 6.0, zero_lift_angle = -4 * math.RAD_PER_DEG, stall_angle = 10 * math.RAD_PER_DEG,
	zero_lift_drag = 0.010, lift_drag = 0.008,
}

// Forces on the aircraft, and velocities induced in the slipstream.
Propeller_State :: struct {
	force, torque: [3]f64, // N and Nm on the aircraft, in body axes, about the hub. Excludes the shaft torque:
	load:          f64,    // Nm
	velocity:      [3]f64, // hub velocity relative to the air
	push:          [RINGS]f64, // m/s, axial induced velocity at the disk. Twice as high in the far wake.
	swirl:         [RINGS]f64, // m/s, tangential induced velocity in the slipstream
}

@(private)
ring_radius :: proc(p: Propeller, i: int) -> f64 { return p.radius * (HUB + (1 - HUB) * (f64(i) + 0.5) / RINGS) }

// Axial and tangential force of all blades in an annulus, at these inflow velocities.
@(private)
blade_force :: proc(p: Propeller, r, forward, around, density: f64) -> (pull, resist: f64) {
	// Chord distribution, maximum at mid-span.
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
			// Prandtl tip loss factor.
			flow := max(abs(math.sin(math.atan2(through, around))), 0.02)
			kept := 2 / math.PI * math.acos(math.exp(-f64(p.blades) / 2 * (p.radius - r) / (r * flow)))
			if pull > 4 * math.PI * r * width * density * kept * abs(through) * push { low = push } else { high = push }
		}
		s.push[i] = (low + high) / 2
		through  := velocity.y + s.push[i]

		// Non-axial inflow causes a cyclic variation of blade velocity and angle of attack.
		resisted: f64
		for d in 0..<DIRECTIONS {
			sin, cos := math.sincos(f64(d) / DIRECTIONS * math.TAU) // clockwise from the top, as seen by the pilot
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
		// The angular momentum is transferred to the slipstream.
		s.swirl[i] = clamp(resisted / (density * math.TAU * r * width * max(abs(through), 3)), -30, 30)
	}
	s.torque.y = 0 // transmitted by the engine instead, as the torque reaction
	return
}

/*
Slipstream velocity at a point behind the propeller, in body axes. The stream contracts while accelerating, and is displaced by the relative
wind.
*/
slipstream :: proc(engine: Engine, s: ^Propeller_State, position: [3]f64) -> (air: [3]f64) {
	SWIRL_LEFT :: 0.5 // estimated fraction of swirl remaining behind the wing and fuselage
	p      := engine.propeller
	behind := engine.position.y - position.y
	if p.blades == 0 || behind <= 0 { return 0 }

	mean: f64
	for push, i in s.push { mean += push * ring_radius(p, i) }
	mean /= RINGS * p.radius * (1 + HUB) / 2
	growth  := 1 + behind / math.sqrt(behind * behind + p.radius * p.radius)
	at_hub  := max(s.velocity.y + mean, 3)
	here    := max(s.velocity.y + mean * growth, 3)

	offset  := position - engine.position + s.velocity * (behind / here) // opposite to the aircraft velocity
	offset.y = 0
	r       := linalg.length(offset)
	from    := r * math.sqrt(here / at_hub) // radius of this streamline at the disk
	/*
	Turbulent mixing layer at the slipstream boundary. Its width grows at 18% of the distance in still air, and less with coflow (Brown and Roshko,
	1974). The dynamic pressure at the tail is therefore much lower on the ground than in flight.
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
Slipstream velocity fraction behind the fuselage. Fuselage drag inside the stream removes momentum, in a constant proportion, as both scale with the
square of the velocity.
*/
@(private)
behind_body :: proc(model: ^Model) -> f64 {
	radius := model.engine.propeller.radius
	if radius == 0 { return 1 }
	stream := math.PI * radius * radius / 2 // contracted to half of the disk area
	return math.sqrt(max(1 - 0.5 * model.body.drag_area.y / stream, 0))
}

/*
Lift reduction for a surface in a stream of limited height. The surrounding air has less momentum to deflect, so the reduction depends on the velocity
ratio: maximal in still air, and zero for equal velocities (Koning, 1935).
*/
@(private)
lift_in_stream :: proc(velocity, wash: [3]f64) -> f64 {
	// For a surface that spans the entire stream, this doubles the downwash. At an aspect ratio of 1.3, as for the immersed part of the tail, the
	// lift slope decreases from 2.4 to 1.5.
	LOST :: 0.37
	outside := linalg.dot(velocity, velocity)
	inside  := linalg.dot(velocity - wash, velocity - wash)
	if inside <= outside { return 1 }
	return 1 - LOST * (inside - outside) / (inside + outside)
}

@(private) FRICTION :: 0.15 // friction torque relative to the maximum torque
@(private) IDLE     :: 0.20 // relative manifold pressure at closed throttle

/*
Piston engine: torque is proportional to the manifold air density and nearly independent of speed, minus constant friction. Power decreases with
altitude accordingly. Below the idle speed, a governor adds fuel.
*/
engine_torque :: proc(engine: Engine, throttle, speed, density: f64) -> f64 {
	GOVERNOR :: 3.0 // torque relative to the maximum, per relative deviation from the idle speed
	STRONGEST :: 0.5
	full   := engine.max_power / engine.max_speed
	torque := (IDLE + (1 - IDLE) * throttle) * (1 + FRICTION) * density / 1.225 - FRICTION
	if engine.idle_speed > 0 { torque = max(torque, min(GOVERNOR * (1 - speed / engine.idle_speed), STRONGEST)) }
	return full * torque
}

// The same for an engine that may be stopped. Then friction holds the propeller, unless the starter or the wind turn it. `load` is that of the propeller.
@(private)
engine_output :: proc(engine: Engine, state: State, controls: Controls, load, density: f64) -> f64 {
	STARTER  :: 0.5 // torque relative to the maximum
	CRANKING :: 0.1 // speed relative to the maximum, without friction
	if !state.engine_stopped { return engine_torque(engine, controls.throttle, state.propeller_speed, density) }
	friction := FRICTION * engine.max_power / engine.max_speed
	starter: f64
	if controls.starter { starter = max(STARTER * (1 - state.propeller_speed / (CRANKING * engine.max_speed)), 0) * engine.max_power / engine.max_speed }
	if state.propeller_speed == 0 && abs(starter - load) <= friction { return load }
	return starter - friction
}

// Starts and stops it.
@(private)
engine_run :: proc(state: ^State, engine: Engine, controls: Controls, dt: f64) {
	SLOWEST :: 0.04 // relative to the maximum speed
	FIRES   :: 0.8  // s of turning
	turns := state.propeller_speed > SLOWEST * engine.max_speed
	switch {
	case controls.engine_off || !turns: state.cranked = 0
	case state.engine_stopped:          state.cranked += dt
	}
	if controls.engine_off { state.engine_stopped = true } else if state.cranked > FIRES { state.engine_stopped = false }
}

// Throttle setting for a given torque. Exceeds 1 if it is not achievable.
@(private)
throttle_for :: proc(engine: Engine, torque, density: f64) -> f64 {
	full := engine.max_power / engine.max_speed
	return ((torque / full + FRICTION) / ((1 + FRICTION) * density / 1.225) - IDLE) / (1 - IDLE)
}

// Equilibrium speed, where the engine torque equals the propeller load.
propeller_speed_for :: proc(engine: Engine, velocity: [3]f64, throttle, density: f64) -> f64 {
	low, high := 0.0, 2 * engine.max_speed
	for _ in 0..<16 {
		speed := (low + high) / 2
		if propeller_make(engine.propeller, velocity, speed, density).load < engine_torque(engine, throttle, speed, density) { low = speed } else { high = speed }
	}
	return (low + high) / 2
}
