package weather

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s: %v instead of %v", what, value, expected, loc = loc)
}

@(test)
test_standard_air :: proc(t: ^testing.T) {
	for v in ([][3]f64{{0, 1.225, 101_325}, {5000, 0.7361, 54_020}, {15_000, 0.1937, 12_045}}) { // from the tables
		_, pressure, density := state_at(NORMAL, v.x)
		near(t, density,  v.y, 0.001, "density")
		near(t, pressure, v.z, 5, "pressure")
	}
	hot := NORMAL
	hot.temperature = 35
	_, _, density := state_at(hot, 0)
	near(t, density, 1.145, 0.002, "density at 35 degrees")
	near(t, density_height(density), 700, 40, "density altitude")
}

@(test)
test_wind :: proc(t: ^testing.T) {
	w := Weather{wind = 10, wind_from = 90}
	low := wind_at(w, 10, false)
	near(t, low.x, -10, 0.01, "wind from the east goes to the west")
	near(t, low.y, 0,   0.01, "and not north")
	testing.expect(t, linalg.length(wind_at(w, 2, false)) < 8)
	high := wind_at(w, 2000, false)
	near(t, linalg.length(high), 17, 1, "speed high up")
	testing.expect(t, high.y > 0, "from further south: it turns clockwise")
	testing.expect(t, wind_at(w, 2000, true).y < 0, "and the other way in the south")
}

// Over a landscape of cosine waves, the exact answer is known.
@(test)
test_flow_over_hills :: proc(t: ^testing.T) {
	WAVE   :: 3000.0
	HEIGHT :: 60.0
	K      :: math.TAU / WAVE
	for above in ([]f64{100, 300, 800}) {
		for x in ([]f64{0, 500, 750, 1200}) {
			land: [FLOW_SAMPLES]f64
			for d, i in flow_distances(above) { land[i] = HEIGHT * math.cos(K * (x + d)) }
			flow  := flow_over(land, above)
			fades := HEIGHT * K * math.exp(-K * above)
			near(t, flow.up,     -fades * math.sin(K * x), 0.015, "up")
			near(t, flow.faster,  fades * math.cos(K * x), 0.015, "faster")
		}
	}
	flat: [FLOW_SAMPLES]f64 = 500
	flow := flow_over(flat, 200)
	near(t, flow.up, 0, 1e-9, "up over flat land")
	near(t, flow.faster, 0, 1e-9, "faster over flat land")
}

@(test)
test_turbulence_strength :: proc(t: ^testing.T) {
	// Fly far, and see how much the air differs from the average.
	sum, square: [3]f64
	COUNT :: 40_000
	for i in 0..<COUNT {
		gust, _ := turbulence({f64(i) * 40, f64(i) * 13, 400}, 400, 1.5)
		sum    += gust
		square += gust * gust
	}
	for i in 0..<3 {
		near(t, sum[i] / COUNT, 0, 0.1, "average")
		near(t, math.sqrt(square[i] / COUNT), 1.5, 0.35, "strength")
	}
}

// The spectrum says how alike the air is at two places. For Dryden, along the direction of the wind, that's exp(-distance / size).
@(test)
test_turbulence_size :: proc(t: ^testing.T) {
	SIZE  :: 1000 * 0.3048
	COUNT :: 20_000
	for distance in ([]f64{100, 300, 600}) {
		product, square: f64
		for way in ([][3]f64{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}) {
			for i in 0..<COUNT {
				place := [3]f64{f64(i) * 37, f64(i) * 11, f64(i) * 23}
				a, _ := turbulence(place, 400, 1)
				b, _ := turbulence(place + way * distance, 400, 1)
				product += linalg.dot(a, way) * linalg.dot(b, way)
				square  += linalg.dot(a, way) * linalg.dot(a, way)
			}
		}
		near(t, product / square, math.exp(-distance / SIZE), 0.12, "how alike")
	}
}

@(test)
test_change :: proc(t: ^testing.T) {
	w := NORMAL
	w.wind, w.drift = 12, {345, -678}
	s := Surroundings{place = {1000, 2000, 700}, height = 700, above = 200, sun = 0.8, land = 1}
	air := air_at(w, s)
	for i in 0..<3 {
		further := s
		further.place[i] += 0.5
		if i == 2 { further.above += 0.5 }
		there := air_at(w, further)
		for j in 0..<3 { near(t, (there.velocity[j] - air.velocity[j]) / 0.5, air.change[j, i], 0.01, "change") }
	}
}

@(test)
test_thermals :: proc(t: ^testing.T) {
	w := NORMAL
	s := Surroundings{above = 500, sun = 0.9, land = 1}
	highest, sum := 0.0, 0.0
	SIDE :: 300
	for i in 0..<SIDE * SIDE {
		up := thermal_at(w, s, {f64(i % SIDE), f64(i / SIDE)} * 60)
		highest = max(highest, up)
		sum    += up
	}
	testing.expectf(t, highest > 1.5 && highest < 6, "strongest thermal: %v m/s", highest)
	near(t, sum / (SIDE * SIDE), 0, 0.03, "as much air goes up as down")

	s.sun = -0.2
	near(t, thermal_at(w, s, {500, 500}), 0, 0, "at night")
}

@(test)
test_thermals_and_clouds :: proc(t: ^testing.T) {
	strongest :: proc(w: Weather, height: f64) -> (up: f64) {
		s := Surroundings{height = height, above = height, sun = 0.9, land = 1}
		for i in 0..<10_000 { up = max(up, thermal_at(w, s, {f64(i % 100), f64(i / 100)} * 100)) }
		return
	}
	w := NORMAL
	w.clouds.base = 2500
	testing.expect(t, strongest(w, 2200) > 0.2, "thermals go up to the cumulus")
	testing.expect(t, strongest(w, 2900) > strongest(w, 2300), "it goes up faster inside of them")
	testing.expect(t, strongest(w, 2500 + w.clouds.thickness) == 0, "and not further than their top")

	gray := NORMAL
	gray.clouds = {kind = .Stratus, cover = 1, base = 1500, thickness = 800}
	testing.expect(t, strongest(gray, 500) < 0.3 * strongest(NORMAL, 500), "without sun on the ground there is little to rise")
}

// Under the cumulus of the oceans the air rises too: slower than over land, but also at night.
@(test)
test_thermals_over_the_sea :: proc(t: ^testing.T) {
	strongest :: proc(w: Weather, height, sun, land: f64) -> (up: f64) {
		s := Surroundings{height = height, above = height, sun = sun, land = land}
		for i in 0..<10_000 { up = max(up, thermal_at(w, s, {f64(i % 100), f64(i / 100)} * 100)) }
		return
	}
	below, inside := strongest(NORMAL, 700, 0.9, 0), strongest(NORMAL, 1750, 0.9, 0)
	testing.expectf(t, below  > 0.5 && below  < 2, "below the clouds: %.1f m/s", below)
	testing.expectf(t, inside > below && inside < 4, "inside of them: %.1f m/s", inside)
	testing.expect(t, below < 0.6 * strongest(NORMAL, 700, 0.9, 1), "it's slower than over land")
	near(t, strongest(NORMAL, 700, -0.5, 0), below, 1e-9, "at night")

	clear := NORMAL
	clear.clouds.cover = 0
	testing.expect(t, strongest(clear, 700, 0.9, 0) == 0, "nothing rises from the sea on a clear day")
}
