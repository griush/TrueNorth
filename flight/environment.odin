package flight

/*
External conditions, provided by the caller for every step, which keeps this package independent of planet and weather.
*/

import "core:math"

Environment :: struct {
	gravity:  [3]f64, // m/s², world
	coriolis: [3]f64, // m/s², world, for rotating reference frames
	air:      Air,
	ground:   Ground,
}

// Local ground plane. Empty if there is none nearby.
Ground :: struct {
	up:     [3]f64, // unit vector, world
	height: f64,    // m, of the center of mass above it
}

// Air mass around the aircraft.
Air :: struct {
	velocity: [3]f64, // m/s, world, wind at the center of mass
	density:  f64,    // kg/m³
	change:   matrix[3, 3]f64, // 1/s, world, velocity gradient: Jacobian of `velocity`
}

// Wind at a point of the aircraft, `offset` meters from its center of mass, in world axes. Gradients of the vertical wind across the span cause
// roll. Wake turbulence of other aircraft could be added here.
air_at :: proc(environment: Environment, offset: [3]f64) -> Air {
	air := environment.air
	air.velocity += air.change * offset
	return air
}

/*
International Standard Atmosphere, without wind. At 5000 m the density is 40% lower than at sea level.
*/
standard_air :: proc(altitude: f64) -> Air {
	SEA_LEVEL_DENSITY :: 1.225
	TROPOPAUSE        :: 11_000 // m, constant temperature above

	density := SEA_LEVEL_DENSITY * math.pow(1 - 2.25577e-5 * min(altitude, TROPOPAUSE), 4.2559)
	if altitude > TROPOPAUSE {
		density *= math.exp(-(altitude - TROPOPAUSE) / 6341.6)
	}
	return {density = density}
}
