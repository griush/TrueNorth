package flight

import "core:math"
import "core:math/linalg"

// How to fly straight and level at some speed.
Level_Flight :: struct {
	angle:    f64, // radians, how much the nose points up
	trim:     f64,
	throttle: f64, // more than 1 if the engine is too weak
}

/*
Finds it by trying: lift must equal the weight, thrust must equal the drag, and nothing may turn the plane. Each of the
three has something that controls it, and also changes the other two a bit, so we repeat it until it's right.

`ok` is false if the plane can't, because it's too slow and stalls, or the elevator is too weak.
*/
level_flight :: proc(model: ^Model, airspeed: f64, air: Air) -> (level: Level_Flight, ok: bool) {
	Result :: struct { forward, up, pitch: f64 }

	try :: proc(model: ^Model, airspeed: f64, air: Air, level: Level_Flight) -> Result {
		state := State{velocity = air.velocity + {0, airspeed, 0}, orientation = linalg.quaternion_angle_axis_f64(level.angle, {1, 0, 0})}
		f := forces(state, model, {trim = level.trim, throttle = level.throttle}, {gravity = {0, 0, -GRAVITY}, air = air})
		total := f.lift + f.drag + f.thrust + f.weight
		return {total.y, total.z, f.torque.x}
	}

	for _ in 0..<6 {
		low, high := -10 * math.RAD_PER_DEG, 20 * math.RAD_PER_DEG
		for _ in 0..<24 {
			level.angle = (low + high) / 2
			if try(model, airspeed, air, level).up > 0 { high = level.angle } else { low = level.angle }
		}
		low, high = -1, 1
		for _ in 0..<24 {
			level.trim = (low + high) / 2
			if try(model, airspeed, air, level).pitch > 0 { high = level.trim } else { low = level.trim }
		}
		// Thrust is proportional to the throttle.
		idle, full := level, level
		idle.throttle, full.throttle = 0, 1
		without := try(model, airspeed, air, idle).forward
		with    := try(model, airspeed, air, full).forward
		level.throttle = max(-without / (with - without), 0) if with > without else 0
	}

	result := try(model, airspeed, air, level)
	weight := model.mass * GRAVITY
	ok = abs(result.up) < 0.01 * weight && abs(result.pitch) < 0.01 * weight
	return
}

GRAVITY :: 9.80665 // m/s², the standard one. For calculations about a plane, and not for flying it.
