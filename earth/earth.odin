/*
Shape, gravity and rotation of the Earth. SI units and radians.

Positions are Earth-centered, Earth-fixed (ECEF) in meters: the origin is the center of mass, z points to the north pole, and x to latitude 0,
longitude 0. The frame rotates with the Earth, so terrain is static.
*/
package earth

import "core:math"
import "core:math/linalg"

/*
WGS84 reference ellipsoid. The polar radius is 21 km shorter than the equatorial one. It is used as sea level: the geoid deviates from it by up to
100 m, due to gravity anomalies.
*/
EQUATOR_RADIUS :: 6_378_137.0
FLATTENING     :: 1 / 298.257223563
POLE_RADIUS    :: EQUATOR_RADIUS * (1 - FLATTENING)
ECCENTRICITY_2 :: FLATTENING * (2 - FLATTENING) // squared

// Angular velocity around z in rad/s. The sidereal day is 23 h 56 min, about 4 minutes shorter than the solar day, due to the orbital motion.
ROTATION_SPEED :: 7.292115e-5

// Standard gravitational parameter in m³/s². Known from satellite orbits with much higher precision than mass and gravitational constant
// individually.
MASS_G :: 3.986004418e14
J2     :: 1.08262982e-3 // second zonal harmonic, due to the oblateness

// Geodetic coordinates.
Location :: struct {
	latitude:  f64, // positive is north
	longitude: f64, // positive is east
	height:    f64, // m above the ellipsoid
}

// Local tangent frame (east, north, up), orthonormal.
Axes :: struct {
	east, north, up: [3]f64,
}

location_degrees :: proc(latitude, longitude, height: f64) -> Location {
	return {latitude * math.RAD_PER_DEG, longitude * math.RAD_PER_DEG, height}
}

METERS_PER_DEGREE :: 111_200 // of latitude, mean

// Of longitude and latitude. Local approximation.
meters_per_degree :: proc(latitude: f64) -> [2]f64 {
	return [2]f64{math.cos(latitude), 1} * METERS_PER_DEGREE
}

// Prime vertical radius of curvature.
normal_radius :: proc(latitude: f64) -> f64 {
	s := math.sin(latitude)
	return EQUATOR_RADIUS / math.sqrt(1 - ECCENTRICITY_2 * s * s)
}

position :: proc(location: Location) -> [3]f64 {
	sin_lat, cos_lat := math.sincos(location.latitude)
	sin_lon, cos_lon := math.sincos(location.longitude)
	n := normal_radius(location.latitude)
	return {
		(n + location.height) * cos_lat * cos_lon,
		(n + location.height) * cos_lat * sin_lon,
		(n * (1 - ECCENTRICITY_2) + location.height) * sin_lat,
	}
}

/*
Inverse of `position`. Solved iteratively, as the ellipsoid normal doesn't pass through the center. Each iteration gains more than two decimal
digits.
*/
location :: proc(position: [3]f64) -> Location {
	from_axis := math.hypot(position.x, position.y)
	latitude  := math.atan2(position.z, from_axis * (1 - ECCENTRICITY_2))
	for _ in 0..<5 {
		latitude = math.atan2(position.z + ECCENTRICITY_2 * normal_radius(latitude) * math.sin(latitude), from_axis)
	}
	s, c := math.sincos(latitude)
	return {
		latitude  = latitude,
		longitude = math.atan2(position.y, position.x),
		height    = from_axis * c + position.z * s - EQUATOR_RADIUS * math.sqrt(1 - ECCENTRICITY_2 * s * s),
	}
}

height :: proc(position: [3]f64) -> f64 {
	return location(position).height
}

axes :: proc(position: [3]f64) -> Axes {
	l := location(position)
	sin_lat, cos_lat := math.sincos(l.latitude)
	sin_lon, cos_lon := math.sincos(l.longitude)
	return {
		east  = {-sin_lon, cos_lon, 0},
		north = {-sin_lat * cos_lon, -sin_lat * sin_lon, cos_lat},
		up    = { cos_lat * cos_lon,  cos_lat * sin_lon, sin_lat},
	}
}

// Azimuth of a direction in radians: 0 is north and pi / 2 is east. Range -pi to pi.
heading :: proc(axes: Axes, direction: [3]f64) -> f64 {
	return math.atan2(linalg.dot(direction, axes.east), linalg.dot(direction, axes.north))
}

// Rotation from the local ENU frame to ECEF.
orientation :: proc(axes: Axes) -> quaternion256 {
	return linalg.quaternion_from_matrix3_f64(matrix[3, 3]f64{
		axes.east.x, axes.north.x, axes.up.x,
		axes.east.y, axes.north.y, axes.up.y,
		axes.east.z, axes.north.z, axes.up.z,
	})
}

/*
Apparent gravity in m/s²: 9.780 at the equator, and 9.832 at the poles. The sum of two components.

Gravitation follows the inverse square law, with the J2 term for the equatorial bulge, which causes orbital precession.

The rotating frame adds the centrifugal acceleration, proportional to the distance from the z axis. Both cancel out at an altitude of 35,786 km above the
equator, the geostationary orbit.
*/
gravity :: proc(position: [3]f64) -> [3]f64 {
	distance := linalg.length(position)
	up       := position / distance // geocentric, which differs from the geodetic up vector of `axes`

	flattening := 1.5 * J2 * (EQUATOR_RADIUS / distance) * (EQUATOR_RADIUS / distance)
	pull := up * (1 + flattening * (1 - 5 * up.z * up.z))
	pull.z += 2 * flattening * up.z
	pull *= -MASS_G / (distance * distance)

	centrifugal := [3]f64{position.x, position.y, 0} * ROTATION_SPEED * ROTATION_SPEED
	return pull + centrifugal
}

// Coriolis acceleration in m/s², due to the rotating frame. About a thousandth of gravity for light aircraft, but significant at orbital velocity.
coriolis :: proc(velocity: [3]f64) -> [3]f64 {
	return -2 * linalg.cross([3]f64{0, 0, ROTATION_SPEED}, velocity)
}
