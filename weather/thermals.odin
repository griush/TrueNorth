package weather

import "core:math"
import "core:math/linalg"

/*
Thermals: columns of convective updraft over ground heated by the Sun, with compensating subsidence in between. They live for several minutes, and are
advected by the wind.

There is one thermal per cell of a grid that is advected with the wind. The updraft profile is the empirical model by Michael Allen (NASA), developed for
autonomous soaring.

The sea surface has no significant diurnal temperature variation, so there are no thermals under clear skies. When cooler air moves over it, it is heated
from below day and night, which causes maritime cumulus with weaker updrafts than over land.
*/
THERMAL_SPACING :: 1800.0 // m
LIFE :: 1200.0 // s

Thermal :: struct {
	center:   [2]f64, // m, coordinates as in Surroundings.place
	strength: f64,    // 0 to 1, life cycle amplitude
	radius:   f64,    // m, at the queried height
	speed:    f64,    // m/s, peak updraft at the center
}

// Convective layer depth in m AGL, and updraft velocity scale in m/s.
thermal_layer :: proc(w: Weather, s: Surroundings) -> (top, speed: f64) {
	sun := max(s.sun, 0)
	top   = 300 + 1500 * sun
	if w.clouds.kind == .Cumulus && w.clouds.cover > 0 {
		// Thermals extend to the cloud base, which is MSL and can therefore be low above mountains.
		top = clamp((w.clouds.base - (s.height - s.above)) / 0.9, 300, 4000)
	}
	shade := 1 - 0.95 * overcast(w.clouds) // no surface heating under overcast
	speed  = 2.5 * math.pow(sun, 0.5) * s.land * math.smoothstep(0.05, 0.3, sun) * shade
	if w.clouds.kind == .Cumulus {
		SEA :: 1.0 // m/s
		speed += SEA * (1 - s.land) * math.smoothstep(0.0, 0.15, w.clouds.cover) // no maritime convection without clouds
	}
	speed *= w.thermals
	return
}

// The thermal of a grid cell.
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
	// Phases are staggered, and each cycle has a new position.
	lives, now := math.modf(w.age / LIFE + random(square, 0))
	life       := int(lives) * 3
	t.strength  = math.sin(now * math.PI) * (0.4 + 0.6 * random(square, life + 1))
	middle     := [2]f64{0.2 + 0.6 * random(square, life + 2), 0.2 + 0.6 * random(square, life + 3)}
	t.center    = ([2]f64{f64(square.x), f64(square.y)} + middle) * THERMAL_SPACING + w.drift

	left := max(1 - 1.1 * part, 0) // fraction of the peak velocity
	if carries {
		// Latent heat release accelerates the updraft inside the cloud, up to near its top.
		AT_BASE :: 0.4
		left    = max(left, AT_BASE)
		inside := (s.above - 0.9 * top) / max(w.clouds.thickness * t.strength, 1) // 0 at the cloud base, 1 at the top
		if inside >= 1 { return }
		if inside > 0  { left = AT_BASE * (1 + 2 * inside * w.clouds.thickness / 1000) * (1 - inside * inside) }
		part = min(part, 0.9)
	}
	narrow   := math.pow(part, 1.0 / 3) // radius and velocity increase with height
	t.radius  = max(0.102 * narrow * (1 - 0.25 * part) * top, 10)
	t.speed   = 2.5 * speed * narrow * left * t.strength
	return
}

// Updraft velocity at the point.
thermal_at :: proc(w: Weather, s: Surroundings, place: [2]f64) -> (up: f64) {
	if _, speed := thermal_layer(w, s); speed <= 0 { return 0 }
	square := thermal_square(w, place)
	for y in -1..=1 {
		for x in -1..=1 {
			t := thermal_in(w, s, square + {x, y})
			if t.speed <= 0 { continue }
			from  := place - t.center
			area  := math.PI * t.radius * t.radius / (THERMAL_SPACING * THERMAL_SPACING)
			// Mass conservation: the updrafts are balanced by subsidence over the area of the 9 nearest cells.
			up += t.speed * (math.exp(-linalg.dot(from, from) / (t.radius * t.radius)) - area / 9)
		}
	}
	return
}

thermal_square :: proc(w: Weather, place: [2]f64) -> [2]int {
	p := (place - w.drift) / THERMAL_SPACING
	return {int(math.floor(p.x)), int(math.floor(p.y))}
}
