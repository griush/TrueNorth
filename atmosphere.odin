package fsim

import "core:math"

/*
How much sunlight gets through the air, for shaders/common/atmosphere.slang, which explains the physics.

It needs this many times for every pixel, and calculating it takes many steps. But it only depends on the height
and on how high the Sun is, so we do it once for a table of those. Shaders take a mix of the closest values.
*/

// The numbers from here must match atmosphere.slang.
ATMOSPHERE_RADIUS :: 6_378_137.0
ATMOSPHERE_TOP    :: 100_000.0
RAYLEIGH          :: [3]f64{5.8e-6, 13.5e-6, 33.1e-6}
MIE               :: 4e-6
OZONE             :: [3]f64{0.65e-6, 1.88e-6, 0.085e-6}

SUNLIGHT_HEIGHTS :: 64
SUNLIGHT_SLOPES  :: 256
SUNLIGHT_BELOW   :: 0.05 // how far below the horizon the table starts
SUNLIGHT_RANGE   :: 1.3

Sunlight_Table :: [SUNLIGHT_HEIGHTS * SUNLIGHT_SLOPES][3]f32

sunlight_table :: proc(table: ^Sunlight_Table) {
	for row in 0..<SUNLIGHT_HEIGHTS {
		// More rows where the air is thick, and more columns near the horizon, where the light changes fast.
		v      := f64(row) / (SUNLIGHT_HEIGHTS - 1)
		height := v * v * ATMOSPHERE_TOP
		for column in 0..<SUNLIGHT_SLOPES {
			u     := f64(column) / (SUNLIGHT_SLOPES - 1)
			slope := horizon_slope(height) - SUNLIGHT_BELOW + u * u * SUNLIGHT_RANGE
			table[row * SUNLIGHT_SLOPES + column] = vec3_f32(sunlight_through_air(height, min(slope, 1)))
		}
	}
}

// Slopes are the sine of an angle: 1 is straight up, and 0 is level. From high up, the horizon is below level.
@(private="file")
horizon_slope :: proc(height: f64) -> f64 {
	r := ATMOSPHERE_RADIUS / (ATMOSPHERE_RADIUS + height)
	return -math.sqrt(1 - r * r)
}

// The part of red, green and blue light that arrives, from 0 to 1.
@(private="file")
sunlight_through_air :: proc(height, slope: f64) -> [3]f64 {
	r := ATMOSPHERE_RADIUS + height

	// If the Sun is below the horizon, its light passes closest to the Earth somewhere on the way.
	shadow := 1.0
	if slope < 0 {
		lowest := r * math.sqrt(1 - slope * slope) - ATMOSPHERE_RADIUS
		shadow  = math.smoothstep(-3000.0, 1000.0, lowest)
	}
	if shadow == 0 { return 0 }

	STEPS :: 100
	top    := ATMOSPHERE_RADIUS + ATMOSPHERE_TOP
	length := -r * slope + math.sqrt(max(r * r * slope * slope + top * top - r * r, 0))
	air: [3]f64
	for i in 0..<STEPS {
		a, b := f64(i) / STEPS, f64(i + 1) / STEPS
		from, to := a * a * length, b * b * length
		t := (from + to) / 2
		h := max(math.sqrt(r * r + 2 * r * slope * t + t * t) - ATMOSPHERE_RADIUS, 0)
		air += [3]f64{math.exp(-h / 8000), math.exp(-h / 1200), max(0, 1 - abs(h - 25_000) / 15_000)} * (to - from)
	}
	absorbed := RAYLEIGH * air.x + MIE * 1.1 * air.y + OZONE * air.z
	return {math.exp(-absorbed.r), math.exp(-absorbed.g), math.exp(-absorbed.b)} * shadow
}
