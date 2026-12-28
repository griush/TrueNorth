package astronomy

import "core:math"
import "core:math/linalg"
import "core:testing"
import "../earth"

// Reference values are the worked examples in Meeus, Astronomical Algorithms, unless noted otherwise.

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s: got %.6f, expected %.6f (+- %.6f)", what, value, expected, tolerance, loc = loc)
}

@(private="file")
degrees :: proc(radians: f64) -> f64 {
	return math.mod(math.mod(radians / DEG, 360) + 360, 360)
}

@(test)
earth_rotation :: proc(t: ^testing.T) {
	// 1987 April 10, 0:00 UT
	near(t, degrees(sidereal_angle(545011200)), 197.693195, 0.00001, "sidereal angle")
}

@(test)
moon_example :: proc(t: ^testing.T) {
	// 1992 April 12, 0:00
	longitude, latitude, distance := moon_ecliptic(-0.077221081451)
	near(t, degrees(longitude), 133.162655, 0.0001, "longitude")
	near(t, latitude / DEG, -3.229126, 0.0001, "latitude")
	near(t, distance / 1000, 368409.7, 0.1, "distance in km")
}

@(test)
sun_example :: proc(t: ^testing.T) {
	// 1992 October 13, 0:00
	longitude, distance := sun_ecliptic(-0.072183436)
	near(t, degrees(longitude), 199.901643, 0.0005, "longitude") // the reference includes nutation, which is not modeled
	near(t, distance / ASTRONOMICAL_UNIT, 0.99766, 0.00005, "distance")
}

@(test)
precession_example :: proc(t: ^testing.T) {
	// Theta Persei: proper motion and precession from J2000 to 2028 November 13.19
	ra, dec := 41.054063 * DEG, 49.227750 * DEG
	star := precession(1857616416) * [3]f64{math.cos(dec) * math.cos(ra), math.cos(dec) * math.sin(ra), math.sin(dec)}
	near(t, degrees(math.atan2(star.y, star.x)), 41.547214, 0.0005, "right ascension")
	near(t, math.asin(star.z) / DEG, 49.348483, 0.0005, "declination")
}

@(test)
sun_is_where_it_should_be :: proc(t: ^testing.T) {
	// June solstice, 2024 June 20 20:51 UTC: the subsolar point is on the Tropic of Cancer.
	near(t, math.asin(linalg.normalize(sun_position(1718916660)).z) / DEG, 23.44, 0.01, "declination in June")
	// Noon UTC near the December solstice: the subsolar point is close to longitude 0.
	sun := sun_position(1734782400) // 2024 December 21 12:00 UTC
	near(t, math.atan2(sun.y, sun.x) / DEG, 0, 1, "subsolar longitude")
}

// From JPL Horizons: angular separation of the Sun and the Moon as seen from three locations in Catalonia. Totality requires less than 31
// arcseconds, which includes Reus and Lleida, but not Barcelona.
@(test)
eclipse_of_2026 :: proc(t: ^testing.T) {
	EXAMPLES := [?]struct{name: string, latitude, longitude: f64, time: Time, apart: f64}{
		{"Barcelona", 41.39, 2.17, 1786559340, 38.3}, // August 12, 18:29 UTC
		{"Reus",      41.12, 1.25, 1786559400, 24.1},
		{"Lleida",    41.62, 0.62, 1786559340, 32.8},
		{"Lleida",    41.62, 0.62, 1786559580, 134.3},
	}
	for example in EXAMPLES {
		viewer    := earth.position(earth.location_degrees(example.latitude, example.longitude, 20))
		sun, moon := linalg.normalize(sun_position(example.time) - viewer), linalg.normalize(moon_position(example.time) - viewer)
		near(t, math.asin(linalg.length(linalg.cross(sun, moon))) / DEG * 3600, example.apart, 8, example.name)
	}
}

// The total lunar eclipse of 2026 March 3, with published contact times. These assume an umbra enlarged by about 1% due to the atmosphere.
@(test)
lunar_eclipse_of_2026 :: proc(t: ^testing.T) {
	// Depth of the lunar limb inside the umbra, for the trailing or the leading edge.
	EXAMPLES := [?]struct{name: string, time: Time, side: f64}{
		{"starts",       1772531400, -1}, // 9:50:00 UTC
		{"total starts", 1772535866,  1}, // 11:04:26
		{"total ends",   1772539365,  1}, // 12:02:45
		{"ends",         1772543830, -1}, // 13:17:10
	}
	for example in EXAMPLES {
		shadow, ok := earth_shadow(example.time)
		testing.expect(t, ok, example.name)
		near(t, linalg.length(shadow.moon) + example.side * MOON_RADIUS, shadow.umbra, 100_000, example.name)
	}
	_, march := earth_shadow(1772553600) // 16:00, after the end of the penumbral phase
	_, june  := earth_shadow(1782208800) // half Moon
	testing.expect(t, !march && !june, "no eclipse expected")
}

@(test)
moon_shows_the_right_side :: proc(t: ^testing.T) {
	// From JPL Horizons, at 0:00 UTC: selenographic coordinates of the sub-Earth and subsolar points.
	EXAMPLES := [?]struct{time: Time, earth, sun: [2]f64}{
		{1768435200, {-0.351089,  6.701951}, {222.495983, -1.136010}}, // 2026 January 15
		{1782086400, { 7.252801,  3.295065}, { 96.160648,  1.364749}}, // 2026 June 22
		{1790985600, { 1.035871, -5.564965}, {278.469534, -1.031123}}, // 2026 October 3
	}
	place :: proc(time: Time, direction: [3]f64) -> [2]f64 {
		d := linalg.quaternion256_mul_vector3(conj(moon_orientation(time)), linalg.normalize(direction))
		return {math.atan2(d.y, d.x) / DEG, math.asin(d.z) / DEG}
	}
	for example in EXAMPLES {
		moon  := moon_position(example.time)
		earth := place(example.time, -moon)
		sun   := place(example.time, sun_position(example.time) - moon)
		near(t, earth.x, example.earth.x, 0.1, "sub-Earth longitude")
		near(t, earth.y, example.earth.y, 0.1, "sub-Earth latitude")
		near(t, math.mod(sun.x + 360, 360), example.sun.x, 0.1, "subsolar longitude")
		near(t, sun.y, example.sun.y, 0.1, "subsolar latitude")
	}
}
