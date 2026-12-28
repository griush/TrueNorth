package weather

import "core:math"
import "core:math/linalg"

/*
Procedural global weather. Not a forecast, but consistent with large-scale meteorology:

	Zonal bands: ascending air at the equator (ITCZ) with convective clouds, and descending air at the subtropical ridge near 30 degrees, where most
	             deserts are. The pressure is low at the equator and at 60 degrees, and high in between.
	Systems:     cyclones and anticyclones of about 1000 km travel along these bands, with a life cycle of about a week.
	Wind:        geostrophic balance of the pressure gradient and the Coriolis force, so it follows from the pressure field.
	Fronts:      in extratropical cyclones, warm air is lifted over cold air, which causes most clouds and precipitation outside of the tropics.

The state is a pure function of time and a fixed random seed, without integration. It is therefore deterministic, and can be evaluated at any single
point. Locations are unit vectors from the center of the Earth, with z towards the north pole.
*/
Planet :: struct {
	time:    f64, // s, Unix time
	season:  f64, // 1 at the peak of the northern summer, -1 at that of the southern one
	systems: [SYSTEMS]System,
}

// Large-scale weather at a location.
Conditions :: struct {
	pressure:    f64,    // Pa, MSL
	wind:        [2]f64, // m/s, east and north, in the free atmosphere
	temperature: f64,    // °C, MSL
	cover:       f64,    // 0 to 1, low cloud cover
	layered:     f64,    // 0 to 1, stratus fraction
	flat:        f64,    // 0 to 1, stratocumulus fraction of the remainder
	thickness:   f64,    // m
	base:        f64,    // m above the surrounding lowlands
	high:        f64,    // 0 to 1, cirrus cover
	visibility:  f64,    // m
	unstable:    f64,    // 0 to 1, convective instability. Increases cumulus height and gusts.
}

@(private)
System :: struct {
	center, east, north: [3]f64,
	depth:    f64, // Pa, negative for a cyclone
	size:     f64, // m
	strength: f64, // 0 to 1, life cycle amplitude
	fronts:   f64, // 0 to 1
}

@(private) RADIUS   :: 6_371_000.0 // m
@(private) DAY      :: 86400.0
@(private) LOWS     :: 9 // per hemisphere
@(private) HIGHS    :: 6
@(private) TROPICAL :: 6 // tropical disturbances
@(private) SYSTEMS  :: 2 * (LOWS + HIGHS + TROPICAL)

@(private)
random_at :: proc(a, b, c: int) -> f64 {
	h := u32(a) * 0x8DA6B343 + u32(b) * 0xD8163841 + u32(c) * 0xCB1AB31F
	h  = (h ~ (h >> 15)) * 0x2C1B3C6D
	h  = (h ~ (h >> 12)) * 0x297A2D39
	return f64((h ~ (h >> 15)) & 0xFFFFFF) / 0x1000000
}

// Unit vector from the center of the Earth. In radians.
direction :: proc(latitude, longitude: f64) -> [3]f64 {
	sin_lat, cos_lat := math.sincos(latitude)
	sin_lon, cos_lon := math.sincos(longitude)
	return {cos_lat * cos_lon, cos_lat * sin_lon, sin_lat}
}

@(private)
flat_axes :: proc(at: [3]f64) -> (east, north: [3]f64) {
	east  = linalg.normalize0([3]f64{-at.y, at.x, 0})
	if east == 0 { east = {0, 1, 0} } // singularity at the poles
	return east, linalg.cross(at, east)
}

// Evaluates the pressure systems at a point in time, for repeated use by `conditions_at`.
planet_make :: proc(time: f64) -> (p: Planet) {
	p.time   = time
	year    := math.mod(time / DAY, 365.2425) / 365.2425
	p.season = math.cos(math.TAU * (year - 0.57)) // peak at the end of July, due to thermal inertia

	for &s, i in p.systems {
		kind := i % (LOWS + HIGHS + TROPICAL)
		side := 1.0 if i < SYSTEMS / 2 else -1.0
		life := (4 + 5 * random_at(i, 0, 1)) * DAY
		turn, now := math.modf(time / life + random_at(i, 0, 2))
		n    := int(turn)
		age  := (now - 0.5) * life // s, relative to the peak
		pick := [4]f64{random_at(i, n, 3), random_at(i, n, 4), random_at(i, n, 5), random_at(i, n, 6)}
		winter := 0.5 - 0.5 * p.season * side // in winter, cyclones are stronger and the bands shift towards the equator

		latitude, speed: f64 // degrees, and m/s eastward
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
			speed    = -4 - 4 * pick[1] // trade winds: tropical systems move westward
			s.depth  = -math.lerp(200.0, 600.0, pick[2])
			s.size   = math.lerp(250.0, 450.0, pick[3]) * 1000
		}
		latitude  = clamp(latitude, 2, 80) * side * math.RAD_PER_DEG
		// Stratified initial longitudes, for uniform coverage.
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

// Pa, deviation from the mean.
@(private)
pressure_at :: proc(p: ^Planet, at: [3]f64) -> (pressure: f64) {
	latitude := math.to_degrees(math.asin(clamp(at.z, -1, 1))) - 5 * p.season // the bands follow the subsolar latitude
	pressure  = -300 * bell(latitude / 14) - 900 * bell((abs(latitude) - 62) / 17) + 500 * bell((abs(latitude) - 32) / 14)
	for s in p.systems {
		from     := at - s.center
		distance := linalg.dot(from, from) * RADIUS * RADIUS / (2 * s.size * s.size)
		if distance < 12 { pressure += s.depth * s.strength * math.exp(-distance) }
	}
	return
}

// Smooth noise, about -1 to 1. `size` is the feature size in m. Advected eastward.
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

// Influence of the cyclones on a location, all from 0 to about 1.
@(private)
Fronts :: struct {
	front:     f64, // frontal cloud and precipitation
	warm_side: f64, // °C, temperature anomaly in the warm sector
	near_low:  f64,
	rising:    f64, // convective precipitation
	streaks:   f64, // cirrus ahead of a warm front
}

@(private)
fronts_at :: proc(p: ^Planet, at: [3]f64) -> Fronts {
	front, warm_side, near_low, rising, streaks: f64
	for s in p.systems {
		if s.depth > 0 || s.strength < 0.02 { continue }
		from := (at - s.center) * RADIUS
		if linalg.dot(from, from) > 16 * s.size * s.size { continue }
		side := math.sign(s.center.z)
		x, y := linalg.dot(from, s.east) / s.size, linalg.dot(from, s.north) / s.size * side // y is poleward
		r    := math.sqrt(x * x + y * y)
		if s.fronts == 0 { // tropical convective cluster
			rising += s.strength * bell(r / 1.3)
			continue
		}
		deep   := s.strength * clamp(-s.depth / 2500, 0.3, 1.2)
		around := math.atan2(x, y) // 0 is poleward, and a quarter turn is east
		reach  := math.smoothstep(0.1, 0.5, r) * (1 - math.smoothstep(1.6, 3.0, r))
		// The cold front trails along a spiral, which gives the comma shape in satellite imagery.
		cold_at := math.PI * (0.80 + 0.22 * r)
		warm_at := math.PI * (0.50 + 0.03 * r)
		off     := proc(a, b: f64) -> f64 { return math.remainder(a - b, math.TAU) }
		cold    := off(around, cold_at) * r * s.size // m along the arc, positive ahead of the front
		warm    := off(around, warm_at) * r * s.size
		front    += deep * reach * (bell(cold / 110_000) + 0.85 * bell((warm + 120_000) / 230_000))
		front    += deep * 0.9 * bell(r / 0.55)
		streaks  += deep * reach * bell((warm + 450_000) / 500_000)
		near_low += deep * bell(r / 1.8)
		between := math.smoothstep(-150_000, 150_000, -cold) * math.smoothstep(-200_000, 200_000, warm) // warm sector
		behind  := bell(off(around, cold_at + 0.9) / 0.8) * reach
		warm_side += deep * reach * (4 * between - 5 * behind)
		rising    += 0.6 * deep * behind // cold air mass over a warmer surface
	}
	return {1 - math.exp(-1.6 * front), warm_side, near_low, rising, streaks}
}

// °C MSL, seasonal mean.
climate :: proc(at: [3]f64, season: f64) -> f64 {
	return 30 - 36 * math.pow(abs(at.z), 2.5) + 12 * at.z * season
}

conditions_at :: proc(p: ^Planet, at: [3]f64) -> (c: Conditions) {
	latitude := math.to_degrees(math.asin(clamp(at.z, -1, 1)))
	belt     := latitude - 5 * p.season + 9 * noise_at(p, at, 2_500_000, 4) // with irregular boundaries
	east, north := flat_axes(at)

	// ---- Pressure and wind
	STEP :: 20_000.0 // m
	c.pressure = pressure_at(p, at)
	slope     := [2]f64{
		(pressure_at(p, linalg.normalize(at + east  * (STEP / RADIUS))) - c.pressure) / STEP,
		(pressure_at(p, linalg.normalize(at + north * (STEP / RADIUS))) - c.pressure) / STEP,
	}
	c.pressure += SEA_LEVEL_PRESSURE
	// The Coriolis parameter vanishes at the equator, so geostrophic balance is not applicable there.
	TURNING :: 2 * 7.292115e-5 // 1/s
	f      := TURNING * at.z
	turns  := f / (f * f + 2.5e-5 * 2.5e-5)
	c.wind  = {-slope.y, slope.x} * turns / 1.2
	speed  := linalg.length(c.wind)
	FASTEST :: 32.0 // m/s. Limited, as gradient wind around a cyclone is subgeostrophic.
	if speed > 0.01 { c.wind *= FASTEST * math.tanh(speed / FASTEST) / speed }

	fronts := fronts_at(p, at)
	front, warm_side, near_low, rising, streaks := fronts.front, fronts.warm_side, fronts.near_low, fronts.rising, fronts.streaks

	// ---- Clouds
	large  := noise_at(p, at, 900_000, 1) * 0.6 + noise_at(p, at, 350_000, 2) * 0.4
	small  := noise_at(p, at, 130_000, 3)
	high   := clamp((c.pressure - SEA_LEVEL_PRESSURE) / 1200, 0, 1) // drying by subsidence
	equator := bell(belt / 9)
	wet    := 0.38 + 0.25 * equator - 0.22 * bell((abs(belt) - 24) / 9) + 0.14 * math.smoothstep(45, 65, abs(latitude))
	wet    += 0.42 * large + 0.16 * small - 0.16 * high + 0.25 * near_low + 0.2 * min(rising, 1)
	wet     = clamp(wet, 0, 0.85)
	c.unstable  = clamp(0.3 + 0.45 * equator + 0.5 * rising - 0.3 * high + 0.2 * small, 0, 1)
	c.layered   = clamp(front * 1.3 - 0.15, 0, 1)
	c.flat      = clamp(0.1 + 0.6 * high + 0.5 * large + 0.3 * math.smoothstep(50, 70, abs(latitude)) - c.unstable * 0.6, 0, 1)
	// Cloud cover has a bimodal distribution, as humid air saturates quickly. Less pronounced in the tropics, where convection dominates.
	covered    := 0.92 * math.smoothstep(0.21, math.lerp(0.61, 0.85, equator), wet)
	c.cover     = math.lerp(covered, 1.0, front)
	c.thickness = math.lerp(math.lerp(500 + 1900 * c.unstable, 350.0, c.flat), 2400.0, c.layered)
	c.high      = clamp(0.1 + 0.4 * large + 0.8 * streaks + 0.3 * equator + 0.4 * front, 0, 1)
	c.visibility = math.lerp(100_000.0, 35_000.0, high) * math.lerp(1.0, 0.25, front) * (1 + 0.8 * min(rising, 1))

	// ---- Temperature
	c.temperature = climate(at, p.season) + warm_side + 2 * large
	longitude := math.atan2(at.y, at.x)
	hour      := math.mod(p.time / 3600 + longitude * 12 / math.PI + 48, 24)
	daily     := 4 * math.cos(math.TAU * (hour - 15) / 24) * (1 - 0.7 * c.cover) // maximum at 15:00
	c.temperature += daily

	// ---- Cloud base
	// Lifting condensation level: 125 m per °C of dew point spread at the surface. The spread is smaller in winter and in the morning, and larger on
	// summer afternoons.
	summer  := p.season * at.z // about -1 to 1
	dryness := 0.7 * noise_at(p, at, 700_000, 5) + 0.3 * noise_at(p, at, 200_000, 6)
	spread  := 11 + 7 * summer - 14 * (wet - 0.45) + 13 * dryness + daily - 3 * equator + 9 * bell((abs(belt) - 24) / 9) // °C, the last term is for deserts
	heaps   := 125 * clamp(spread, 3, 30)
	// Stratiform clouds are capped by a subsidence inversion, which is low in winter and causes valley fog.
	rolls   := 1500 + 900 * dryness - 700 * high * clamp(0.5 - summer, 0, 1)
	layers  := 750 + 900 * dryness
	c.base   = clamp(math.lerp(math.lerp(heaps, rolls, c.flat), layers, c.layered), 200, 4000)
	return
}

// Local weather at `at`, as reported by a ground station. Advection of the air mass is preserved.
conditions_apply :: proc(w: ^Weather, c: Conditions, southern: bool) {
	// Surface friction reduces and backs the wind. Inverse of `wind_at`.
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
