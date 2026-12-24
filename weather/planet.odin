package weather

import "core:math"
import "core:math/linalg"

/*
The weather of the whole planet, at any time. It isn't a real forecast, but it follows the same rules:

	Belts:   the Sun heats the equator the most. Air rises there, which gives a belt of clouds and thunderstorms, and comes down again
	         around 30 degrees, where the deserts are. That leaves low pressure at the equator and at 60 degrees, and high in between.
	Systems: highs and lows of some 1000 km travel along those belts, grow and die within a week.
	Wind:    air wants to go from high to low pressure, but the rotation of the planet turns it, until it goes *around* them. So the
	         wind follows from the pressure alone. This is called "geostrophic" wind.
	Fronts:  around a low, warm air from the equator meets cold air from the pole, and has to go over it. That makes most of the clouds
	         and rain outside of the tropics.

Everything follows from the time and random numbers, without simulating anything. So the same date always has the same weather, and
we can ask for any place without calculating the others. Places are directions from the center of the Earth, with z to the north pole.
*/
Planet :: struct {
	time:    f64, // s, since 1970
	season:  f64, // 1 when it's the warmest in the north, to -1 when that is in the south
	systems: [SYSTEMS]System,
}

// What the weather is like around a place.
Conditions :: struct {
	pressure:    f64,    // Pa, at sea level
	wind:        [2]f64, // m/s, east and north, far above the ground
	temperature: f64,    // °C, at sea level
	cover:       f64,    // 0 to 1, of low clouds
	layered:     f64,    // 0 to 1: how much of them are gray layers (stratus)
	flat:        f64,    // 0 to 1: how much of the rest are flat rolls (stratocumulus) instead of cumulus
	thickness:   f64,    // m
	base:        f64,    // m, above the sea where the land is low
	high:        f64,    // 0 to 1, of the thin ones
	visibility:  f64,    // m
	unstable:    f64,    // 0 to 1: how easily air goes up on its own. Makes tall cumulus and gusts.
}

@(private)
System :: struct {
	center, east, north: [3]f64,
	depth:    f64, // Pa, negative for a low
	size:     f64, // m
	strength: f64, // 0 to 1, how alive it is
	fronts:   f64, // 0 to 1
}

@(private) RADIUS   :: 6_371_000.0 // m
@(private) DAY      :: 86400.0
@(private) LOWS     :: 9 // in each half of the planet
@(private) HIGHS    :: 6
@(private) TROPICAL :: 6 // small lows near the equator
@(private) SYSTEMS  :: 2 * (LOWS + HIGHS + TROPICAL)

@(private)
random_at :: proc(a, b, c: int) -> f64 {
	h := u32(a) * 0x8DA6B343 + u32(b) * 0xD8163841 + u32(c) * 0xCB1AB31F
	h  = (h ~ (h >> 15)) * 0x2C1B3C6D
	h  = (h ~ (h >> 12)) * 0x297A2D39
	return f64((h ~ (h >> 15)) & 0xFFFFFF) / 0x1000000
}

// Which way it is from the center of the Earth. In radians.
direction :: proc(latitude, longitude: f64) -> [3]f64 {
	sin_lat, cos_lat := math.sincos(latitude)
	sin_lon, cos_lon := math.sincos(longitude)
	return {cos_lat * cos_lon, cos_lat * sin_lon, sin_lat}
}

@(private)
flat_axes :: proc(at: [3]f64) -> (east, north: [3]f64) {
	east  = linalg.normalize0([3]f64{-at.y, at.x, 0})
	if east == 0 { east = {0, 1, 0} } // exactly at a pole
	return east, linalg.cross(at, east)
}

// Where all systems are. Then `conditions_at` is fast.
planet_make :: proc(time: f64) -> (p: Planet) {
	p.time   = time
	year    := math.mod(time / DAY, 365.2425) / 365.2425
	p.season = math.cos(math.TAU * (year - 0.57)) // the end of July: land and sea need some weeks to warm up

	for &s, i in p.systems {
		kind := i % (LOWS + HIGHS + TROPICAL)
		side := 1.0 if i < SYSTEMS / 2 else -1.0
		life := (4 + 5 * random_at(i, 0, 1)) * DAY
		turn, now := math.modf(time / life + random_at(i, 0, 2))
		n    := int(turn)
		age  := (now - 0.5) * life // s, from its strongest moment
		pick := [4]f64{random_at(i, n, 3), random_at(i, n, 4), random_at(i, n, 5), random_at(i, n, 6)}
		winter := 0.5 - 0.5 * p.season * side // storms are stronger then, and everything moves towards the equator

		latitude, speed: f64 // degrees, and m/s to the east
		switch {
		case kind < LOWS:
			latitude = math.lerp(58.0, 50.0, winter) + 16 * (pick[0] - 0.5) + 4 * age / DAY * 0.6
			speed    = 7 + 7 * pick[1]
			s.depth  = -math.lerp(1000.0, 3600.0, pick[2]) * math.lerp(0.6, 1.0, winter)
			s.size   = math.lerp(550.0, 900.0, pick[3]) * 1000
			s.fronts = 1
		case kind < LOWS + HIGHS:
			latitude = math.lerp(40.0, 32.0, winter) + 14 * (pick[0] - 0.5)
			speed    = 2 + 5 * pick[1]
			s.depth  = math.lerp(500.0, 1500.0, pick[2])
			s.size   = math.lerp(900.0, 1400.0, pick[3]) * 1000
		case:
			latitude = 6 + 10 * pick[0]
			speed    = -4 - 4 * pick[1] // in the tropics, everything goes west
			s.depth  = -math.lerp(200.0, 600.0, pick[2])
			s.size   = math.lerp(250.0, 450.0, pick[3]) * 1000
		}
		latitude  = clamp(latitude, 2, 80) * side * math.RAD_PER_DEG
		// In turns around the planet, spread evenly to begin with. Otherwise some places would never have any.
		longitude := math.TAU * (f64(kind) * 0.61803399 + 0.3 * pick[1] + pick[2]) + speed * age / (RADIUS * math.cos(latitude))
		s.center   = direction(latitude, longitude)
		s.east, s.north = flat_axes(s.center)
		alive     := math.sin(now * math.PI)
		s.strength = alive * alive * (3 - 2 * alive)
	}
	return
}

@(private)
bell :: proc(x: f64) -> f64 { return math.exp(-x * x) }

// Pa, compared to the average.
@(private)
pressure_at :: proc(p: ^Planet, at: [3]f64) -> (pressure: f64) {
	latitude := math.to_degrees(math.asin(clamp(at.z, -1, 1))) - 5 * p.season // the belts follow the Sun
	pressure  = -300 * bell(latitude / 14) - 900 * bell((abs(latitude) - 62) / 17) + 500 * bell((abs(latitude) - 32) / 14)
	for s in p.systems {
		from     := at - s.center
		distance := linalg.dot(from, from) * RADIUS * RADIUS / (2 * s.size * s.size)
		if distance < 12 { pressure += s.depth * s.strength * math.exp(-distance) }
	}
	return
}

// Random but smooth, from about -1 to 1. `size` is that of its bumps in m. It drifts to the east.
@(private)
noise_at :: proc(p: ^Planet, at: [3]f64, size: f64, seed: int) -> (sum: f64) {
	sin, cos := math.sincos(p.time * 8 / RADIUS)
	turned   := [3]f64{at.x * cos + at.y * sin, at.y * cos - at.x * sin, at.z} * (RADIUS / size)
	corner   := [3]f64{math.floor(turned.x), math.floor(turned.y), math.floor(turned.z)}
	part     := turned - corner
	part      = part * part * (3 - 2 * part)
	c        := [3]int{int(corner.x), int(corner.y), int(corner.z)}
	for i in 0..<8 {
		o      := [3]int{i & 1, i >> 1 & 1, i >> 2}
		weight := (part.x if o.x == 1 else 1 - part.x) * (part.y if o.y == 1 else 1 - part.y) * (part.z if o.z == 1 else 1 - part.z)
		sum    += weight * random_at(c.x + o.x, c.y + o.y, (c.z + o.z) * 64 + seed)
	}
	return sum * 2 - 1
}

// What the lows do to a place, all from 0 to about 1.
@(private)
Fronts :: struct {
	front:     f64, // one is here: thick clouds, and rain or snow
	warm_side: f64, // °C, how much warmer it is on this side
	near_low:  f64,
	rising:    f64, // showers and thunderstorms
	streaks:   f64, // thin clouds, far ahead of a warm front
}

@(private)
fronts_at :: proc(p: ^Planet, at: [3]f64) -> Fronts {
	front, warm_side, near_low, rising, streaks: f64
	for s in p.systems {
		if s.depth > 0 || s.strength < 0.02 { continue }
		from := (at - s.center) * RADIUS
		if linalg.dot(from, from) > 16 * s.size * s.size { continue }
		side := math.sign(s.center.z)
		x, y := linalg.dot(from, s.east) / s.size, linalg.dot(from, s.north) / s.size * side // y towards the pole
		r    := math.sqrt(x * x + y * y)
		if s.fronts == 0 { // a group of thunderstorms
			rising += s.strength * bell(r / 1.3)
			continue
		}
		deep   := s.strength * clamp(-s.depth / 2500, 0.3, 1.2)
		around := math.atan2(x, y) // 0 is towards the pole, and a quarter turn is east
		reach  := math.smoothstep(0.1, 0.5, r) * (1 - math.smoothstep(1.6, 3.0, r))
		// The cold front bends back, as the wind takes it around the low. Seen from space, that is the comma.
		cold_at := math.PI * (0.80 + 0.22 * r)
		warm_at := math.PI * (0.50 + 0.03 * r)
		off     := proc(a, b: f64) -> f64 { return math.remainder(a - b, math.TAU) }
		cold    := off(around, cold_at) * r * s.size // m along the circle, positive is ahead of the front
		warm    := off(around, warm_at) * r * s.size
		front    += deep * reach * (bell(cold / 110_000) + 0.85 * bell((warm + 120_000) / 230_000))
		front    += deep * 0.9 * bell(r / 0.55)
		streaks  += deep * reach * bell((warm + 450_000) / 500_000)
		near_low += deep * bell(r / 1.8)
		between := math.smoothstep(-150_000, 150_000, -cold) * math.smoothstep(-200_000, 200_000, warm) // the warm air
		behind  := bell(off(around, cold_at + 0.9) / 0.8) * reach
		warm_side += deep * reach * (4 * between - 5 * behind)
		rising    += 0.6 * deep * behind // cold air over warm ground or sea
	}
	return {1 - math.exp(-1.6 * front), warm_side, near_low, rising, streaks}
}

// °C at sea level, on an average day of the season.
climate :: proc(at: [3]f64, season: f64) -> f64 {
	return 30 - 36 * math.pow(abs(at.z), 2.5) + 12 * at.z * season
}

conditions_at :: proc(p: ^Planet, at: [3]f64) -> (c: Conditions) {
	latitude := math.to_degrees(math.asin(clamp(at.z, -1, 1)))
	belt     := latitude - 5 * p.season + 9 * noise_at(p, at, 2_500_000, 4) // they are never straight
	east, north := flat_axes(at)

	// ---- Pressure and wind
	STEP :: 20_000.0 // m
	c.pressure = pressure_at(p, at)
	slope     := [2]f64{
		(pressure_at(p, linalg.normalize(at + east  * (STEP / RADIUS))) - c.pressure) / STEP,
		(pressure_at(p, linalg.normalize(at + north * (STEP / RADIUS))) - c.pressure) / STEP,
	}
	c.pressure += SEA_LEVEL_PRESSURE
	// The turning effect of the rotation, "Coriolis", is 0 at the equator. There this rule doesn't work, and there is little wind.
	TURNING :: 2 * 7.292115e-5 // 1/s
	f      := TURNING * at.z
	turns  := f / (f * f + 2.5e-5 * 2.5e-5)
	c.wind  = {-slope.y, slope.x} * turns / 1.2
	speed  := linalg.length(c.wind)
	FASTEST :: 32.0 // m/s. In sharp turns around a low, it's slower than the rule says.
	if speed > 0.01 { c.wind *= FASTEST * math.tanh(speed / FASTEST) / speed }

	fronts := fronts_at(p, at)
	front, warm_side, near_low, rising, streaks := fronts.front, fronts.warm_side, fronts.near_low, fronts.rising, fronts.streaks

	// ---- Clouds
	large  := noise_at(p, at, 900_000, 1) * 0.6 + noise_at(p, at, 350_000, 2) * 0.4
	small  := noise_at(p, at, 130_000, 3)
	high   := clamp((c.pressure - SEA_LEVEL_PRESSURE) / 1200, 0, 1) // air sinks there, which dries it
	equator := bell(belt / 9)
	wet    := 0.38 + 0.25 * equator - 0.22 * bell((abs(belt) - 24) / 9) + 0.14 * math.smoothstep(45, 65, abs(latitude))
	wet    += 0.42 * large + 0.16 * small - 0.16 * high + 0.25 * near_low + 0.2 * min(rising, 1)
	wet     = clamp(wet, 0, 0.85)
	c.unstable  = clamp(0.3 + 0.45 * equator + 0.5 * rising - 0.3 * high + 0.2 * small, 0, 1)
	c.layered   = clamp(front * 1.3 - 0.15, 0, 1)
	c.flat      = clamp(0.1 + 0.6 * high + 0.5 * large + 0.3 * math.smoothstep(50, 70, abs(latitude)) - c.unstable * 0.6, 0, 1)
	// A sky is rarely half covered: dry air has no clouds at all, and humid air quickly fills with them. Less so near the equator, where
	// they are towers with clear air in between.
	covered    := 0.92 * math.smoothstep(0.21, math.lerp(0.61, 0.85, equator), wet)
	c.cover     = math.lerp(covered, 1.0, front)
	c.thickness = math.lerp(math.lerp(500 + 1900 * c.unstable, 350.0, c.flat), 2400.0, c.layered)
	c.high      = clamp(0.1 + 0.4 * large + 0.8 * streaks + 0.3 * equator + 0.4 * front, 0, 1)
	c.visibility = math.lerp(100_000.0, 35_000.0, high) * math.lerp(1.0, 0.25, front) * (1 + 0.8 * min(rising, 1))

	// ---- Temperature
	c.temperature = climate(at, p.season) + warm_side + 2 * large
	longitude := math.atan2(at.y, at.x)
	hour      := math.mod(p.time / 3600 + longitude * 12 / math.PI + 48, 24)
	daily     := 4 * math.cos(math.TAU * (hour - 15) / 24) * (1 - 0.7 * c.cover) // the warmest at 3 in the afternoon
	c.temperature += daily

	// ---- How high the clouds start
	// Rising air gets colder, until its water condenses. The drier it was at the ground, the higher that is: 125 m for every °C that it
	// would have to cool down there to become fog. So clouds are lower in winter and in the morning, and higher on a summer afternoon.
	summer  := p.season * at.z // from about -1 to 1
	dryness := 0.7 * noise_at(p, at, 700_000, 5) + 0.3 * noise_at(p, at, 200_000, 6)
	spread  := 11 + 7 * summer - 14 * (wet - 0.45) + 13 * dryness + daily - 3 * equator + 9 * bell((abs(belt) - 24) / 9) // °C, the last one for the deserts
	heaps   := 125 * clamp(spread, 3, 30)
	// The flat ones are below a lid of warm air, which a high pushes down. In winter that is so low that they fill the valleys.
	rolls   := 1500 + 900 * dryness - 700 * high * clamp(0.5 - summer, 0, 1)
	layers  := 750 + 900 * dryness
	c.base   = clamp(math.lerp(math.lerp(heaps, rolls, c.flat), layers, c.layered), 200, 4000)
	return
}

// What weather people would tell for `at`, for those who fly there. The air itself keeps going where it was.
conditions_apply :: proc(w: ^Weather, c: Conditions, southern: bool) {
	// The ground slows down the wind and turns it. This is the opposite of `wind_at`.
	slowed      := math.ln(f64(WIND_HEIGHT) / ROUGHNESS) / math.ln(f64(FREE_HEIGHT) / ROUGHNESS)
	w.wind       = linalg.length(c.wind) * slowed
	if w.wind > 0.01 {
		from       := math.to_degrees(math.atan2(-c.wind.x, -c.wind.y))
		w.wind_from = math.mod(from + (TURN if southern else -TURN) + 360, 360)
	}
	w.gusts       = 0.7 + 0.8 * c.unstable
	w.hills       = 1
	w.thermals    = 0.5 + c.unstable
	w.temperature = c.temperature
	w.pressure    = c.pressure
	w.visibility  = c.visibility
	w.clouds      = {
		kind      = .Stratus if c.layered > 0.5 else .Stratocumulus if c.flat > 0.5 else .Cumulus,
		cover     = c.cover,
		base      = c.base,
		thickness = c.thickness,
		high      = c.high,
	}
}
