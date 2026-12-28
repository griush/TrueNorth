/*
Ephemerides of the Sun, the Moon and the stars, in Earth-fixed coordinates.

Positions are computed in equatorial coordinates, an inertial frame with z towards the celestial north pole and x towards the vernal equinox. They are
then transformed to the Earth-fixed frame of package earth, which accounts for the diurnal motion.

Algorithms from Jean Meeus, Astronomical Algorithms. Maximum deviation from the JPL ephemerides: 3 arcseconds for the Sun and 8 for the Moon, at an
apparent diameter of 1900. Eclipses require this accuracy, as 4 arcseconds displace the shadow of the Moon by about 7 km.
*/
package astronomy

import "core:math"
import "core:math/linalg"

SUN_RADIUS        :: 695_700_000.0      // m
MOON_RADIUS       :: 1_737_400.0        // m
ASTRONOMICAL_UNIT :: 149_597_870_700.0  // m

// Unix time in seconds (UTC), as in core:time.
Time :: distinct f64

@(private) DEG :: math.RAD_PER_DEG

// Days since the epoch J2000 (January 1st, 2000, 12:00).
@(private)
days :: proc(time: Time) -> f64 {
	return f64(time) / 86400 - 10957.5
}

// Julian centuries since J2000 in Terrestrial Time, which is uniform, unlike UTC.
@(private)
centuries :: proc(time: Time) -> f64 {
	EVEN_TIME_AHEAD :: 69.2 // s, Delta T. Changes by less than a second per year.
	return (days(time) + EVEN_TIME_AHEAD / 86400.0) / 36525
}

// Sidereal time.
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

// Rotation from equatorial coordinates of date to the Earth-fixed frame.
@(private)
earth_from_equatorial :: proc(time: Time) -> matrix[3, 3]f64 {
	return rotate_z(-sidereal_angle(time))
}

/*
Axial precession, with a period of 26,000 years. Star catalogues refer to J2000, a difference of about a third of a degree at present.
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

// Rotation from J2000 catalogue coordinates to the Earth-fixed frame.
stars_orientation :: proc(time: Time) -> quaternion256 {
	return linalg.quaternion_from_matrix3_f64(earth_from_equatorial(time) * precession(time))
}

@(private)
ecliptic_tilt :: proc(T: f64) -> f64 { return (23.4392911 - 0.0130042 * T) * DEG }

// Ecliptic longitude and latitude to equatorial coordinates, using the obliquity of 23.4 degrees.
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
	size, phase, speed: f64, // amplitude in 1e-8 rad, phase in rad, frequency in rad per millennium
}

/*
Truncated VSOP87 series for the heliocentric position of the Earth. Periodic terms for the elliptical orbit and the perturbations by the Moon and
planets. The first group is of order 0 in time, followed by the coefficients of T and T², with T in millennia.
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

// Radians and meters.
@(private)
sun_ecliptic :: proc(T: f64) -> (longitude, distance: f64) {
	add :: proc(terms: []Sun_Term, t: f64) -> (sum: f64) {
		for term in terms { sum += term.size * math.cos(term.phase + term.speed * t) }
		return sum * 1e-8
	}
	ABERRATION :: -20.49 / 3600.0 * DEG // light travel time of 8 minutes
	t        := T / 10
	earth    := add(SUN_TERMS[:], t) + add(SUN_TERMS_CHANGE[:], t) * t + add(SUN_TERMS_CHANGE_2[:], t) * t * t
	longitude = earth + math.PI + ABERRATION // geocentric longitude is opposite

	M      := (357.52911 + 35999.05029 * T - 0.0001537 * T * T) * DEG
	e      := 0.016708634 - 0.000042037 * T
	center := ((1.914602 - 0.004817 * T) * math.sin(M) + (0.019993 - 0.000101 * T) * math.sin(2 * M)) * DEG
	distance = 1.000001018 * (1 - e * e) / (1 + e * math.cos(M + center)) * ASTRONOMICAL_UNIT
	return
}

@(private)
Moon_Term :: struct {
	D, M, Mm, F: f64,
	longitude:   f64, // 1e-6 degrees
	distance:    f64, // m
}

@(private)
Moon_Latitude_Term :: struct {
	D, M, Mm, F: f64,
	latitude:    f64,
}

/*
Truncated lunar theory (ELP2000). Each row is a periodic term: the multiples of the four fundamental arguments, and the amplitudes in longitude
and distance.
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

// Radians and meters.
@(private)
moon_ecliptic :: proc(T: f64) -> (longitude, latitude, distance: f64) {
	mean := 218.3164477 + 481267.88123421 * T - 0.0015786 * T * T
	D    := (297.8501921 + 445267.1114034  * T - 0.0018819 * T * T) * DEG // mean elongation of the Moon
	M    := (357.5291092 + 35999.0502909   * T - 0.0001536 * T * T) * DEG // mean anomaly of the Sun
	Mm   := (134.9633964 + 477198.8675055  * T + 0.0087414 * T * T) * DEG // mean anomaly of the Moon
	F    := (93.2720950  + 483202.0175233  * T - 0.0036539 * T * T) * DEG // argument of latitude
	E    := 1 - 0.002516 * T - 0.0000074 * T * T // decreasing eccentricity of the Earth's orbit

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
	// Additive terms: perturbations by Venus and Jupiter, and the flattening of the Earth.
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

// Meters from the center of the Earth, Earth-fixed.
sun_position :: proc(time: Time) -> [3]f64 {
	T := centuries(time)
	longitude, distance := sun_ecliptic(T)
	return earth_from_equatorial(time) * equatorial_from_ecliptic(longitude, 0, T) * distance
}

// Whether a solar eclipse is visible anywhere on Earth. The lunar parallax across the Earth is 2 degrees.
eclipse_somewhere :: proc(time: Time) -> bool {
	sun, moon := linalg.normalize(sun_position(time)), linalg.normalize(moon_position(time))
	return linalg.dot(sun, moon) > 0 && linalg.length(linalg.cross(sun, moon)) < 0.027
}

/*
Geometry of a lunar eclipse. The umbra is the region of total occultation of the Sun by the Earth, and the penumbra that of partial
occultation.
*/
Earth_Shadow :: struct {
	moon:     [3]f64, // m, from the shadow axis to the center of the Moon, Earth-fixed
	umbra:    f64,    // m, radius
	penumbra: f64,
}

// `ok` is false if the Moon is outside of the penumbra.
earth_shadow :: proc(time: Time) -> (shadow: Earth_Shadow, ok: bool) {
	EARTH_RADIUS :: 6_378_137.0
	sun, moon    := sun_position(time), moon_position(time)
	sun_distance := linalg.length(sun)
	sun          /= sun_distance
	behind       := -linalg.dot(moon, sun) // distance beyond the Earth
	if behind < 0 { return }
	shadow.moon     = moon + sun * behind
	shadow.umbra    = EARTH_RADIUS - behind * (SUN_RADIUS - EARTH_RADIUS) / sun_distance
	shadow.penumbra = EARTH_RADIUS + behind * (SUN_RADIUS + EARTH_RADIUS) / sun_distance
	return shadow, linalg.length(shadow.moon) < shadow.penumbra + MOON_RADIUS
}

// Meters from the center of the Earth, Earth-fixed. Lunar parallax is significant, so the direction depends on the observer.
moon_position :: proc(time: Time) -> [3]f64 {
	T := centuries(time)
	longitude, latitude, distance := moon_ecliptic(T)
	return earth_from_equatorial(time) * equatorial_from_ecliptic(longitude, latitude, T) * distance
}

/*
Rotation from the selenographic frame to the Earth-fixed frame: x points to the center of the near side, and z to the lunar north pole.

Rotation is synchronous. Libration results from the orbital eccentricity and the axial tilt, which makes 59% of the surface visible over time.
*/
moon_orientation :: proc(time: Time) -> quaternion256 {
	TILT :: 1.54242 * DEG // inclination of the lunar equator to the ecliptic
	T    := centuries(time)
	node := (125.0445479 - 1934.1362891  * T + 0.0020754 * T * T) * DEG // longitude of the ascending node
	F    := (93.2720950  + 483202.0175233 * T - 0.0036539 * T * T) * DEG // mean argument of latitude
	return linalg.quaternion_from_matrix3_f64(
		earth_from_equatorial(time) * rotate_x(ecliptic_tilt(T)) * rotate_z(node) * rotate_x(-TILT) * rotate_z(F + math.PI))
}
