/*
Atmosphere model: wind, temperature, pressure and density.

The wind is a superposition of independent components:

	Mean wind:  boundary layer profile with surface friction.
	Orographic: updraft on the windward side, downdraft on the lee side, and acceleration over summits.
	Turbulence: stochastic gusts, see turbulence.odin.
	Thermals:   convective updrafts, see thermals.odin.

SI units, except for the angles in `Weather`, which are compass degrees by convention. Vectors are in ENU coordinates. This package is independent of
terrain, aircraft and rendering: the required boundary conditions are passed in `Surroundings`.
*/
package weather

import "core:math"
import "core:math/linalg"

Weather :: struct {
	wind:        f64, // m/s, at the standard measurement height of 10 m AGL
	wind_from:   f64, // degrees at that height, direction of origin: 0 is north
	gusts:       f64, // turbulence intensity, 1 is nominal
	hills:       f64, // scale of orographic effects, 1 is physical
	thermals:    f64, // thermal intensity, 1 is a typical sunny day
	temperature: f64, // °C, MSL
	pressure:    f64, // Pa, MSL
	visibility:  f64, // m, meteorological visibility
	clouds:      Clouds,

	// Displacement of the air mass since the start, in m east and north. Advects turbulence and thermals.
	drift:       [2]f64,
	age:         f64, // s
}

NORMAL :: Weather{
	wind = 5, wind_from = 150, gusts = 1, hills = 1, thermals = 1, temperature = 15, pressure = SEA_LEVEL_PRESSURE, visibility = 120_000,
	clouds = {kind = .Cumulus, cover = 0.35, base = 1500, thickness = 900, high = 0.3},
}
CALM :: Weather{hills = 1, temperature = 15, pressure = SEA_LEVEL_PRESSURE, visibility = 220_000, clouds = {base = 1500, thickness = 900}}

SEA_LEVEL_PRESSURE :: 101_325.0 // Pa, International Standard Atmosphere

// Boundary conditions at the queried location.
Surroundings :: struct {
	place:    [3]f64, // m, ENU, relative to an arbitrary but constant origin
	height:   f64,    // m MSL
	above:    f64,    // m AGL
	southern: bool,   // southern hemisphere
	flow:     Flow,   // orographic flow
	sun:      f64,    // sine of the solar elevation
	land:     f64,    // land fraction of the surrounding surface, 0 to 1. See thermals.odin for convection over the sea.
}

Air :: struct {
	velocity:    [3]f64, // m/s, sum of all components
	change:      matrix[3, 3]f64, // 1/s, velocity gradient: Jacobian of `velocity` with respect to ENU position
	density:     f64,    // kg/m³
	temperature: f64,    // K
	pressure:    f64,    // Pa

	// Components of `velocity`
	wind, hills, gust: [3]f64,
	thermal:           f64,
}

ROUGHNESS    :: 0.03  // m, roughness length of grass and shrubs, where the logarithmic profile is 0
WIND_HEIGHT  :: 10.0  // m, of `Weather.wind`
FREE_HEIGHT  :: 600.0 // m, top of the boundary layer
TURN         :: 25.0  // degrees, wind veer between the surface and the free atmosphere

/*
Mean horizontal wind, without orographic effects.

In the boundary layer the speed follows a logarithmic profile. The direction veers with height, or backs in the southern hemisphere (Ekman spiral), as
friction disturbs the geostrophic balance.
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
Temperature, pressure and density. The lapse rate is 6.5 °C per km up to the tropopause at 11 km, and the pressure follows from hydrostatic
equilibrium. Higher temperature reduces density, and therefore lift and engine power.
*/
state_at :: proc(w: Weather, height: f64) -> (temperature, pressure, density: f64) {
	GAS        :: 287.0529 // J/(kg K), specific gas constant of dry air
	GRAVITY    :: 9.80665
	TROPOPAUSE :: 11_000   // m, constant temperature above

	ground     := w.temperature + 273.15
	temperature = ground - LAPSE * min(height, TROPOPAUSE)
	pressure    = w.pressure * math.pow(temperature / ground, GRAVITY / (GAS * LAPSE))
	if height > TROPOPAUSE { pressure *= math.exp(-GRAVITY * (height - TROPOPAUSE) / (GAS * temperature)) }
	density     = pressure / (GAS * temperature)
	return
}

// Density altitude: the height at which the standard atmosphere has this density. Determines aircraft performance.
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

	// Flow separation on the lee side causes additional turbulence.
	WHIRLS :: 0.4
	strength := turbulence_strength(w, s.above)
	strength += WHIRLS * w.gusts * max(-air.hills.z, 0)
	air.thermal = thermal_at(w, s, s.place.xy)
	strength += 0.3 * abs(air.thermal) // convective turbulence, strongest inside clouds
	moved := s.place - {w.drift.x, w.drift.y, 0}
	air.gust, air.change = turbulence(moved, s.above, strength)

	air.velocity = air.wind + air.hills + air.gust + {0, 0, air.thermal}

	// The other components vary slowly, so finite differences are sufficient.
	STEP :: 5.0 // m
	higher := (wind_at(w, s.above + STEP, s.southern) - wind) / STEP
	air.change[0, 2] += higher.x
	air.change[1, 2] += higher.y
	air.change[2, 0] += (thermal_at(w, s, s.place.xy + {STEP, 0}) - air.thermal) / STEP
	air.change[2, 1] += (thermal_at(w, s, s.place.xy + {0, STEP}) - air.thermal) / STEP
	return
}
