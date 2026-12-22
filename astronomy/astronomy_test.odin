package astronomy

import "core:math"
import "core:math/linalg"
import "core:testing"

// Expected values are the worked examples in Meeus, Astronomical Algorithms, unless noted otherwise.

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s is %.6f, but should be %.6f (+- %.6f)", what, value, expected, tolerance, loc = loc)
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
	near(t, degrees(longitude), 133.162655, 0.02, "longitude")
	near(t, latitude / DEG, -3.229126, 0.02, "latitude")
	near(t, distance / 1000, 368409.7, 50, "distance in km")
}

@(test)
sun_example :: proc(t: ^testing.T) {
	// 1992 October 13, 0:00
	longitude, distance := sun_ecliptic(-0.072183436)
	near(t, degrees(longitude), 199.90895, 0.005, "longitude")
	near(t, distance / ASTRONOMICAL_UNIT, 0.99766, 0.00005, "distance")
}

@(test)
precession_example :: proc(t: ^testing.T) {
	// The star Theta Persei from 2000 to 2028 November 13.19
	ra, dec := 41.054063 * DEG, 49.227750 * DEG
	star := precession(1857616416) * [3]f64{math.cos(dec) * math.cos(ra), math.cos(dec) * math.sin(ra), math.sin(dec)}
	near(t, degrees(math.atan2(star.y, star.x)), 41.547214, 0.0005, "right ascension")
	near(t, math.asin(star.z) / DEG, 49.348483, 0.0005, "declination")
}

@(test)
sun_is_where_it_should_be :: proc(t: ^testing.T) {
	// June solstice, 2024 June 20 20:51 UTC: the Sun is over the Tropic of Cancer.
	near(t, math.asin(linalg.normalize(sun_position(1718916660)).z) / DEG, 23.44, 0.01, "declination in June")
	// Noon in Greenwich, near the December solstice: the Sun is close to longitude 0.
	sun := sun_position(1734782400) // 2024 December 21 12:00 UTC
	near(t, math.atan2(sun.y, sun.x) / DEG, 0, 1, "longitude below the Sun")
}

@(test)
eclipse_of_2026 :: proc(t: ^testing.T) {
	// August 12, 17:46 UTC, from NASA: greatest eclipse at 65.2 N 25.2 W. There, both are in the same place.
	TIME :: 1786556760
	lat, lon := 65.2 * DEG, -25.2 * DEG
	viewer := [3]f64{math.cos(lat) * math.cos(lon), math.cos(lat) * math.sin(lon), math.sin(lat)} * 6_360_000
	sun, moon := linalg.normalize(sun_position(TIME) - viewer), linalg.normalize(moon_position(TIME) - viewer)
	near(t, math.acos(min(linalg.dot(sun, moon), 1)) / DEG, 0, 0.1, "angle between Sun and Moon")
}
