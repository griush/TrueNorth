package weather

import "core:math"

/*
Snow line elevation for any location. It has two components:

	Seasonal snowpack: accumulates in winter and melts in summer. Follows climatology, with a small correction for the recent temperature.
	Fresh snow:        a degree-day model integrated over the weather of the last days, with accumulation in fronts and melt above 0 °C.
*/
Snow :: struct {
	turn: int, // index of the last STEP included
	past: [STEPS]Planet, // oldest first
}

@(private) STEP  :: 43200 // s
@(private) STEPS :: 20    // 10 days in total

LAPSE :: 0.0065 // K/m, temperature lapse rate

snow_turn :: proc(time: f64) -> int { return int(math.floor(time / STEP)) }

snow_make :: proc(s: ^Snow, time: f64) {
	s.turn = snow_turn(time)
	for &p, i in s.past { p = planet_make(f64(s.turn - STEPS + 1 + i) * STEP) }
}

// 1 at the maximum snowpack in the north, -1 at that in the south, about 6 weeks after the winter solstice due to accumulation.
snow_season :: proc(time: f64) -> f64 {
	FEBRUARY_5TH :: 35 * DAY // Unix time
	return math.cos((time - FEBRUARY_5TH) / (365.2425 * DAY) * math.TAU)
}

/*
Climatological snow line in m. An empirical model, fitted to reference values:

	Pyrenees   (43 N):  1600 m in February, only the highest summits in August
	Alps       (47 N):  1000 m in February, 3200 m in August
	Svalbard   (78 N):  sea level in February, 700 m in August
	Kilimanjaro (3 S):  4600 m year-round
*/
@(private)
old_snow_line :: proc(at: [3]f64, season: f64) -> f64 {
	// Lower amplitude than air temperature, due to the inertia of accumulation and melt.
	temperature := 30 - 36 * math.pow(abs(at.z), 2.5) - 9 * at.z * season

	// Lack of precipitation raises the snow line in the subtropics, around 25 degrees. In summer this band shifts poleward, and includes the
	// Mediterranean.
	latitude := math.to_degrees(math.asin(min(abs(at.z), 1)))
	winter   := season if at.z > 0 else -season
	return temperature / LAPSE + 1500 * bell((latitude - (25 - 5 * winter)) / 9)
}

// m MSL. Negative values correspond to snow at all elevations.
snow_line :: proc(s: ^Snow, at: [3]f64) -> f64 {
	LEVELS :: 16
	HEIGHT :: 250.0 // m, elevation step
	MELTS  :: 4.0   // mm water equivalent per degree-day above 0 °C
	FRONT  :: 14.0  // mm of precipitation per day in a front
	SHOWER :: 4.0
	ENOUGH :: 3.0   // mm water equivalent, about 3 cm of snow, for full ground coverage

	depths: [LEVELS]f64 // mm water equivalent
	warmer: f64
	for &p in s.past {
		fronts := fronts_at(&p, at)
		warmer += fronts.warm_side / STEPS
		falls  := (FRONT * fronts.front + SHOWER * min(fronts.rising, 1)) * STEP / DAY
		ground := climate(at, p.season) + fronts.warm_side
		for &d, i in depths {
			t := ground - LAPSE * HEIGHT * f64(i)
			d += falls * (1 - math.smoothstep(0.0, 2.0, t)) // mixed precipitation in between
			d  = max(d - MELTS * max(t, 0) * STEP / DAY, 0)
		}
	}
	line := old_snow_line(at, snow_season(f64(s.turn) * STEP)) + 0.5 * warmer / LAPSE
	if depths[0] >= ENOUGH { return min(line, -500) }
	for i in 1..<LEVELS {
		if depths[i] >= ENOUGH {
			return min(line, HEIGHT * (f64(i - 1) + (ENOUGH - depths[i - 1]) / (depths[i] - depths[i - 1])))
		}
	}
	return line
}
