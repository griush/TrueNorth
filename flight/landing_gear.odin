package flight

/*
Wheels, springs and brakes.

The design only says where the wheels are and how far they can move. The rest follows from the weight that each of them
carries when the plane stands still, so that a heavy plane gets strong springs without anyone having to tune them.
*/

import "core:math"
import "core:math/linalg"

// A wheel of the model. Its position is that of the axle, relative to the center of mass, with nothing on it.
Model_Wheel :: struct {
	using wheel: Wheel,
	share:       f64, // N, the weight it carries standing still
	stiffness:   f64, // N/m
	damping:     f64, // Ns/m
}

// A wheel on the ground.
Contact :: struct {
	compression: f64,    // m, 0 if it's in the air
	force:       [3]f64, // N, in the plane's axes
	point:       [3]f64, // where it touches the ground, in the plane's axes
	steering:    f64,    // radians, positive is right
}

FULL_SPRING    :: 3.0  // at full compression, times the weight it normally carries
SPRING_DAMPING :: 0.35 // 1 stops all bouncing as fast as possible, and 0 never stops
GRIP           :: 0.8  // of rubber on dry asphalt: how much of the weight it can push sideways
BRAKES         :: 0.4  // how much of the weight they can use. Less than the grip, so that the wheels don't lock.
ROLLING        :: 0.02 // resistance of a free wheel

@(private)
add_wheels :: proc(model: ^Model, design: ^Design) {
	for wheel in design.wheels[:design.wheel_count] {
		for side in ([2]f64{1, -1}) {
			if side < 0 && !wheel.mirrored || model.wheel_count == MAX_WHEELS { continue }
			w := Model_Wheel{wheel = wheel}
			w.position = wheel.position * {side, 1, 1} - model.center
			model.wheels[model.wheel_count] = w
			model.wheel_count += 1
		}
	}
	wheels := model.wheels[:model.wheel_count]

	/*
	Together they must carry the weight, and not turn the plane. With three wheels there is exactly one way. With more, this
	takes the one where neighbours carry about the same: share = a + b * x + c * y.
	*/
	sums: matrix[3, 3]f64
	for w in wheels {
		v := [3]f64{1, w.position.x, w.position.y}
		for i in 0..<3 { for j in 0..<3 { sums[i, j] += v[i] * v[j] } }
	}
	for i in 0..<3 { sums[i, i] += 1e-6 } // or a plane with one wheel would divide by zero
	abc := linalg.inverse(sums) * [3]f64{model.mass * GRAVITY, 0, 0}
	for &w in wheels {
		// One that carries nothing, as the plane falls over to the other side, still needs some spring.
		w.share     = max(abc[0] + abc[1] * w.position.x + abc[2] * w.position.y, 0.05 * model.mass * GRAVITY)
		w.stiffness = FULL_SPRING * w.share / max(w.travel, 0.02)
		w.damping   = 2 * SPRING_DAMPING * math.sqrt(w.stiffness * w.share / GRAVITY)
	}
}

// The force of the ground on one wheel. `up` is the way out of the ground, in the plane's axes.
wheel_contact :: proc(state: State, w: Model_Wheel, controls: Controls, up: [3]f64, height: f64) -> (c: Contact) {
	c.steering = clamp(controls.yaw, -1, 1) * w.steering
	c.point    = w.position - up * w.radius
	depth     := -(height + linalg.dot(up, c.point))
	if depth <= 0 { return }
	c.compression = min(depth, w.travel)

	velocity := linalg.quaternion256_mul_vector3(conj(state.orientation), state.velocity) + linalg.cross(state.angular_velocity, c.point)
	load     := w.stiffness * depth - w.damping * linalg.dot(velocity, up)
	if depth > w.travel { load += 10 * w.stiffness * (depth - w.travel) } // metal on metal
	if load <= 0 { return } // springs push, but don't pull

	sin, cos := math.sincos(c.steering)
	forward  := [3]f64{sin, cos, 0}
	forward   = linalg.normalize0(forward - up * linalg.dot(up, forward))
	right    := linalg.cross(forward, up)

	/*
	A tire that rolls a bit sideways bends and pushes back, more and more until it slides, at an angle of about 8 degrees.
	Real friction holds a standing plane still. Ours needs some movement before it does anything, so a parked plane
	creeps, but only by about a centimeter per second.
	*/
	SLIDING_ANGLE :: 0.14 // rad
	STANDING      :: 0.15 // m/s
	rolling := linalg.dot(velocity, forward)
	sliding := linalg.dot(velocity, right)
	along   := -(ROLLING + (BRAKES * clamp(controls.brake, 0, 1) if w.brake else 0)) * clamp(rolling / STANDING, -1, 1)
	across  := -GRIP * clamp(sliding / max(abs(rolling) * SLIDING_ANGLE, STANDING), -1, 1)
	// It can't do more than this in total: braking hard leaves less for steering.
	total   := math.sqrt(along * along + across * across)
	if total > GRIP {
		along  *= GRIP / total
		across *= GRIP / total
	}
	c.force = (up + forward * along + right * across) * load
	return
}

// All wheels, in the same order as in the model.
wheel_contacts :: proc(state: State, model: ^Model, controls: Controls, environment: Environment) -> (contacts: [MAX_WHEELS]Contact) {
	ground := environment.ground
	up     := linalg.quaternion256_mul_vector3(conj(state.orientation), ground.up)
	// Without ground, they still steer.
	height := ground.height if ground.up != 0 else math.INF_F64
	for w, i in model.wheels[:model.wheel_count] { contacts[i] = wheel_contact(state, w, controls, up, height) }
	return
}

// Does something else than the wheels touch the ground?
touches_ground :: proc(state: State, model: ^Model, ground: Ground) -> bool {
	if ground.up == 0 { return false }
	up := linalg.quaternion256_mul_vector3(conj(state.orientation), ground.up)
	for corner in model.corners[:model.corner_count] {
		if ground.height + linalg.dot(up, corner) < 0 { return true }
	}
	return false
}

// How high the center of mass is when the plane stands level on its wheels.
standing_height :: proc(model: ^Model) -> (height: f64) {
	for w in model.wheels[:model.wheel_count] {
		height = max(height, w.radius - w.position.z - w.travel / FULL_SPRING)
	}
	return
}
