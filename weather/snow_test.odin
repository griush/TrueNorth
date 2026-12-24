package weather

import "core:log"
import "core:math"
import "core:testing"

@(private="file")
place :: proc(latitude, longitude: f64) -> [3]f64 { return direction(math.to_radians(latitude), math.to_radians(longitude)) }

// The average of a few years, on this day of the year.
@(private="file")
average_line :: proc(latitude, longitude: f64, day: int) -> (line, lowest, highest: f64) {
	s := new(Snow, context.temp_allocator)
	YEARS :: 12
	lowest, highest = 1e9, -1e9
	for year in 0..<YEARS {
		snow_make(s, (f64(year + 50) * 365.2425 + f64(day)) * DAY)
		l := snow_line(s, place(latitude, longitude))
		line   += l / YEARS
		lowest  = min(lowest, l)
		highest = max(highest, l)
	}
	return
}

@(test)
test_snow_line :: proc(t: ^testing.T) {
	Case :: struct { name: string, latitude, longitude: f64, day: int, low, high: f64 }
	for c in ([]Case{
		{"Pyrenees in February", 42.6, 1.0,    45,  500, 1800},
		{"Pyrenees in August",   42.6, 1.0,   225, 2900, 5500},
		{"Alps in February",     46.5, 9.0,    45, -500, 1200},
		{"Alps in August",       46.5, 9.0,   225, 2300, 3800},
		{"Svalbard in February", 78,   16,     45, -9000,   0},
		{"Kilimanjaro",          -3,   37.4,  130, 3700, 5000},
		{"New Zealand in August", -44, 170,   225, -500, 1700},
	}) {
		line, lowest, highest := average_line(c.latitude, c.longitude, c.day)
		log.infof("%s: %.0f m, from %.0f to %.0f", c.name, line, lowest, highest)
		testing.expectf(t, line >= c.low && line <= c.high, "%s: snow starts at %.0f m", c.name, line)
	}
	_, lowest, highest := average_line(42.6, 1, 45)
	testing.expect(t, highest - lowest > 200, "the weather should make a difference")
}

// In the Serra del Cadí (up to 2650 m) there is snow in winter, and hardly any from June to September.
@(test)
test_snow_seasons :: proc(t: ^testing.T) {
	SUMMIT :: 2650
	for month in 0..<12 {
		line, _, _ := average_line(42.28, 1.7, month * 30 + 15)
		switch month {
		case 0..=2: testing.expectf(t, line < 1800,         "month %d: snow starts at %.0f m", month + 1, line)
		case 5..=8: testing.expectf(t, line > SUMMIT + 250, "month %d: snow starts at %.0f m", month + 1, line)
		}
	}
}
