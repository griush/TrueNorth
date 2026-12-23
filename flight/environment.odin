package flight

/*
The world around the plane. Whoever runs the simulation fills it in for every step, so that this package
doesn't know which planet it's on, or what the weather is.
*/

import "core:math"

Environment :: struct {
	gravity:  [3]f64, // m/s², world
	coriolis: [3]f64, // m/s², world. For worlds that rotate together with their axes.
	air:      Air,
	ground:   Ground,
}

// Flat, as far as a plane notices. Leave it empty when there is none nearby.
Ground :: struct {
	up:     [3]f64, // world, of length 1
	height: f64,    // m, of the plane's center of mass above it
}

// The air around the plane.
Air :: struct {
	velocity: [3]f64, // m/s, world: the wind
	density:  f64,    // kg/m³
}

// The air at some position in the world. It's the same everywhere for now, but this is where gusts, and the air that
// other planes leave behind, would come from: every part of the plane asks for its own.
air_at :: proc(environment: Environment, position: [3]f64) -> Air {
	return environment.air
}

/*
The International Standard Atmosphere of the Earth, without wind. Air gets thinner with height: a wing at
5000 m has 40% less of it to work with than at sea level.
*/
standard_air :: proc(altitude: f64) -> Air {
	SEA_LEVEL_DENSITY :: 1.225
	TROPOPAUSE        :: 11_000 // m, where it stops getting colder with height

	density := SEA_LEVEL_DENSITY * math.pow(1 - 2.25577e-5 * min(altitude, TROPOPAUSE), 4.2559)
	if altitude > TROPOPAUSE {
		density *= math.exp(-(altitude - TROPOPAUSE) / 6341.6)
	}
	return {density = density}
}
