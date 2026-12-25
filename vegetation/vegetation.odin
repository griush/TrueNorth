package vegetation

import "core:math"
import "core:strconv"
import "core:strings"

/*
Which plants grow where. Models of plants have tags, such as "cold", and areas of the Earth do too. A plant can be where they have one in common.
So a new plant, from anybody, only needs the right tags. The areas are in assets/earth/plants.txt, which explains itself.
*/
Area :: struct {
	ground:                   Ground,
	south, north, west, east: f64, // degrees
	low, high:                f64, // m above the sea
	chance:                   f64,
	tags:                     string, // with spaces in between
}

Ground :: enum { Forest, Town }

EDGE        :: 1.0   // degrees, how far areas change into each other
EDGE_HEIGHT :: 200.0 // m

// The tags are parts of `text`, which must stay. If a line is wrong, `wrong_line` is its number, from 1.
@(require_results)
parse :: proc(text: string, allocator := context.allocator) -> (areas: []Area, wrong_line: int) {
	list := make([dynamic]Area, allocator)
	defer if wrong_line != 0 { delete(list) }
	text, number := text, 0
	for line in strings.split_lines_iterator(&text) {
		number += 1
		rest := strings.trim_space(line)
		if rest == "" || rest[0] == '#' { continue }

		word :: proc(rest: ^string) -> string {
			rest^ = strings.trim_left_space(rest^)
			end := strings.index_any(rest^, " \t")
			if end < 0 { end = len(rest) }
			result := rest[:end]
			rest^ = rest[end:]
			return result
		}
		area: Area
		switch word(&rest) {
		case "forest": area.ground = .Forest
		case "town":   area.ground = .Town
		case:          return nil, number
		}
		for n in ([]^f64{&area.south, &area.north, &area.west, &area.east, &area.low, &area.high, &area.chance}) {
			ok: bool
			n^, ok = strconv.parse_f64(word(&rest))
			if !ok || math.is_nan(n^) || math.is_inf(n^) { return nil, number }
		}
		area.tags = strings.trim_space(rest)
		if area.tags == "" || area.south >= area.north || area.west >= area.east || area.low >= area.high || area.chance <= 0 { return nil, number }
		append(&list, area)
	}
	return list[:], 0
}

// How much a place belongs to an area, from 0 to 1, at a height where it does. In degrees.
@(require_results)
amount :: proc(area: Area, latitude, longitude: f64) -> f64 {
	return between(latitude, area.south, area.north, EDGE) * (1 if area.east - area.west >= 360 else between(longitude, area.west, area.east, EDGE))
}

// 0.5 at `low` and `high`, and 1 between them.
@(require_results)
between :: proc(value, low, high, edge: f64) -> f64 {
	return clamp((value - low) / edge + 0.5, 0, 1) * clamp((high - value) / edge + 0.5, 0, 1)
}

@(require_results)
has_tag :: proc(tags, tag: string) -> bool {
	tags := tags
	for t in strings.fields_iterator(&tags) { if t == tag { return true } }
	return false
}

// Do they have one in common?
@(require_results)
matches :: proc(a, b: string) -> bool {
	a := a
	for tag in strings.fields_iterator(&a) { if has_tag(b, tag) { return true } }
	return false
}

// How common a plant with these tags is at a place, compared to others. 0 if it doesn't grow there. The shader of forests does the same.
@(require_results)
chance :: proc(areas: []Area, ground: Ground, tags: string, latitude, longitude, height: f64) -> (sum: f64) {
	for a in areas {
		if a.ground != ground || !matches(a.tags, tags) { continue }
		low := a.low if a.low > 0 else -1000 // everything below, too
		sum += a.chance * amount(a, latitude, longitude) * between(height, low, a.high, EDGE_HEIGHT)
	}
	return
}
