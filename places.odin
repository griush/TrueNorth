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
}

BARCELONA :: Place{"Barcelona airport", 41.2971, 2.0785, 1000, 337} // La Seu is straight ahead
LA_SEU    :: Place{"La Seu d'Urgell",   42.3386, 1.4092, 1500, 200}

// In the world panel, and each has a marker on the ground until there is terrain.
PLACES := [?]Place{
	BARCELONA,
	LA_SEU,
	{"Quito",        -0.1292,  -78.3575, 4000,   0}, // almost on the equator, where the Sun passes overhead
	{"Longyearbyen", 78.2461,   15.4656, 1000, 270}, // Svalbard: no sunrise in winter, no sunset in summer
	{"Sydney",      -33.9461,  151.1772, 1000,  30}, // other stars, and the Moon is upside down
}

place_position :: proc(place: Place) -> [3]f64 {
	return earth.position(earth.location_degrees(place.latitude, place.longitude, place.height))
}

// Level, with the nose towards the place's heading.
place_orientation :: proc(place: Place) -> quaternion256 {
	level := earth.orientation(earth.axes(place_position(place)))
	return level * linalg.quaternion_angle_axis_f64(-place.heading * math.RAD_PER_DEG, {0, 0, 1})
}
