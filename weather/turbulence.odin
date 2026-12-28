package weather

import "core:math"
import "core:math/linalg"
import "core:math/rand"

/*
Turbulence with the Dryden spectrum, an empirical model of the energy per wavelength that is also used for aircraft certification.

It is synthesized as a sum of plane waves with wavelengths from 25 m to 5 km, random directions, and amplitudes according to the spectrum. The velocity
is perpendicular to the wave vector, so the field is divergence-free.

The field is frozen and advected with the mean wind (Taylor's hypothesis).
*/
@(private) WAVES    :: 64
@(private) LONGEST  :: 5000.0 // m
@(private) SHORTEST :: 25.0   // m. Shorter waves average out over the extent of an aircraft.

@(private)
Wave :: struct {
	k:         [3]f64, // radians per m, wave vector
	size:      f64,    // magnitude of `k`
	width:     f64,    // spectral interval represented by this wave
	direction: [3]f64, // unit vector of the velocity
	phase:     f64,
}

@(private) waves: [WAVES]Wave

@(init, private)
waves_make :: proc "contextless" () {
	context = {}
	state  := rand.create(1) // fixed seed
	context.random_generator = rand.default_random_generator(&state)

	ball :: proc() -> [3]f64 {
		z     := rand.float64_range(-1, 1)
		angle := rand.float64_range(0, math.TAU)
		s, c  := math.sincos(angle)
		return {c * math.sqrt(1 - z * z), s * math.sqrt(1 - z * z), z}
	}
	step := math.ln(f64(LONGEST) / SHORTEST) / WAVES
	for &wave, i in waves {
		wave.size      = math.TAU / LONGEST * math.exp((f64(i) + rand.float64()) * step)
		wave.width     = wave.size * step
		way           := ball()
		wave.k         = way * wave.size
		wave.direction = linalg.normalize(linalg.cross(way, ball()))
		wave.phase     = rand.float64_range(0, math.TAU)
	}
}

/*
Standard deviation of the vertical gust velocity in m/s. Near the ground about a tenth of the wind speed. Low in the free atmosphere, except
in storms.
*/
turbulence_strength :: proc(w: Weather, above: f64) -> f64 {
	LAYER :: 300.0 // m
	return 0.1 * w.wind * w.gusts * (1 - 0.85 * math.smoothstep(f64(LAYER), 4 * LAYER, above))
}

/*
Gust velocity at `place`, and its gradient, see `Air.change`. `strength` is the vertical standard deviation.

Near the ground the vertical length scale is limited, and turbulence is anisotropic. Scales and intensities according to MIL-F-8785C, which uses feet.
*/
@(private)
turbulence :: proc(place: [3]f64, above, strength: f64) -> (gust: [3]f64, change: matrix[3, 3]f64) {
	if strength <= 0 { return }
	FEET :: 0.3048
	feet   := clamp(above / FEET, 10, 1000)
	shape  := 0.177 + 0.000823 * feet
	size_up,     size_side     := feet * FEET, feet / math.pow(shape, 1.2) * FEET
	strength_up, strength_side := strength, strength / math.pow(shape, 0.4)
	for wave in waves {
		sin, cos := math.sincos(linalg.dot(wave.k, place) + wave.phase)
		side := wave_speed(wave, size_side, strength_side)
		up   := wave_speed(wave, size_up,   strength_up)
		speed := wave.direction * {side, side, up}
		gust += speed * cos
		for i in 0..<3 { for j in 0..<3 { change[i, j] -= speed[i] * wave.k[j] * sin } }
	}
	return
}

// Energy density of the spectrum. `size` is the turbulence length scale.
@(private)
wave_speed :: proc(wave: Wave, size, strength: f64) -> f64 {
	x      := wave.size * size
	square := x * x
	root   := square / ((1 + square) * math.sqrt(1 + square)) // integral of x⁴ / (1 + x²)³
	return 2 * strength * root * math.sqrt(8 / math.PI * size * wave.width)
}
