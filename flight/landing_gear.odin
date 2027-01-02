package flight

/*
Landing gear: suspension, tires and brakes.

The design only defines wheel positions and suspension travel. Stiffness and damping are derived from the load of each wheel, standing or braking.
*/

import "core:math"
import "core:math/linalg"

// A wheel of the model. The position is that of the unloaded axle, relative to the center of mass.
Model_Wheel :: struct {
	using wheel: Wheel,
	share:       f64, // N, static load
	stiffness:   f64, // N/m
	damping:     f64, // Ns/m
	side:        f64, // 1 is right, -1 is left, and 0 is the middle, which has no brake of its own
}

// How a wheel moves on its strut.
Wheel_Motion :: struct {
	speed:  f64, // rad/s, positive is forward
	turned: f64, // radians so far
	angle:  f64, // radians, of a caster, positive is right
}

// State of a wheel in ground contact.
Contact :: struct {
	compression: f64,    // m, 0 if airborne
	force:       [3]f64, // N, in body axes
	point:       [3]f64, // contact point, in body axes
	steering:    f64,    // radians, positive is right
}

FULL_SPRING    :: 3.0  // force at full compression relative to the largest of the static load and that with full brakes
SPRING_DAMPING :: 0.5  // damping ratio, 1 is critical damping
GRIP           :: 0.8  // friction coefficient of rubber on dry asphalt
BRAKES         :: 0.4  // maximum braking coefficient. Below the friction limit, so wheels don't lock.
ROLLING        :: 0.02 // rolling resistance coefficient

@(private)
add_wheels :: proc(model: ^Model, design: ^Design) {
	for wheel in design.wheels[:design.wheel_count] {
		for side in ([2]f64{1, -1}) {
			if side < 0 && !wheel.mirrored || model.wheel_count == MAX_WHEELS { continue }
			w := Model_Wheel{wheel = wheel}
			w.position = wheel.position * {side, 1, 1} - model.center
			w.side     = math.sign(wheel.position.x) * side
			model.wheels[model.wheel_count] = w
			model.wheel_count += 1
		}
	}
	wheels := model.wheels[:model.wheel_count]

	/*
	Static equilibrium of forces and moments. Determinate for three wheels. For more, the linear distribution share = a + b * x + c * y is
	assumed.
	*/
	sums: matrix[3, 3]f64
	for w in wheels {
		v := [3]f64{1, w.position.x, w.position.y}
		for i in 0..<3 { for j in 0..<3 { sums[i, j] += v[i] * v[j] } }
	}
	for i in 0..<3 { sums[i, i] += 1e-6 } // regularization, for fewer than three wheels
	weight  := model.mass * GRAVITY
	inverse := linalg.inverse(sums)
	load_on :: proc(w: Model_Wheel, abc: [3]f64) -> f64 { return abc[0] + abc[1] * w.position.x + abc[2] * w.position.y }
	standing := inverse * [3]f64{weight, 0, 0}
	braked, height: f64
	for &w in wheels {
		w.share = max(load_on(w, standing), 0.05 * weight) // minimum for wheels without static load
		if w.brake { braked += w.share }
		height = max(height, w.radius - w.position.z)
	}
	// Braking shifts load to the front. A nose wheel carries little when standing, so springs for that alone would let the nose dive.
	braking := inverse * [3]f64{weight, 0, BRAKES * min(braked, weight) * height}
	for &w in wheels {
		most       := max(w.share, load_on(w, braking))
		w.stiffness = FULL_SPRING * most / max(w.travel, 0.02)
		w.damping   = 2 * SPRING_DAMPING * math.sqrt(w.stiffness * most / GRAVITY)
	}
}

// Index in the model of a wheel of the design, or -1. `side` is 1 for the right one and -1 for the left one, if it is mirrored.
wheel_index :: proc(design: ^Design, name: string, side: f64) -> int {
	index := 0
	for wheel in design.wheels[:design.wheel_count] {
		if wheel.name == name { return index + (1 if wheel.mirrored && side < 0 else 0) }
		index += 2 if wheel.mirrored else 1
	}
	return -1
}

// Radians, positive is right.
wheel_angle :: proc(w: Wheel, motion: Wheel_Motion, controls: Controls) -> f64 {
	return motion.angle if w.caster > 0 else clamp(controls.yaw, -1, 1) * w.steering
}

// 0 to 1
wheel_brake :: proc(w: Model_Wheel, controls: Controls) -> f64 {
	if !w.brake { return 0 }
	own := controls.brake_right if w.side > 0 else controls.brake_left if w.side < 0 else 0
	return 1 if controls.parking_brake else clamp(own, 0, 1)
}

// Ground reaction on one wheel. `up` is the ground normal in body axes.
wheel_contact :: proc(state: State, w: Model_Wheel, motion: Wheel_Motion, controls: Controls, up: [3]f64, height: f64) -> (c: Contact) {
	c.steering = wheel_angle(w, motion, controls)
	c.point    = w.position - up * w.radius
	depth     := -(height + linalg.dot(up, c.point))
	if depth <= 0 { return }
	c.compression = min(depth, w.travel)

	velocity := to_body(state, state.velocity) + linalg.cross(state.angular_velocity, c.point)
	load     := w.stiffness * depth - w.damping * linalg.dot(velocity, up)
	if depth > w.travel { load += 10 * w.stiffness * (depth - w.travel) } // bottomed out
	if load <= 0 { return } // no tension

	sin, cos := math.sincos(c.steering)
	forward  := [3]f64{sin, cos, 0}
	forward   = linalg.normalize0(forward - up * linalg.dot(up, forward))
	right    := linalg.cross(forward, up)

	/*
	Lateral tire force: proportional to the slip angle, and saturated at about 8 degrees. At standstill, static friction is approximated by viscous
	friction, so a parked aircraft creeps at about 1 cm/s.
	*/
	SLIDING_ANGLE :: 0.14 // rad
	STANDING      :: 0.15 // m/s
	rolling := linalg.dot(velocity, forward)
	sliding := linalg.dot(velocity, right)
	along   := -(ROLLING + BRAKES * wheel_brake(w, controls)) * clamp(rolling / STANDING, -1, 1)
	across  := -GRIP * clamp(sliding / max(abs(rolling) * SLIDING_ANGLE, STANDING), -1, 1)
	// Friction circle: braking and cornering forces share one limit.
	total   := math.sqrt(along * along + across * across)
	if total > GRIP {
		along  *= GRIP / total
		across *= GRIP / total
	}
	c.force = (up + forward * along + right * across) * load
	return
}

// In the wheel order of the model.
wheel_contacts :: proc(state: State, model: ^Model, controls: Controls, environment: Environment) -> (contacts: [MAX_WHEELS]Contact) {
	ground := environment.ground
	up     := to_body(state, ground.up)
	// Steering angles are also computed in the air.
	height := ground.height if ground.up != 0 else math.INF_F64
	for w, i in model.wheels[:model.wheel_count] { contacts[i] = wheel_contact(state, w, state.wheels[i], controls, up, height) }
	return
}

// Rolling, and the angle of casters. Call after the forces, with the contacts from those.
@(private)
move_wheels :: proc(state: ^State, model: ^Model, contacts: [MAX_WHEELS]Contact, dt: f64) {
	TRAIL     :: 0.2 // m, from the pivot of a caster back to its contact point
	CENTERING :: 1.0 // s, in the air, where the wind straightens it
	SPINNING  :: 4.0 // s, for the bearings to stop a wheel in the air
	STOPPING  :: 0.2 // s, the same with brakes
	velocity := to_body(state^, state.velocity)
	for w, i in model.wheels[:model.wheel_count] {
		motion := &state.wheels[i]
		if contacts[i].compression > 0 {
			v := velocity + linalg.cross(state.angular_velocity, contacts[i].point)
			if w.caster > 0 {
				// The contact point is dragged behind the pivot, so the wheel turns into the direction of motion within a short distance.
				distance := math.hypot(v.x, v.y) * dt
				off      := math.atan2(v.x, v.y) - motion.angle
				if off > math.PI { off -= math.TAU } else if off < -math.PI { off += math.TAU }
				motion.angle = clamp(motion.angle + off * (1 - math.exp(-distance / TRAIL)), -w.caster, w.caster)
			}
			sin, cos := math.sincos(contacts[i].steering)
			motion.speed = (v.x * sin + v.y * cos) / w.radius
		} else {
			motion.angle *= math.exp(-dt / CENTERING)
			motion.speed *= math.exp(-dt / math.lerp(SPINNING, STOPPING, wheel_brake(w, state.surfaces)))
		}
		motion.turned += motion.speed * dt
	}
}

// Whether any part other than the wheels is in ground contact.
touches_ground :: proc(state: State, model: ^Model, ground: Ground) -> bool {
	if ground.up == 0 { return false }
	up := to_body(state, ground.up)
	for corner in model.corners[:model.corner_count] {
		if ground.height + linalg.dot(up, corner) < 0 { return true }
	}
	return false
}

// Height of the center of mass when parked in level attitude.
standing_height :: proc(model: ^Model) -> (height: f64) {
	for w in model.wheels[:model.wheel_count] {
		height = max(height, w.radius - w.position.z - w.share / w.stiffness)
	}
	return
}
