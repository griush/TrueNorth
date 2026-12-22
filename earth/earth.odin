/*
The shape, gravity and rotation of the Earth. SI units and radians.

Positions are "Earth-centered, Earth-fixed" (ECEF), in meters. The origin is the center of the Earth, z goes
through the north pole, and x through latitude 0, longitude 0, in the ocean south of Ghana. These axes turn
together with the Earth, so a mountain always has the same position.
*/
package earth

import "core:math"
import "core:math/linalg"

/*
WGS84, the shape GPS uses: a sphere that is slightly flattened by its own rotation. The poles are 21 km
closer to the center than the equator. This smooth shape is our sea level: the real one differs by up to
100 m, because gravity is not the same everywhere.
*/
EQUATOR_RADIUS :: 6_378_137.0
FLATTENING     :: 1 / 298.257223563
POLE_RADIUS    :: EQUATOR_RADIUS * (1 - FLATTENING)
ECCENTRICITY_2 :: FLATTENING * (2 - FLATTENING) // squared

// Around z, in rad/s. A full turn takes 23 h 56 min: the other 4 minutes of a day are because we also
// move around the Sun, and have to turn a bit further to face it again.
ROTATION_SPEED :: 7.292115e-5

// "Geodetic" coordinates, those on maps.
Location :: struct {
	latitude:  f64, // positive is north
	longitude: f64, // positive is east
	height:    f64, // above sea level
}

// Which way is up depends on where you are. All of length 1 and at right angles to each other.
Axes :: struct {
	east, north, up: [3]f64,
}

location_degrees :: proc(latitude, longitude, height: f64) -> Location {
	return {latitude * math.RAD_PER_DEG, longitude * math.RAD_PER_DEG, height}
}

// Distance from the surface to the z axis, going straight down. It is what flattening changes.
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
The opposite of `position`. There is no simple formula, as "down" doesn't point to the center of the Earth,
so we start with a guess and improve it. Every round is hundreds of times more precise than the one before.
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

// The rotation that takes x = east, y = north, z = up to our axes.
orientation :: proc(axes: Axes) -> quaternion256 {
	return linalg.quaternion_from_matrix3_f64(matrix[3, 3]f64{
		axes.east.x, axes.north.x, axes.up.x,
		axes.east.y, axes.north.y, axes.up.y,
		axes.east.z, axes.north.z, axes.up.z,
	})
}

/*
What a scale measures, in m/s². The Earth's rotation pushes outwards, most at the equator, and that is
included here: 9.780 at the equator, and 9.832 at the poles. (Somigliana's formula)
*/
gravity :: proc(position: [3]f64) -> [3]f64 {
	l := location(position)
	s := math.sin(l.latitude)
	surface := 9.7803253359 * (1 + 0.00193185265241 * s * s) / math.sqrt(1 - ECCENTRICITY_2 * s * s)

	// Weaker with height, with the square of the distance to the center.
	from_center := linalg.length(position)
	ratio := (from_center - l.height) / from_center
	return -axes(position).up * surface * ratio * ratio
}

// Our axes turn with the Earth, so something moving in a straight line through space seems to curve.
// This is the Coriolis effect, in m/s². For a Cessna it's a thousandth of gravity, for a rocket it matters.
coriolis :: proc(velocity: [3]f64) -> [3]f64 {
	return -2 * linalg.cross([3]f64{0, 0, ROTATION_SPEED}, velocity)
}
