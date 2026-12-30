package truenorth

import "astronomy"
import "core:fmt"
import "core:log"
import "core:math"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

/*
Local civil time. Zone rules, including daylight saving time, come from the tz database of the operating system. The zone of a location is that of
the nearest city in the list, which can be wrong near borders.
*/
Clock :: struct {
	zones: []Time_Zone,
	text:  []u8, // backing storage of the names
	name:  string,
	rules: ^datetime.TZ_Region, // nil if the system has no rules for this name
}

Time_Zone :: struct {
	latitude, longitude: f64, // degrees
	name:                string,
}

clock_create :: proc() -> (clock: Clock) {
	clock.text, _ = asset_read("earth/timezones.txt", "local time is derived from longitude, without DST")
	zones: [dynamic]Time_Zone
	text := string(clock.text)
	for line in strings.split_lines_iterator(&text) {
		if line == "" || line[0] == '#' { continue }
		words := strings.fields(line, context.temp_allocator)
		if len(words) != 3 { continue }
		latitude, latitude_ok   := strconv.parse_f64(words[0])
		longitude, longitude_ok := strconv.parse_f64(words[1])
		if latitude_ok && longitude_ok { append(&zones, Time_Zone{latitude, longitude, words[2]}) }
	}
	clock.zones = zones[:]
	return
}

clock_destroy :: proc(clock: ^Clock) {
	timezone.region_destroy(clock.rules)
	delete(clock.zones)
	delete(clock.text)
	clock^ = {}
}

// Finds the time zone of a location, in degrees.
clock_move :: proc(clock: ^Clock, latitude, longitude: f64) {
	closest: string
	least := math.INF_F64
	for zone in clock.zones {
		// Approximate metric, sufficient for comparison.
		across := math.remainder(zone.longitude - longitude, 360) * math.cos(latitude * math.RAD_PER_DEG)
		away   := across * across + (zone.latitude - latitude) * (zone.latitude - latitude)
		if away < least { closest, least = zone.name, away }
	}
	if closest == clock.name { return }

	timezone.region_destroy(clock.rules)
	clock.name = closest
	ok: bool
	clock.rules, ok = timezone.region_load(closest)
	if !ok {
		log.warnf("Time zone %s not found on this system: local time there is derived from longitude", closest)
		clock.rules = nil
	}
}

// Offset from UTC at this location, in seconds.
clock_offset :: proc(clock: Clock, longitude: f64, now: astronomy.Time) -> f64 {
	utc := time.unix(i64(now), 0)
	if clock.rules != nil {
		if date, date_ok := time.time_to_datetime(utc); date_ok {
			if local, ok := timezone.datetime_to_tz(date, clock.rules); ok {
				local.tz = nil
				if moment, moment_ok := time.datetime_to_time(local); moment_ok { return time.duration_seconds(time.diff(utc, moment)) }
			}
		}
	}
	return math.round(longitude / 15) * 3600
}

// Local time at this location, in hours from 0 to 24.
clock_hour :: proc(clock: ^Clock, latitude, longitude: f64, now: astronomy.Time) -> f64 {
	clock_move(clock, latitude, longitude)
	days := (f64(now) + clock_offset(clock^, longitude, now)) / SECONDS_PER_DAY
	return (days - math.floor(days)) * 24
}

// Converts local time to an absolute time. Days beyond the end of the month are clamped, such as February 30.
clock_moment :: proc(clock: Clock, longitude: f64, year, month, day, hour, minute: int) -> astronomy.Time {
	last, _    := datetime.last_day_of_month(i64(year), i8(month))
	ordinal, _ := datetime.components_to_ordinal(i64(year), i8(month), min(i8(day), last))
	days       := ordinal - datetime.unsafe_date_to_ordinal({1970, 1, 1})
	local      := astronomy.Time(days * SECONDS_PER_DAY + i64(hour * 3600 + minute * 60))
	// The offset depends on the result, so iterate. Two iterations suffice, including at DST transitions.
	moment := local - astronomy.Time(clock_offset(clock, longitude, local))
	return local - astronomy.Time(clock_offset(clock, longitude, moment))
}

date_at :: proc(now: astronomy.Time) -> (year, month, day, hour, minute: int) {
	seconds := i64(math.floor(f64(now)))
	date, _ := datetime.ordinal_to_date(datetime.unsafe_date_to_ordinal({1970, 1, 1}) + math.floor_div(seconds, i64(SECONDS_PER_DAY)))
	of_day  := int(math.floor_mod(seconds, i64(SECONDS_PER_DAY)))
	return int(date.year), int(date.month), int(date.day), of_day / 3600, of_day / 60 % 60
}

// Valid until the end of the frame.
time_text :: proc(now: astronomy.Time) -> string {
	year, month, day, hour, minute := date_at(now)
	return fmt.tprintf("%d-%02d-%02d %02d:%02d", year, month, day, hour, minute)
}
