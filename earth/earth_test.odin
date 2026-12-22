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
	near(t, linalg.length(gravity(position({math.PI / 2, 0, 0}))), 9.8322, 0.00015, "gravity at the pole") // we leave out terms smaller than J2
	near(t, linalg.length(gravity(position(location_degrees(45, 0, 10_000)))), 9.7755, 0.001, "gravity at 45 degrees and 10 km")
}

@(test)
coriolis_turns_right_in_the_north :: proc(t: ^testing.T) {
	a := axes(position(location_degrees(45, 0, 0)))
	testing.expect(t, linalg.dot(coriolis(a.north * 100), a.east) > 0, "moving north, it should pull east")
}

// Something at rest must not slide away over the sea.
@(test)
gravity_points_down_at_sea_level :: proc(t: ^testing.T) {
	for lat := -90.0; lat <= 90; lat += 7.5 {
		p := position(location_degrees(lat, 30, 0))
		down := -linalg.normalize(gravity(p))
		near(t, linalg.distance(down, axes(p).up), 0, 1e-5, "difference between up and against gravity")
	}
}

// Falls for some time, and returns the lowest and highest distance to the center of the Earth.
@(private="file")
fall :: proc(p, v: ^[3]f64, seconds: int) -> (low, high: f64) {
	low = math.inf_f64(1)
	STEPS :: 20 // per second. Fewer are less precise: with 1, the orbit below dips 16 km.
	for _ in 0..<seconds * STEPS {
		v^ += (gravity(p^) + coriolis(v^)) / STEPS
		p^ += v^ / STEPS
		distance := linalg.length(p^)
		low, high = min(low, distance), max(high, distance)
	}
	return
}

@(test)
satellites_stay_in_orbit :: proc(t: ^testing.T) {
	// Three rounds at the height of the Space Station, above the equator. In a circle, all of the Earth's pull
	// goes into turning: speed² / radius. We move along with the ground, so that part of the speed comes for free.
	RADIUS :: EQUATOR_RADIUS + 400_000
	p := [3]f64{RADIUS, 0, 0}
	pull  := linalg.length(gravity(p)) + ROTATION_SPEED * ROTATION_SPEED * RADIUS
	speed := math.sqrt(pull * RADIUS)
	near(t, speed, 7673, 5, "speed of the Space Station")
	v := [3]f64{0, speed - ROTATION_SPEED * RADIUS, 0}
	low, high := fall(&p, &v, 3 * 5554)
	near(t, low,  RADIUS, 1000, "lowest point")
	near(t, high, RADIUS, 1000, "highest point")

	// A television satellite turns together with the Earth, so for us it does nothing at all.
	start := position({0, 0, 35_786_000})
	p, v = start, {}
	fall(&p, &v, 24 * 3600)
	near(t, linalg.distance(p, start), 0, 25_000, // it is 42,000 km from the center
		"movement of a geostationary satellite in a day")
}
