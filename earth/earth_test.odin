package earth

import "core:math"
import "core:math/linalg"
import "core:testing"

@(private="file")
near :: proc(t: ^testing.T, value, expected, tolerance: f64, what: string, loc := #caller_location) {
	testing.expectf(t, abs(value - expected) <= tolerance, "%s is %.6f, but should be %.6f (+- %.6f)", what, value, expected, tolerance, loc = loc)
}

@(test)
known_positions :: proc(t: ^testing.T) {
	near(t, position({0, 0, 0}).x, 6_378_137, 1e-6, "x at the equator")
	near(t, position({math.PI / 2, 0, 0}).z, 6_356_752.3142, 1e-3, "z at the north pole")
}

@(test)
there_and_back :: proc(t: ^testing.T) {
	for height in ([]f64{-400, 0, 1000, 400e3, 384e6}) {
		for lat := -90.0; lat <= 90; lat += 7.5 {
			for lon := -175.0; lon <= 180; lon += 35 {
				before := location_degrees(lat, lon, height)
				p := position(before)
				near(t, linalg.distance(position(location(p)), p), 0, 1e-6 + height * 1e-12, "error in meters")
				near(t, location(p).height, height, 1e-6 + abs(height) * 1e-12, "height")
			}
		}
	}
}

@(test)
distance_between_airports :: proc(t: ^testing.T) {
	// One degree of latitude is 111 km, so this must be close to 128 km.
	a, b := position(location_degrees(41.2971, 2.0785, 0)), position(location_degrees(42.3386, 1.4092, 0))
	near(t, linalg.distance(a, b), 128_500, 1000, "Barcelona to La Seu")
}

@(test)
axes_point_the_right_way :: proc(t: ^testing.T) {
	here := location_degrees(41, 2, 100)
	p := position(here)
	a := axes(p)
	near(t, linalg.distance(linalg.cross(a.east, a.north), a.up), 0, 1e-12, "east x north - up")
	near(t, location(p + a.up * 50).height, 150, 1e-6, "height after going up 50 m")
	testing.expect(t, location(p + a.north).latitude > here.latitude, "north should increase latitude")
	testing.expect(t, location(p + a.east).longitude > here.longitude, "east should increase longitude")
	q := orientation(a)
	near(t, linalg.distance(linalg.quaternion256_mul_vector3(q, [3]f64{0, 1, 0}), a.north), 0, 1e-12, "rotated y - north")
}

@(test)
gravity_matches_measurements :: proc(t: ^testing.T) {
	near(t, linalg.length(gravity(position({0, 0, 0}))), 9.7803, 0.0001, "gravity at the equator")
	near(t, linalg.length(gravity(position({math.PI / 2, 0, 0}))), 9.8322, 0.0001, "gravity at the pole")
	near(t, linalg.length(gravity(position(location_degrees(45, 0, 10_000)))), 9.7755, 0.001, "gravity at 45 degrees and 10 km")
}

@(test)
coriolis_turns_right_in_the_north :: proc(t: ^testing.T) {
	a := axes(position(location_degrees(45, 0, 0)))
	testing.expect(t, linalg.dot(coriolis(a.north * 100), a.east) > 0, "moving north, it should pull east")
}
