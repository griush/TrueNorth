package flight

// The world around the plane: gravity and air, and later weather and the shape of the Earth.

import "core:math"

GRAVITY :: 9.80665 // m/s²

// The air around the plane.
Air :: struct {
	velocity: [3]f64, // m/s, world: the wind
	density:  f64,    // kg/m³
}

// For now the world is flat. On a round Earth, this and the direction of gravity are what changes.
altitude :: proc(position: [3]f64) -> f64 {
	return position.z
}

/*
The International Standard Atmosphere, without wind. Air gets thinner with height: a wing at 5000 m has 40%
less of it to work with than at sea level. Weather will go in here.
*/
air_at :: proc(position: [3]f64) -> Air {
	SEA_LEVEL_DENSITY :: 1.225
	TROPOPAUSE        :: 11_000 // m, where it stops getting colder with height

	height  := altitude(position)
	density := SEA_LEVEL_DENSITY * math.pow(1 - 2.25577e-5 * min(height, TROPOPAUSE), 4.2559)
	if height > TROPOPAUSE {
		density *= math.exp(-(height - TROPOPAUSE) / 6341.6)
	}
	return {density = density}
}
