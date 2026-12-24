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
	velocity: [3]f64, // m/s, world: the wind at the center of mass
	density:  f64,    // kg/m³
	change:   matrix[3, 3]f64, // 1/s, world: how much `velocity` changes for every meter to the x, y and z
}

// The air at a part of the plane, `offset` meters from its center of mass, in world axes. When more air goes up at one wing than at
// the other, the plane rolls. Air that other planes leave behind could come from here too.
air_at :: proc(environment: Environment, offset: [3]f64) -> Air {
	air := environment.air
	air.velocity += air.change * offset
	return air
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
