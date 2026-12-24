package weather

import "core:math"
import "core:math/linalg"

/*
Thermals are columns of warm air that rise from sunny ground, until the air around them is as warm. Birds and gliders look for them.
Each lives for some minutes, and drifts away with the wind. In between, air slowly sinks.

There is one in every square of a grid that moves with the wind. The shape is from Michael Allen of NASA, who measured many of them to
teach drones how to use them.

The sea hardly gets warmer during the day, so it has none on a clear day. But it doesn't get colder at night either: when cooler air
passes over it, it is warmed from below all the time. That makes the cumulus over the oceans, with slower air below them than over
land, day and night.
*/
THERMAL_SPACING :: 1800.0 // m
LIFE :: 1200.0 // s

Thermal :: struct {
	center:   [2]f64, // m, as in Surroundings.place
	strength: f64,    // 0 to 1, how alive it is
	radius:   f64,    // m, at the height of the question
	speed:    f64,    // m/s up, in its center
}

// How high they get, in m above the ground, and how strong they are, in m/s.
thermal_layer :: proc(w: Weather, s: Surroundings) -> (top, speed: f64) {
	sun := max(s.sun, 0)
	top   = 300 + 1500 * sun
	if w.clouds.kind == .Cumulus && w.clouds.cover > 0 {
		// They carry the clouds, so they go until there. The base is above the sea, and the ground may be a mountain.
		top = clamp((w.clouds.base - (s.height - s.above)) / 0.9, 300, 4000)
	}
	shade := 1 - 0.95 * overcast(w.clouds) // without sun on the ground, nothing rises
	speed  = 2.5 * math.pow(sun, 0.5) * s.land * math.smoothstep(0.05, 0.3, sun) * shade
	if w.clouds.kind == .Cumulus {
		SEA :: 1.0 // m/s
		speed += SEA * (1 - s.land) * math.smoothstep(0.0, 0.15, w.clouds.cover) // where there are no clouds, the air doesn't rise
	}
	speed *= w.thermals
	return
}

// The one of a square of the grid.
thermal_in :: proc(w: Weather, s: Surroundings, square: [2]int) -> (t: Thermal) {
	top, speed := thermal_layer(w, s)
	part := s.above / top
	carries := w.clouds.kind == .Cumulus && w.clouds.cover > 0
	if speed <= 0 || part < 0 || !carries && part >= 0.9 { return }

	random :: proc(square: [2]int, seed: int) -> f64 {
		h := u32(square.x) * 0x8DA6B343 + u32(square.y) * 0xD8163841 + u32(seed) * 0xCB1AB31F
		h  = (h ~ (h >> 15)) * 0x2C1B3C6D
		h  = (h ~ (h >> 12)) * 0x297A2D39
		return f64((h ~ (h >> 15)) & 0xFFFFFF) / 0x1000000
	}
	// Not all at the same time. When one ends, the next is somewhere else.
	lives, now := math.modf(w.age / LIFE + random(square, 0))
	life       := int(lives) * 3
	t.strength  = math.sin(now * math.PI) * (0.4 + 0.6 * random(square, life + 1))
	middle     := [2]f64{0.2 + 0.6 * random(square, life + 2), 0.2 + 0.6 * random(square, life + 3)}
	t.center    = ([2]f64{f64(square.x), f64(square.y)} + middle) * THERMAL_SPACING + w.drift

	left := max(1 - 1.1 * part, 0) // of its speed
	if carries {
		// When water condenses it gives its heat back to the air, so inside of the cloud it goes up even faster, until close to its top.
		AT_BASE :: 0.4
		left    = max(left, AT_BASE)
		inside := (s.above - 0.9 * top) / max(w.clouds.thickness * t.strength, 1) // 0 at the bottom, 1 at the top
		if inside >= 1 { return }
		if inside > 0  { left = AT_BASE * (1 + 2 * inside * w.clouds.thickness / 1000) * (1 - inside * inside) }
		part = min(part, 0.9)
	}
	narrow   := math.pow(part, 1.0 / 3) // wider and faster on the way up
	t.radius  = max(0.102 * narrow * (1 - 0.25 * part) * top, 10)
	t.speed   = 2.5 * speed * narrow * left * t.strength
	return
}

// How fast air goes up there.
thermal_at :: proc(w: Weather, s: Surroundings, place: [2]f64) -> (up: f64) {
	if _, speed := thermal_layer(w, s); speed <= 0 { return 0 }
	square := thermal_square(w, place)
	for y in -1..=1 {
		for x in -1..=1 {
			t := thermal_in(w, s, square + {x, y})
			if t.speed <= 0 { continue }
			from  := place - t.center
			area  := math.PI * t.radius * t.radius / (THERMAL_SPACING * THERMAL_SPACING)
			// What goes up in the thermal comes down around it. The 9 squares together have 9 times the space.
			up += t.speed * (math.exp(-linalg.dot(from, from) / (t.radius * t.radius)) - area / 9)
		}
	}
	return
}

thermal_square :: proc(w: Weather, place: [2]f64) -> [2]int {
	p := (place - w.drift) / THERMAL_SPACING
	return {int(math.floor(p.x)), int(math.floor(p.y))}
}
