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

/*
How much light comes from the whole sky, on a surface facing up. Also a table: it decides how dark shadows are, and is all the
light there is after sunset.

For each height and Sun, we look in many directions, and add up what the air there scatters towards us. That air is lit by the
Sun, but also by the rest of the sky and by the ground. We don't know that light yet, as it's what we are calculating. So we start
with only the Sun, and then use each result to calculate a better one. Every round, light can bounce once more.
*/
SKYLIGHT_HEIGHTS :: 8
SKYLIGHT_SLOPES  :: 96
SKYLIGHT_LOWEST  :: -0.35 // slope of the Sun, 20 degrees below the horizon
GROUND_REFLECTS  :: 0.2

Skylight_Table :: [SKYLIGHT_HEIGHTS * SKYLIGHT_SLOPES][3]f32

// Relative to sunlight above the atmosphere, like the other table.
skylight_table :: proc(table: ^Skylight_Table, sunlight: ^Sunlight_Table) {
	BOUNCES :: 5
	next: Skylight_Table
	for bounce in 0..<BOUNCES {
		for row in 0..<SKYLIGHT_HEIGHTS {
			v := f64(row) / (SKYLIGHT_HEIGHTS - 1)
			for column in 0..<SKYLIGHT_SLOPES {
				slope := math.lerp(SKYLIGHT_LOWEST, 1.0, f64(column) / (SKYLIGHT_SLOPES - 1))
				next[row * SKYLIGHT_SLOPES + column] = sky_above(table, sunlight, v * v * ATMOSPHERE_TOP, slope, first = bounce == 0)
			}
		}
		table^ = next
	}
}

@(private="file")
sky_above :: proc(sky: ^Skylight_Table, sunlight: ^Sunlight_Table, height, sun_slope: f64, first: bool) -> (sum: [3]f32) {
	RINGS, SIDES, STEPS :: 6, 6, 14
	r          := ATMOSPHERE_RADIUS + height
	sun_across := math.sqrt(1 - sun_slope * sun_slope)
	for ring in 0..<RINGS {
		// These all count the same for a surface facing up, as light from the side is spread over a larger area.
		across := math.sqrt((f64(ring) + 0.5) / RINGS)
		slope  := math.sqrt(1 - across * across)
		end    := -r * slope + math.sqrt(max(r * r * slope * slope + (ATMOSPHERE_TOP - height) * (r + ATMOSPHERE_RADIUS + ATMOSPHERE_TOP), 0))
		for side in 0..<SIDES {
			// Half of the circle is enough, as the other half is the same.
			angle := across * sun_across * math.cos((f64(side) + 0.5) / SIDES * math.PI) + slope * sun_slope
			G :: 0.76
			rayleigh := 3 / (16 * math.PI) * (1 + angle * angle)
			mie      := 3 / (8 * math.PI) * (1 - G * G) * (1 + angle * angle) / ((2 + G * G) * math.pow(1 + G * G - 2 * G * angle, 1.5))

			air:   [3]f64
			light: [3]f32
			for i in 0..<STEPS {
				a, b := f64(i) / STEPS, f64(i + 1) / STEPS
				from, to := a * a * end, b * b * end
				t    := (from + to) / 2
				h    := max(math.sqrt(r * r + 2 * r * slope * t + t * t) - ATMOSPHERE_RADIUS, 0)
				here := [3]f64{math.exp(-h / 8000), math.exp(-h / 1200), max(0, 1 - abs(h - 25_000) / 15_000)} * (to - from)
				s    := clamp((r * sun_slope + t * angle) / (ATMOSPHERE_RADIUS + h), -1, 1)

				halfway  := air + here / 2
				absorbed := RAYLEIGH * halfway.x + MIE * 1.1 * halfway.y + OZONE * halfway.z
				passes   := vec3_f32({math.exp(-absorbed.r), math.exp(-absorbed.g), math.exp(-absorbed.b)})
				sun      := sunlight_from(sunlight, h, s)
				light    += passes * sun * vec3_f32(RAYLEIGH * here.x * rayleigh + MIE * here.y * mie)
				if !first {
					around := skylight_from(sky, h, s)
					around += (around + sun * f32(max(s, 0))) * GROUND_REFLECTS
					light  += passes * around * vec3_f32(RAYLEIGH * here.x + MIE * here.y) / (2 * math.PI)
				}
				air += here
			}
			sum += light
		}
	}
	return sum * math.PI / (RINGS * SIDES)
}

// The same as sunlight_at and sky_at in atmosphere.slang: a mix of the 4 closest values.
@(private="file")
sunlight_from :: proc(table: ^Sunlight_Table, height, slope: f64) -> [3]f32 {
	x := math.sqrt(clamp((slope - horizon_slope(height) + SUNLIGHT_BELOW) / SUNLIGHT_RANGE, 0, 1)) * (SUNLIGHT_SLOPES - 1)
	y := math.sqrt(clamp(height / ATMOSPHERE_TOP, 0, 1)) * (SUNLIGHT_HEIGHTS - 1)
	return table_mix(table[:], SUNLIGHT_SLOPES, x, y)
}

@(private="file")
skylight_from :: proc(table: ^Skylight_Table, height, slope: f64) -> [3]f32 {
	x := clamp((slope - SKYLIGHT_LOWEST) / (1 - SKYLIGHT_LOWEST), 0, 1) * (SKYLIGHT_SLOPES - 1)
	y := math.sqrt(clamp(height / ATMOSPHERE_TOP, 0, 1)) * (SKYLIGHT_HEIGHTS - 1)
	return table_mix(table[:], SKYLIGHT_SLOPES, x, y)
}

@(private="file")
table_mix :: proc(table: [][3]f32, columns: int, x, y: f64) -> [3]f32 {
	column := min(int(x), columns - 2)
	row    := min(int(y), len(table) / columns - 2)
	tx, ty := f32(x - f64(column)), f32(y - f64(row))
	at     := table[row * columns + column:]
	return (at[0] * (1 - tx) + at[1] * tx) * (1 - ty) + (at[columns] * (1 - tx) + at[columns + 1] * tx) * ty
}
