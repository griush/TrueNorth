package vegetation

import "core:math"
import "core:strconv"
import "core:strings"

/*
Species distribution. Plant models and geographic areas both have tags, and a plant occurs in areas with at least one common tag. New models
therefore only need appropriate tags. The areas are defined in earth/plants.txt of the essentials repository, which documents its format.
*/
Area :: struct {
	ground:                   Ground,
	south, north, west, east: f64, // degrees
	low, high:                f64, // m MSL
	chance:                   f64,
	tags:                     string, // space-separated
}

// Must match forest.slang.
Ground :: enum { Forest, Town, Shrubs, Grass, Bare }

EDGE        :: 1.0   // degrees, width of the transition between areas
EDGE_HEIGHT :: 200.0 // m

// Tags are views into `text`. On a syntax error, `wrong_line` is its line number, from 1.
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
		case "shrubs": area.ground = .Shrubs
		case "grass":  area.ground = .Grass
		case "bare":   area.ground = .Bare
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

// Horizontal weight of an area at a location in degrees, 0 to 1.
@(require_results)
amount :: proc(area: Area, latitude, longitude: f64) -> f64 {
	return between(latitude, area.south, area.north, EDGE) * (1 if area.east - area.west >= 360 else between(longitude, area.west, area.east, EDGE))
}

// Elevation weight: 0.5 at `low` and `high`, 1 in between.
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

// Whether the tag sets intersect.
@(require_results)
matches :: proc(a, b: string) -> bool {
	a := a
	for tag in strings.fields_iterator(&a) { if has_tag(b, tag) { return true } }
	return false
}

// Relative abundance of a plant with these tags at a location, or 0 if it doesn't occur. The forest shader implements the same function.
@(require_results)
chance :: proc(areas: []Area, ground: Ground, tags: string, latitude, longitude, height: f64) -> (sum: f64) {
	for a in areas {
		if a.ground != ground || !matches(a.tags, tags) { continue }
		low := a.low if a.low > 0 else -1000 // no lower limit
		sum += a.chance * amount(a, latitude, longitude) * between(height, low, a.high, EDGE_HEIGHT)
	}
	return
}
