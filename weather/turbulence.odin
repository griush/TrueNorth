package weather

import "core:math"
import "core:math/linalg"
import "core:math/rand"

/*
Gusts look random, but airplanes that measured them found a rule, just as with waves at sea: how much energy gusts of each size have.
Large ones have the most. This is the "Dryden spectrum", which is also used to certify real airplanes.

So we add up many waves of air, with sizes from 25 m to 5 km, each in a random direction, and as strong as the spectrum says. Air
can't pile up, so in a wave it only moves sideways, at a right angle to where the wave goes.

The waves don't change with time. They drift along with the wind, and planes fly through them.
*/
@(private) WAVES    :: 64
@(private) LONGEST  :: 5000.0 // m
@(private) SHORTEST :: 25.0   // m. Smaller gusts push and pull at the same time on different parts of a plane.

@(private)
Wave :: struct {
	k:         [3]f64, // radians per m, in the direction of the wave
	size:      f64,    // of `k`
	width:     f64,    // the part of the spectrum that this wave stands for
	direction: [3]f64, // in which the air moves
	phase:     f64,
}

@(private) waves: [WAVES]Wave

@(init, private)
waves_make :: proc "contextless" () {
	context = {}
	state  := rand.create(1) // always the same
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
How fast gusts are, in m/s: the typical difference with the average wind, up and down. Close to the ground, that is about a tenth of
the wind. Higher up it's calm again, unless there is a storm.
*/
turbulence_strength :: proc(w: Weather, above: f64) -> f64 {
	LAYER :: 300.0 // m
	return 0.1 * w.wind * w.gusts * (1 - 0.85 * math.smoothstep(f64(LAYER), 4 * LAYER, above))
}

/*
The gust at `place`, and how it changes around it: see `Air.change`. `strength` is that of gusts up and down.

Near the ground there is no space for large gusts up and down, but there is to the sides. These sizes and strengths are from the
American military standard MIL-F-8785C, which has them in feet.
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

// The spectrum: the energy at each size. `size` is that of typical gusts.
@(private)
wave_speed :: proc(wave: Wave, size, strength: f64) -> f64 {
	x      := wave.size * size
	square := x * x
	root   := square / ((1 + square) * math.sqrt(1 + square)) // of x⁴ / (1 + x²)³
	return 2 * strength * root * math.sqrt(8 / math.PI * size * wave.width)
}
