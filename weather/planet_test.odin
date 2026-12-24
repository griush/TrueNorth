package weather

import "core:math"
import "core:math/linalg"
import "core:testing"

@(test)
test_planet_wind_goes_around :: proc(t: ^testing.T) {
	p := new(Planet)
	defer free(p)
	p^ = planet_make(1_782_216_000)
	checked := 0
	for s in p.systems {
		if s.fronts == 0 || s.strength < 0.9 || s.depth > -2000 || abs(s.center.z) > 0.95 { continue }
		checked += 1
		// To the east of a low, the wind goes to the north in the northern half, and to the south in the other.
		c := conditions_at(p, linalg.normalize(s.center + s.east * (s.size / RADIUS)))
		testing.expectf(t, c.wind.y * math.sign(s.center.z) > 3, "wind east of a low: %v", c.wind)
	}
	testing.expect(t, checked > 0, "there should be a strong low somewhere")
}

// Not too far from the real numbers, over the whole planet and a few years.
@(test)
test_planet_climate :: proc(t: ^testing.T) {
	p := new(Planet)
	defer free(p)
	cover, wind, count: [3]f64 // equator, 30 degrees, 55 degrees
	fastest, coldest, hottest: f64 = 0, 100, -100
	lowest, highest: f64 = 1e9, 0
	for day in 0..<60 {
		p^ = planet_make(1_767_225_600 + f64(day) * 17.3 * DAY)
		for latitude, i in ([3]f64{4, 30, 55}) {
			for longitude in 0..<24 {
				for side in ([]f64{1, -1}) {
					c := conditions_at(p, direction(math.to_radians(latitude * side), math.to_radians(f64(longitude) * 15)))
					w: Weather
					conditions_apply(&w, c, side < 0)
					cover[i] += c.cover
					wind[i]  += w.wind
					count[i] += 1
					fastest, coldest, hottest = max(fastest, w.wind), min(coldest, c.temperature), max(hottest, c.temperature)
					lowest, highest = min(lowest, c.pressure), max(highest, c.pressure)
				}
			}
		}
	}
	cover /= count
	wind  /= count
	testing.expectf(t, cover[1] < cover[0] && cover[1] < cover[2], "the deserts should have the clearest sky: %v", cover)
	testing.expectf(t, wind[2] > wind[0] && wind[2] > 3 && wind[2] < 11, "average wind: %v", wind)
	testing.expectf(t, fastest > 10 && fastest < 25, "strongest wind: %v", fastest)
	testing.expectf(t, lowest > 94_000 && highest < 105_500, "pressure from %v to %v", lowest, highest)
	testing.expectf(t, coldest > -25 && hottest < 45, "from %v to %v degrees", coldest, hottest)
}

// `conditions_apply` turns the wind around, and `wind_at` turns it back.
@(test)
test_planet_wind_applied :: proc(t: ^testing.T) {
	c := Conditions{wind = {8, -3}}
	for southern in ([]bool{false, true}) {
		w: Weather
		conditions_apply(&w, c, southern)
		testing.expect(t, linalg.distance(wind_at(w, 1000, southern), c.wind) < 0.01)
	}
}

// Nothing may jump: neither with time nor on the way.
@(test)
test_planet_is_smooth :: proc(t: ^testing.T) {
	a, b := new(Planet), new(Planet)
	defer { free(a); free(b) }
	for i in 0..<400 {
		time := 1_767_225_600 + f64(i) * 1.37 * DAY
		a^, b^ = planet_make(time), planet_make(time + 60)
		at  := direction(math.to_radians(f64(i * 37 % 170 - 85)), f64(i))
		one := conditions_at(a, at)
		for two in ([]Conditions{conditions_at(b, at), conditions_at(a, linalg.normalize(at + [3]f64{0.0001, 0, 0.0001}))}) {
			testing.expectf(t, abs(two.cover - one.cover) < 0.03 && abs(two.pressure - one.pressure) < 30, "%v became %v", one, two)
			testing.expectf(t, linalg.distance(two.wind, one.wind) < 0.6 && abs(two.temperature - one.temperature) < 0.3, "%v became %v", one, two)
		}
	}
}

// Real skies are mostly clear or mostly gray, and not half covered every day.
@(test)
test_clear_days :: proc(t: ^testing.T) {
	Case :: struct { name: string, latitude, longitude, clear_low, clear_high, gray_low, gray_high: f64 }
	for c in ([]Case{
		{"Pyrenees", 42.5, 1,  0.2, 0.55, 0.08, 0.35},
		{"Norway",   62,   7,  0,   0.2,  0.4,  0.8},
		{"Sahara",   24,   10, 0.6, 1,    0,    0.1},
	}) {
		DAYS :: 1000
		clear, gray: f64
		for i in 0..<DAYS {
			p := planet_make((f64(i) * 9.13 + 16000.5) * DAY)
			cover := conditions_at(&p, direction(math.to_radians(c.latitude), math.to_radians(c.longitude))).cover
			if cover < 0.15 { clear += 1.0 / DAYS }
			if cover > 0.8  { gray  += 1.0 / DAYS }
		}
		testing.expectf(t, clear > c.clear_low && clear < c.clear_high, "%s: %.0f%% of the days are clear", c.name, clear * 100)
		testing.expectf(t, gray  > c.gray_low  && gray  < c.gray_high,  "%s: %.0f%% of the days are gray",  c.name, gray * 100)
	}
}

// Clouds start low on some days and high on others, and higher in summer than in winter.
@(test)
test_cloud_heights :: proc(t: ^testing.T) {
	at := direction(math.to_radians(42.5), math.to_radians(1.0))
	low, high, days, winter, winters, summer, summers: f64
	for i in 0..<2000 {
		p := planet_make((f64(i) * 9.13 + 16000.5) * DAY)
		c := conditions_at(&p, at)
		if c.cover < 0.15 { continue }
		days += 1
		if c.base < 1000 { low  += 1 }
		if c.base > 2000 { high += 1 }
		if p.season < -0.5 { winter += c.base; winters += 1 }
		if p.season >  0.5 { summer += c.base; summers += 1 }
	}
	testing.expectf(t, low / days > 0.1 && high / days > 0.1, "%.0f%% start low, and %.0f%% high", low / days * 100, high / days * 100)
	testing.expectf(t, summer / summers > winter / winters + 300, "summer %.0f m, winter %.0f m", summer / summers, winter / winters)
}
