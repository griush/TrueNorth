package weather

import "core:math"

/*
Where there is snow on the ground: above which height, for any place. It has two parts:

	Old snow:   piles up during the whole winter and melts during the summer. That follows from the climate, and only moves a bit with
	            how warm the last days were.
	Fresh snow: we look at the weather of the last days, one after the other. Fronts bring snow where it's cold enough, and it melts
	            again where it isn't.
*/
Snow :: struct {
	turn: int, // number of the last STEP that is in it
	past: [STEPS]Planet, // the oldest first
}

@(private) STEP  :: 43200 // s
@(private) STEPS :: 20    // so 10 days

LAPSE :: 0.0065 // K/m, how much colder it gets with height

snow_turn :: proc(time: f64) -> int { return int(math.floor(time / STEP)) }

snow_make :: proc(s: ^Snow, time: f64) {
	s.turn = snow_turn(time)
	for &p, i in s.past { p = planet_make(f64(s.turn - STEPS + 1 + i) * STEP) }
}

// From 1, when there is most snow in the north, to -1, when there is most in the south. That is about 6 weeks
// after the shortest day, as snow piles up during the whole winter.
snow_season :: proc(time: f64) -> f64 {
	FEBRUARY_5TH :: 35 * DAY // since January 1st, 1970
	return math.cos((time - FEBRUARY_5TH) / (365.2425 * DAY) * math.TAU)
}

/*
The height in m where snow starts in a normal year. A simple model, with numbers chosen to match real mountains:

	Pyrenees   (43 N):  1600 m in February, and only the highest summits in August
	Alps       (47 N):  1000 m in February, 3200 m in August
	Svalbard   (78 N):  down to the sea in February, 700 m in August
	Kilimanjaro (3 S):  4600 m, all year
*/
@(private)
old_snow_line :: proc(at: [3]f64, season: f64) -> f64 {
	// Snow takes long to pile up and melt, so this swings less than the air does.
	temperature := 30 - 36 * math.pow(abs(at.z), 2.5) - 9 * at.z * season

	// Snow also has to fall. Around 25 degrees from the equator it's dry: that's where most deserts are. In
	// summer this belt is closer to the pole, and reaches the Mediterranean.
	latitude := math.to_degrees(math.asin(min(abs(at.z), 1)))
	winter   := season if at.z > 0 else -season
	return temperature / LAPSE + 1500 * bell((latitude - (25 - 5 * winter)) / 9)
}

// In m above the sea. It can be below 0: then there is snow everywhere.
snow_line :: proc(s: ^Snow, at: [3]f64) -> f64 {
	LEVELS :: 16
	HEIGHT :: 250.0 // m between them
	MELTS  :: 4.0   // mm of water, for each day and degree above 0
	FRONT  :: 14.0  // mm of water that falls from one in a day
	SHOWER :: 4.0
	ENOUGH :: 3.0   // mm of water, or about 3 cm of snow, to hide the grass

	depths: [LEVELS]f64 // mm of water
	warmer: f64
	for &p in s.past {
		fronts := fronts_at(&p, at)
		warmer += fronts.warm_side / STEPS
		falls  := (FRONT * fronts.front + SHOWER * min(fronts.rising, 1)) * STEP / DAY
		ground := climate(at, p.season) + fronts.warm_side
		for &d, i in depths {
			t := ground - LAPSE * HEIGHT * f64(i)
			d += falls * (1 - math.smoothstep(0.0, 2.0, t)) // between those, it's a mix of rain and snow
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
