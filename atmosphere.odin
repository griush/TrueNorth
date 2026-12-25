package fsim

import "astronomy"
import "core:math"
import "core:math/linalg"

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
OZONE             :: [3]f64{2.5e-6, 1.88e-6, 0.085e-6}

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

/*
How much sunlight arrives in the shadow of the Earth, for lunar eclipses.

It isn't black there. The air around the Earth bends sunlight inwards, like a lens. That light went through more air than in any sunset, so
only red is left: from the Moon you would see all sunsets of the Earth at once, as a red ring around it.

We follow light that passes the Earth at each height to where it lands at the distance of the Moon, and count how much falls on each part of the
shadow. The Sun isn't a point, so we do that for many places on it. That is what makes the penumbra, without doing anything special for it.
*/
SHADOW_PARTS :: 64 // half of them for the umbra, and half for the penumbra

Shadow_Table :: [SHADOW_PARTS][3]f32

shadow_table :: proc(table: ^Shadow_Table) {
	MOON       :: 384_400_000.0 // m, the average. The table counts in umbras, so other distances are almost the same.
	SPREAD     :: MOON / astronomy.ASTRONOMICAL_UNIT
	SUN        :: astronomy.SUN_RADIUS * SPREAD // how large the image of the Sun would be there, through a tiny hole
	UMBRA      :: ATMOSPHERE_RADIUS * (1 + SPREAD) - SUN
	PENUMBRA   :: ATMOSPHERE_RADIUS * (1 + SPREAD) + SUN
	BENDS      :: 0.0201    // radians: light that touches the ground, on its way in and out together
	AIR_STEP   :: 250.0     // m
	SPACE_STEP :: 10_000.0
	RINGS, SIDES :: 12, 64  // places on the Sun

	light: [SHADOW_PARTS][3]f64
	for height := AIR_STEP / 2; ATMOSPHERE_RADIUS + height < PENUMBRA + SUN; {
		step   := AIR_STEP if height < ATMOSPHERE_TOP else SPACE_STEP
		passed := [3]f64{1, 1, 1}
		if height < ATMOSPHERE_TOP {
			passed  = sunlight_through_air(height, 0)
			passed *= passed // half of the way is in, and the other half out
			passed *= math.lerp(0.3, 1.0, math.smoothstep(0.0, 12_000.0, height)) // clouds and mountains are in the way
		}
		// Negative is on the other side of the middle.
		lands  := (ATMOSPHERE_RADIUS + height) * (1 + SPREAD) - MOON * BENDS * math.exp(-height / 8000)
		amount := 2 * math.PI * (ATMOSPHERE_RADIUS + height) * (1 + SPREAD) * (1 + SPREAD) * step
		for ring in 0..<RINGS {
			from   := math.sqrt((f64(ring) + 0.5) / RINGS)
			bright := (0.4 + 0.6 * math.sqrt(1 - from * from)) / 0.8 // the Sun is darker at its edge
			for side in 0..<SIDES {
				angle := (f64(side) + 0.5) / SIDES * math.PI // the other half is the same
				away  := math.sqrt(max(lands * lands + from * from * SUN * SUN + 2 * lands * from * SUN * math.cos(angle), 0))
				part  := int(shadow_part(away, UMBRA, PENUMBRA))
				if part < SHADOW_PARTS { light[part] += passed * (amount * bright / (RINGS * SIDES)) }
			}
		}
		height += step
	}
	for &part, i in light {
		HALF :: SHADOW_PARTS / 2
		edge :: proc(i: int) -> f64 {
			return UMBRA * f64(i) / HALF if i < HALF else math.lerp(UMBRA, PENUMBRA, f64(i - HALF) / HALF)
		}
		from, to := edge(i), edge(i + 1)
		part /= math.PI * (to * to - from * from)
		table[i] = vec3_f32({min(part.r, 1), min(part.g, 1), min(part.b, 1)})
	}
}

// Which part of the table belongs to a place, `away` from the middle of the shadow. The same as in sky.slang.
@(private="file")
shadow_part :: proc(away, umbra, penumbra: f64) -> f64 {
	return (away / umbra if away < umbra else 1 + (away - umbra) / (penumbra - umbra)) * SHADOW_PARTS / 2
}

shadow_light :: proc(table: ^Shadow_Table, shadow: astronomy.Earth_Shadow, away: f64) -> [3]f64 {
	x := shadow_part(away, shadow.umbra, shadow.penumbra) - 0.5 // values are for the middle of each part
	if x >= SHADOW_PARTS - 1 { return 1 }
	x  = max(x, 0)
	i := min(int(x), SHADOW_PARTS - 2)
	a, b := table[i], table[i + 1]
	t := x - f64(i)
	return {math.lerp(f64(a.r), f64(b.r), t), math.lerp(f64(a.g), f64(b.g), t), math.lerp(f64(a.b), f64(b.b), t)}
}

// How much light the Moon still gets in an eclipse: all of it together, and the place that gets most. 1 is a normal full Moon.
moon_in_shadow :: proc(table: ^Shadow_Table, shadow: astronomy.Earth_Shadow) -> (average, brightest: f64) {
	luminance :: proc(c: [3]f64) -> f64 { return 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b }
	SIDE :: 12
	middle := linalg.length(shadow.moon)
	count: f64
	for i in 0..<SIDE * SIDE {
		p := ([2]f64{f64(i % SIDE), f64(i / SIDE)} + 0.5) / SIDE * 2 - 1
		if linalg.dot(p, p) > 1 { continue }
		p       *= astronomy.MOON_RADIUS
		average += luminance(shadow_light(table, shadow, linalg.length([2]f64{middle + p.x, p.y})))
		count   += 1
	}
	return average / count, luminance(shadow_light(table, shadow, middle + astronomy.MOON_RADIUS))
}
