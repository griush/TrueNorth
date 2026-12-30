package truenorth

import "core:math"
import "core:math/linalg"
import "earth"

// A start position, in geodetic degrees.
Place :: struct {
	name:      string,
	latitude:  f64, // positive is north
	longitude: f64, // positive is east
	height:    f64, // m
	heading:   f64, // degrees, clockwise from north
	on_ground: bool, // parked, `height` is ignored
}

// Fallback start position in the air, as runways require detailed terrain.
BARCELONA :: Place{"Barcelona airport", 41.2971, 2.0785, 1000, 337, false}

place_position :: proc(place: Place) -> [3]f64 {
	return earth.position(earth.location_degrees(place.latitude, place.longitude, place.height))
}

// Level attitude, with the heading of the place.
place_orientation :: proc(place: Place) -> quaternion256 {
	level := earth.orientation(earth.axes(place_position(place)))
	return level * linalg.quaternion_angle_axis_f64(-place.heading * math.RAD_PER_DEG, {0, 0, 1})
}
