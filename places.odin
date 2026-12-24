package fsim

import "core:math"
import "core:math/linalg"
import "earth"

// Somewhere to start flying. In degrees, as on maps.
Place :: struct {
	name:      string,
	latitude:  f64, // positive is north
	longitude: f64, // positive is east
	height:    f64, // m
	heading:   f64, // like a compass: 0 = north, 90 = east
	on_ground: bool, // standing, whatever the height says
}

// Without detailed terrain there are no runways to start from, so we start here, in the air.
BARCELONA :: Place{"Barcelona airport", 41.2971, 2.0785, 1000, 337, false}

place_position :: proc(place: Place) -> [3]f64 {
	return earth.position(earth.location_degrees(place.latitude, place.longitude, place.height))
}

// Level, with the nose towards the place's heading.
place_orientation :: proc(place: Place) -> quaternion256 {
	level := earth.orientation(earth.axes(place_position(place)))
	return level * linalg.quaternion_angle_axis_f64(-place.heading * math.RAD_PER_DEG, {0, 0, 1})
}
