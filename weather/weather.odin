/*
The air of a planet: how it moves, and how warm and dense it is.

It's a sum of parts, each with a simple rule from meteorology:

	Wind:       slower close to the ground, which holds it back.
	Hills:      air has to go over them. It rises in front of a mountain, sinks behind it, and is faster at the top.
	Turbulence: random gusts of all sizes, see turbulence.odin.
	Thermals:   the Sun warms the ground, and bubbles of warm air rise from it.

SI units, but angles in `Weather` are degrees like those of a compass, as that is how people talk about wind. Vectors of the
air are east, north and up. This package knows nothing about terrain, planes or graphics: `Surroundings` tells what it needs.
*/
package weather

import "core:math"
import "core:math/linalg"

Weather :: struct {
	wind:        f64, // m/s, 10 m above the ground, where airports measure it
	wind_from:   f64, // degrees, there: 0 comes from the north
	gusts:       f64, // 1 is as much turbulence as this wind normally has
	hills:       f64, // 1 is real, 0 as if the land was flat
	thermals:    f64, // 1 is a normal sunny day
	temperature: f64, // °C, at sea level
	pressure:    f64, // Pa, at sea level
	visibility:  f64, // m, how far we can see through the haze
	clouds:      Clouds,

	// Where the air is now: how far it moved since the start, in m to the east and north. Turbulence and thermals go along with it.
	drift:       [2]f64,
	age:         f64, // s
}

NORMAL :: Weather{
	wind = 5, wind_from = 150, gusts = 1, hills = 1, thermals = 1, temperature = 15, pressure = SEA_LEVEL_PRESSURE, visibility = 120_000,
	clouds = {kind = .Cumulus, cover = 0.35, base = 1500, thickness = 900, high = 0.3},
}
CALM :: Weather{hills = 1, temperature = 15, pressure = SEA_LEVEL_PRESSURE, visibility = 220_000, clouds = {base = 1500, thickness = 900}}

SEA_LEVEL_PRESSURE :: 101_325.0 // Pa, of the standard atmosphere

// What the air needs to know about a place.
Surroundings :: struct {
	place:    [3]f64, // m, east, north and up. Any origin will do, as long as it stays the same.
	height:   f64,    // m, above the sea
	above:    f64,    // m, above the ground
	southern: bool,   // half of the planet
	flow:     Flow,   // over the hills
	sun:      f64,    // sine of its height above the horizon
	land:     f64,    // how much of the ground around it is land, 0 to 1. The sea hardly gets warmer during the day.
}

Air :: struct {
	velocity:    [3]f64, // m/s, everything together
	change:      matrix[3, 3]f64, // 1/s: how much `velocity` changes for every meter to the east, north and up
	density:     f64,    // kg/m³
	temperature: f64,    // K
	pressure:    f64,    // Pa

	// What `velocity` is made of
	wind, hills, gust: [3]f64,
	thermal:           f64,
}

ROUGHNESS    :: 0.03  // m: grass and bushes. In theory the wind is 0 at this height.
WIND_HEIGHT  :: 10.0  // m, of `Weather.wind`
FREE_HEIGHT  :: 600.0 // m, from where the ground doesn't matter anymore
TURN         :: 25.0  // degrees, between the wind there and at the ground

/*
The wind, east and north, without what hills do to it.

Every layer of air is held back by the one below it. That makes the speed grow with the logarithm of the height: fast at first,
and then slower and slower. The rotation of the planet pushes moving air to the right, or to the left in the southern half. Slow air
near the ground can't resist that as well, so the wind turns with height: this is the "Ekman spiral".
*/
wind_at :: proc(w: Weather, above: f64, southern: bool) -> [2]f64 {
	height := clamp(above, 1, FREE_HEIGHT)
	speed  := w.wind * math.ln(height / ROUGHNESS) / math.ln(f64(WIND_HEIGHT) / ROUGHNESS)
	turned := TURN * max(height - WIND_HEIGHT, 0) / (FREE_HEIGHT - WIND_HEIGHT)
	from   := math.to_radians(w.wind_from + (-turned if southern else turned))
	return {-math.sin(from), -math.cos(from)} * speed
}

advance :: proc(w: ^Weather, southern: bool, dt: f64) {
	w.drift += wind_at(w^, FREE_HEIGHT / 4, southern) * dt
	w.age   += dt
}

/*
Temperature, pressure and density. Air gets 6.5 °C colder for every km, until 11 km. And as the air below carries the weight of all
air above it, pressure goes down with height, faster in cold air, as that is heavier. Warm air is thinner: on a hot day wings and
engines have less to work with.
*/
state_at :: proc(w: Weather, height: f64) -> (temperature, pressure, density: f64) {
	LAPSE      :: 0.0065   // K/m
	GAS        :: 287.0529 // J/(kg K), of dry air
	GRAVITY    :: 9.80665
	TROPOPAUSE :: 11_000   // m, where it stops getting colder

	ground     := w.temperature + 273.15
	temperature = ground - LAPSE * min(height, TROPOPAUSE)
	pressure    = w.pressure * math.pow(temperature / ground, GRAVITY / (GAS * LAPSE))
	if height > TROPOPAUSE { pressure *= math.exp(-GRAVITY * (height - TROPOPAUSE) / (GAS * temperature)) }
	density     = pressure / (GAS * temperature)
	return
}

// At which height standard air is as thin as this. Pilots call it "density altitude", and it tells how badly their plane will climb.
density_height :: proc(density: f64) -> f64 {
	return (1 - math.pow(density / 1.225, 1 / 4.2559)) / 2.25577e-5
}

air_at :: proc(w: Weather, s: Surroundings) -> (air: Air) {
	air.temperature, air.pressure, air.density = state_at(w, s.height)

	wind := wind_at(w, s.above, s.southern)
	air.wind = {wind.x, wind.y, 0}

	flow     := s.flow
	flow.up     *= w.hills
	flow.faster *= w.hills
	air.hills = {wind.x * flow.faster, wind.y * flow.faster, linalg.length(wind) * flow.up}

	// Behind a mountain the air can't follow the slope down, and makes large whirls instead.
	WHIRLS :: 0.4
	strength := turbulence_strength(w, s.above)
	strength += WHIRLS * w.gusts * max(-air.hills.z, 0)
	air.thermal = thermal_at(w, s, s.place.xy)
	strength += 0.3 * abs(air.thermal) // rising air is rough, most of all in a cloud
	moved := s.place - {w.drift.x, w.drift.y, 0}
	air.gust, air.change = turbulence(moved, s.above, strength)

	air.velocity = air.wind + air.hills + air.gust + {0, 0, air.thermal}

	// The other parts change slowly, so just look a bit further.
	STEP :: 5.0 // m
	higher := (wind_at(w, s.above + STEP, s.southern) - wind) / STEP
	air.change[0, 2] += higher.x
	air.change[1, 2] += higher.y
	air.change[2, 0] += (thermal_at(w, s, s.place.xy + {STEP, 0}) - air.thermal) / STEP
	air.change[2, 1] += (thermal_at(w, s, s.place.xy + {0, STEP}) - air.thermal) / STEP
	return
}
