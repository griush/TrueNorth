/*
Where the Sun, the Moon and the stars are at any moment, seen from the turning Earth.

Astronomers use axes that don't turn: z through the north pole, and x towards the point where the Sun
crosses the equator in March. Everything is calculated in those "equatorial" axes first, and then turned
into the Earth-fixed axes of package earth. That last step alone makes everything rise and set.

The formulas are from Jean Meeus, Astronomical Algorithms, shortened to the largest terms. The Sun is off
by about 0.01 degrees and the Moon by about 0.02, while both are 0.5 degrees wide in the sky.
*/
package astronomy

import "core:math"
import "core:math/linalg"

SUN_RADIUS        :: 695_700_000.0      // m
MOON_RADIUS       :: 1_737_400.0        // m
ASTRONOMICAL_UNIT :: 149_597_870_700.0  // m, the average distance to the Sun

// Seconds since 1970 UTC, as in core:time.
Time :: distinct f64

@(private) DEG :: math.RAD_PER_DEG

// Days since noon on January 1st, 2000 ("J2000"), which is what the formulas count from.
@(private)
days :: proc(time: Time) -> f64 {
	return f64(time) / 86400 - 10957.5
}

// Centuries since J2000, but of perfectly even time. The Earth slows down, so UTC lags behind it.
@(private)
centuries :: proc(time: Time) -> f64 {
	EVEN_TIME_AHEAD :: 69.2 // s, and changes by less than a second per year
	return (days(time) + EVEN_TIME_AHEAD / 86400.0) / 36525
}

// How far the Earth has turned.
sidereal_angle :: proc(time: Time) -> f64 {
	d := days(time)
	t := d / 36525
	return math.mod(280.46061837 + 360.98564736629 * d + 0.000387933 * t * t, 360) * DEG
}

@(private)
rotate_z :: proc(angle: f64) -> matrix[3, 3]f64 {
	s, c := math.sincos(angle)
	return {
		c, -s, 0,
		s,  c, 0,
		0,  0, 1,
	}
}

@(private)
rotate_x :: proc(angle: f64) -> matrix[3, 3]f64 {
	s, c := math.sincos(angle)
	return {
		1, 0,  0,
		0, c, -s,
		0, s,  c,
	}
}

@(private)
rotate_y :: proc(angle: f64) -> matrix[3, 3]f64 {
	s, c := math.sincos(angle)
	return {
		 c, 0, s,
		 0, 1, 0,
		-s, 0, c,
	}
}

// Takes equatorial axes of this moment to Earth-fixed ones.
@(private)
earth_from_equatorial :: proc(time: Time) -> matrix[3, 3]f64 {
	return rotate_z(-sidereal_angle(time))
}

/*
The Earth's axis slowly wobbles like a spinning top, once every 26,000 years. Star catalogs are for the
year 2000, and by now everything has moved by a third of a degree.
*/
@(private)
precession :: proc(time: Time) -> matrix[3, 3]f64 {
	T := centuries(time)
	ARCSEC :: DEG / 3600
	zeta  := (2306.2181 * T + 0.30188 * T * T + 0.017998 * T * T * T) * ARCSEC
	z     := (2306.2181 * T + 1.09468 * T * T + 0.018203 * T * T * T) * ARCSEC
	theta := (2004.3109 * T - 0.42665 * T * T - 0.041833 * T * T * T) * ARCSEC
	return rotate_z(z) * rotate_y(-theta) * rotate_z(zeta)
}

// Takes directions from a star catalog (J2000) to Earth-fixed axes.
stars_orientation :: proc(time: Time) -> quaternion256 {
	return linalg.quaternion_from_matrix3_f64(earth_from_equatorial(time) * precession(time))
}

@(private)
ecliptic_tilt :: proc(T: f64) -> f64 { return (23.4392911 - 0.0130042 * T) * DEG }

// Longitude and latitude along the path of the Sun ("ecliptic"), to equatorial axes. That path is tilted
// by the 23.4 degrees that give us seasons.
@(private)
equatorial_from_ecliptic :: proc(longitude, latitude: f64, T: f64) -> [3]f64 {
	tilt := ecliptic_tilt(T)
	sin_lon, cos_lon   := math.sincos(longitude)
	sin_lat, cos_lat   := math.sincos(latitude)
	sin_tilt, cos_tilt := math.sincos(tilt)
	y := cos_lat * sin_lon
	return {cos_lat * cos_lon, y * cos_tilt - sin_lat * sin_tilt, y * sin_tilt + sin_lat * cos_tilt}
}

// In radians and meters.
@(private)
sun_ecliptic :: proc(T: f64) -> (longitude, distance: f64) {
	mean_longitude := 280.46646 + 36000.76983 * T + 0.0003032 * T * T
	M := (357.52911 + 35999.05029 * T - 0.0001537 * T * T) * DEG
	e := 0.016708634 - 0.000042037 * T

	// The Earth's path is an ellipse, on which it moves faster when it's closer to the Sun.
	center := (1.914602 - 0.004817 * T) * math.sin(M) + (0.019993 - 0.000101 * T) * math.sin(2 * M) + 0.000289 * math.sin(3 * M)
	ABERRATION :: -0.00569 // degrees: the light is 8 minutes old
	longitude = (mean_longitude + center + ABERRATION) * DEG
	distance  = 1.000001018 * (1 - e * e) / (1 + e * math.cos(M + center * DEG)) * ASTRONOMICAL_UNIT
	return
}

@(private)
Moon_Term :: struct {
	D, M, Mm, F: f64,
	longitude:   f64, // millionths of a degree
	distance:    f64, // meters
}

@(private)
Moon_Latitude_Term :: struct {
	D, M, Mm, F: f64,
	latitude:    f64,
}

/*
The Moon is pulled by the Earth and the Sun at the same time, so its path is messy. Each line is one
wobble: a combination of four angles, and how much it changes the Moon's position.
*/
@(private, rodata)
MOON_TERMS := [?]Moon_Term{
	{0,  0,  1,  0, 6288774, -20905355},
	{2,  0, -1,  0, 1274027,  -3699111},
	{2,  0,  0,  0,  658314,  -2955968},
	{0,  0,  2,  0,  213618,   -569925},
	{0,  1,  0,  0, -185116,     48888},
	{0,  0,  0,  2, -114332,     -3149},
	{2,  0, -2,  0,   58793,    246158},
	{2, -1, -1,  0,   57066,   -152138},
	{2,  0,  1,  0,   53322,   -170733},
	{2, -1,  0,  0,   45758,   -204586},
	{0,  1, -1,  0,  -40923,   -129620},
	{1,  0,  0,  0,  -34720,    108743},
	{0,  1,  1,  0,  -30383,    104755},
	{2,  0,  0, -2,   15327,     10321},
	{0,  0,  1,  2,  -12528,         0},
	{0,  0,  1, -2,   10980,     79661},
	{4,  0, -1,  0,   10675,    -34782},
	{0,  0,  3,  0,   10034,    -23210},
	{4,  0, -2,  0,    8548,    -21636},
	{2,  1, -1,  0,   -7888,     24208},
	{2,  1,  0,  0,   -6766,     30824},
	{1,  0, -1,  0,   -5163,     -8379},
	{1,  1,  0,  0,    4987,    -16675},
	{2, -1,  1,  0,    4036,    -12831},
	{2,  0,  2,  0,    3994,    -10445},
	{4,  0,  0,  0,    3861,    -11650},
	{2,  0, -3,  0,    3665,     14403},
}

@(private, rodata)
MOON_LATITUDE_TERMS := [?]Moon_Latitude_Term{
	{0,  0,  0,  1, 5128122},
	{0,  0,  1,  1,  280602},
	{0,  0,  1, -1,  277693},
	{2,  0,  0, -1,  173237},
	{2,  0, -1,  1,   55413},
	{2,  0, -1, -1,   46271},
	{2,  0,  0,  1,   32573},
	{0,  0,  2,  1,   17198},
	{2,  0,  1, -1,    9266},
	{0,  0,  2, -1,    8822},
	{2, -1,  0, -1,    8216},
	{2,  0, -2, -1,    4324},
	{2,  0,  1,  1,    4200},
}

// In radians and meters.
@(private)
moon_ecliptic :: proc(T: f64) -> (longitude, latitude, distance: f64) {
	mean := 218.3164477 + 481267.88123421 * T - 0.0015786 * T * T
	D    := (297.8501921 + 445267.1114034  * T - 0.0018819 * T * T) * DEG // angle between Moon and Sun
	M    := (357.5291092 + 35999.0502909   * T - 0.0001536 * T * T) * DEG // the Earth's place on its ellipse
	Mm   := (134.9633964 + 477198.8675055  * T + 0.0087414 * T * T) * DEG // the Moon's place on its ellipse
	F    := (93.2720950  + 483202.0175233  * T - 0.0036539 * T * T) * DEG // since it last crossed the ecliptic
	E    := 1 - 0.002516 * T - 0.0000074 * T * T // the Earth's path slowly becomes rounder

	sum_longitude, sum_latitude, sum_distance: f64
	for term in MOON_TERMS {
		angle := term.D * D + term.M * M + term.Mm * Mm + term.F * F
		scale := E if term.M != 0 else 1
		sum_longitude += term.longitude * scale * math.sin(angle)
		sum_distance  += term.distance  * scale * math.cos(angle)
	}
	for term in MOON_LATITUDE_TERMS {
		angle := term.D * D + term.M * M + term.Mm * Mm + term.F * F
		scale := E if term.M != 0 else 1
		sum_latitude += term.latitude * scale * math.sin(angle)
	}
	longitude = (mean + sum_longitude * 1e-6) * DEG
	latitude  = sum_latitude * 1e-6 * DEG
	distance  = 385_000_560 + sum_distance
	return
}

// In meters from the center of the Earth, in Earth-fixed axes.
sun_position :: proc(time: Time) -> [3]f64 {
	T := centuries(time)
	longitude, distance := sun_ecliptic(T)
	return earth_from_equatorial(time) * equatorial_from_ecliptic(longitude, 0, T) * distance
}

// In meters from the center of the Earth, in Earth-fixed axes. The Moon is so close that it is in a
// noticeably different direction for people on opposite sides of the Earth.
moon_position :: proc(time: Time) -> [3]f64 {
	T := centuries(time)
	longitude, latitude, distance := moon_ecliptic(T)
	return earth_from_equatorial(time) * equatorial_from_ecliptic(longitude, latitude, T) * distance
}

/*
Takes the Moon's own axes to Earth-fixed ones: x out of the middle of the side that we see, and z through its north pole.

The Moon turns once per orbit, so it always shows us the same side. Almost: it turns evenly, but moves faster when it's
closer to us, and its axis is tilted. So it seems to nod and shake its head a little ("libration"), and we get to see 59% of it.
*/
moon_orientation :: proc(time: Time) -> quaternion256 {
	TILT :: 1.54242 * DEG // of the Moon's equator, to the ecliptic
	T    := centuries(time)
	node := (125.0445479 - 1934.1362891  * T + 0.0020754 * T * T) * DEG // where its orbit crosses the ecliptic
	F    := (93.2720950  + 483202.0175233 * T - 0.0036539 * T * T) * DEG // since it last did that, on average
	return linalg.quaternion_from_matrix3_f64(
		earth_from_equatorial(time) * rotate_x(ecliptic_tilt(T)) * rotate_z(node) * rotate_x(-TILT) * rotate_z(F + math.PI))
}
