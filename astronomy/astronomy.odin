/*
Where the Sun, the Moon and the stars are at any moment, seen from the turning Earth.

Astronomers use axes that don't turn: z through the north pole, and x towards the point where the Sun
crosses the equator in March. Everything is calculated in those "equatorial" axes first, and then turned
into the Earth-fixed axes of package earth. That last step alone makes everything rise and set.

The formulas are from Jean Meeus, Astronomical Algorithms. Compared to those of JPL, which sends probes to other planets, the Sun is
off by less than 3 arcseconds and the Moon by less than 8, while both are 1900 wide in the sky. Eclipses need that: 4 arcseconds
move the shadow of the Moon by about 7 km.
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

@(private)
Sun_Term :: struct {
	size, phase, speed: f64, // hundred millionths of a radian, radians, and radians per thousand years
}

/*
The Earth's path is an ellipse, on which it moves faster when it's closer to the Sun. And then the Moon and the other planets pull it
a bit back and forth. Added up, these waves give its place. The first group is for the year 2000. The others are how that changes in
a thousand years, and how that change changes. It's the start of a theory called VSOP87.
*/
@(private, rodata)
SUN_TERMS := [?]Sun_Term{
	{175347046, 0, 0},
	{3341656, 4.6692568, 6283.0758500},
	{34894, 4.62610, 12566.15170},
	{3497, 2.7441, 5753.3849},
	{3418, 2.8289, 3.5231},
	{3136, 3.6277, 77713.7715},
	{2676, 4.4181, 7860.4194},
	{2343, 6.1352, 3930.2097},
	{1324, 0.7425, 11506.7698},
	{1273, 2.0371, 529.6910},
	{1199, 1.1096, 1577.3435},
	{990, 5.233, 5884.927},
	{902, 2.045, 26.298},
	{857, 3.508, 398.149},
	{780, 1.179, 5223.694},
	{753, 2.533, 5507.553},
	{505, 4.583, 18849.228},
	{492, 4.205, 775.523},
	{357, 2.920, 0.067},
	{317, 5.849, 11790.629},
	{284, 1.899, 796.298},
	{271, 0.315, 10977.079},
}

@(private, rodata)
SUN_TERMS_CHANGE := [?]Sun_Term{
	{628331966747, 0, 0},
	{206059, 2.678235, 6283.075850},
	{4303, 2.6351, 12566.1517},
	{425, 1.590, 3.523},
	{119, 5.796, 26.298},
	{109, 2.966, 1577.344},
	{93, 2.59, 18849.23},
	{72, 1.14, 529.69},
}

@(private, rodata)
SUN_TERMS_CHANGE_2 := [?]Sun_Term{
	{52919, 0, 0},
	{8720, 1.0721, 6283.0758},
	{309, 0.867, 12566.152},
}

// In radians and meters.
@(private)
sun_ecliptic :: proc(T: f64) -> (longitude, distance: f64) {
	add :: proc(terms: []Sun_Term, t: f64) -> (sum: f64) {
		for term in terms { sum += term.size * math.cos(term.phase + term.speed * t) }
		return sum * 1e-8
	}
	ABERRATION :: -20.49 / 3600.0 * DEG // the light is 8 minutes old
	t        := T / 10
	earth    := add(SUN_TERMS[:], t) + add(SUN_TERMS_CHANGE[:], t) * t + add(SUN_TERMS_CHANGE_2[:], t) * t * t
	longitude = earth + math.PI + ABERRATION // we see the Sun on the other side

	M      := (357.52911 + 35999.05029 * T - 0.0001537 * T * T) * DEG
	e      := 0.016708634 - 0.000042037 * T
	center := ((1.914602 - 0.004817 * T) * math.sin(M) + (0.019993 - 0.000101 * T) * math.sin(2 * M)) * DEG
	distance = 1.000001018 * (1 - e * e) / (1 + e * math.cos(M + center)) * ASTRONOMICAL_UNIT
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
	{0,  1, -2,  0,   -2689,     -7003},
	{2,  0, -1,  2,   -2602,         0},
	{2, -1, -2,  0,    2390,     10056},
	{1,  0,  1,  0,   -2348,      6322},
	{2, -2,  0,  0,    2236,     -9884},
	{0,  1,  2,  0,   -2120,      5751},
	{0,  2,  0,  0,   -2069,         0},
	{2, -2, -1,  0,    2048,     -4950},
	{2,  0,  1, -2,   -1773,      4130},
	{2,  0,  0,  2,   -1595,         0},
	{4, -1, -1,  0,    1215,     -3958},
	{0,  0,  2,  2,   -1110,         0},
	{3,  0, -1,  0,    -892,      3258},
	{2,  1,  1,  0,    -810,      2616},
	{4, -1, -2,  0,     759,     -1897},
	{0,  2, -1,  0,    -713,     -2117},
	{2,  2, -1,  0,    -700,      2354},
	{2,  1, -2,  0,     691,         0},
	{2, -1,  0, -2,     596,         0},
	{4,  0,  1,  0,     549,     -1423},
	{0,  0,  4,  0,     537,     -1117},
	{4, -1,  0,  0,     520,     -1571},
	{1,  0, -2,  0,    -487,     -1739},
	{2,  1,  0, -2,    -399,         0},
	{0,  0,  2, -2,    -381,     -4421},
	{1,  1,  1,  0,     351,         0},
	{3,  0, -2,  0,    -340,         0},
	{4,  0, -3,  0,     330,         0},
	{2, -1,  2,  0,     327,         0},
	{0,  2,  1,  0,    -323,      1165},
	{1,  1, -1,  0,     299,         0},
	{2,  0,  3,  0,     294,         0},
	{2,  0, -1, -2,       0,      8752},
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
	{2,  1,  0, -1,   -3359},
	{2, -1, -1,  1,    2463},
	{2, -1,  0,  1,    2211},
	{2, -1, -1, -1,    2065},
	{0,  1, -1, -1,   -1870},
	{4,  0, -1, -1,    1828},
	{0,  1,  0,  1,   -1794},
	{0,  0,  0,  3,   -1749},
	{0,  1, -1,  1,   -1565},
	{1,  0,  0,  1,   -1491},
	{0,  1,  1,  1,   -1475},
	{0,  1,  1, -1,   -1410},
	{0,  1,  0, -1,   -1344},
	{1,  0,  0, -1,   -1335},
	{0,  0,  3,  1,    1107},
	{4,  0,  0, -1,    1021},
	{4,  0, -1,  1,     833},
	{0,  0,  1, -3,     777},
	{4,  0, -2,  1,     671},
	{2,  0,  0, -3,     607},
	{2,  0,  2, -1,     596},
	{2, -1,  1, -1,     491},
	{2,  0, -2,  1,    -451},
	{0,  0,  3, -1,     439},
	{2,  0,  2,  1,     422},
	{2,  0, -3, -1,     421},
	{2,  1, -1,  1,    -366},
	{2,  1,  0,  1,    -351},
	{4,  0,  0,  1,     331},
	{2, -1,  1,  1,     315},
	{2, -2,  0, -1,     302},
	{0,  0,  1,  3,    -283},
	{2,  1,  1, -1,    -229},
	{1,  1,  0, -1,     223},
	{1,  1,  0,  1,     223},
	{0,  1, -2, -1,    -220},
	{2,  1, -1, -1,    -220},
	{1,  0,  1,  1,    -185},
	{2, -1, -2, -1,     181},
	{0,  1,  2,  1,    -177},
	{4,  0, -2, -1,     176},
	{4, -1, -1, -1,     166},
	{1,  0,  1, -1,    -164},
	{4,  0,  1, -1,     132},
	{1,  0, -1, -1,    -119},
	{4, -1,  0, -1,     115},
	{2, -2,  0,  1,     107},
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
		scale := math.pow(E, abs(term.M))
		sum_longitude += term.longitude * scale * math.sin(angle)
		sum_distance  += term.distance  * scale * math.cos(angle)
	}
	for term in MOON_LATITUDE_TERMS {
		angle := term.D * D + term.M * M + term.Mm * Mm + term.F * F
		scale := math.pow(E, abs(term.M))
		sum_latitude += term.latitude * scale * math.sin(angle)
	}
	// The pull of Venus and Jupiter, and the Earth isn't a sphere.
	L     := mean * DEG
	venus := (119.75 + 131.849 * T) * DEG
	sum_longitude += 3958 * math.sin(venus) + 1962 * math.sin(L - F) + 318 * math.sin((53.09 + 479264.290 * T) * DEG)
	sum_latitude  += 382 * math.sin((313.45 + 481266.484 * T) * DEG) + 175 * (math.sin(venus - F) + math.sin(venus + F))
	sum_latitude  += 127 * math.sin(L - Mm) - 115 * math.sin(L + Mm) - 2235 * math.sin(L)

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

// If the Moon hides a part of the Sun somewhere on the Earth. From one side of it to the other, the Moon moves 2 degrees in the sky.
eclipse_somewhere :: proc(time: Time) -> bool {
	sun, moon := linalg.normalize(sun_position(time)), linalg.normalize(moon_position(time))
	return linalg.dot(sun, moon) > 0 && linalg.length(linalg.cross(sun, moon)) < 0.027
}

/*
The shadow of the Earth, where the Moon passes through it in a lunar eclipse. It has two parts: in the umbra the Earth hides all of the
Sun, and in the penumbra around it only a piece.
*/
Earth_Shadow :: struct {
	moon:     [3]f64, // m, from the middle of the shadow to the center of the Moon, in Earth-fixed axes
	umbra:    f64,    // m, from the middle to its edge
	penumbra: f64,
}

// `ok` is false if the shadow doesn't touch the Moon.
earth_shadow :: proc(time: Time) -> (shadow: Earth_Shadow, ok: bool) {
	EARTH_RADIUS :: 6_378_137.0
	sun, moon    := sun_position(time), moon_position(time)
	sun_distance := linalg.length(sun)
	sun          /= sun_distance
	behind       := -linalg.dot(moon, sun) // the Earth
	if behind < 0 { return }
	shadow.moon     = moon + sun * behind
	shadow.umbra    = EARTH_RADIUS - behind * (SUN_RADIUS - EARTH_RADIUS) / sun_distance
	shadow.penumbra = EARTH_RADIUS + behind * (SUN_RADIUS + EARTH_RADIUS) / sun_distance
	return shadow, linalg.length(shadow.moon) < shadow.penumbra + MOON_RADIUS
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
