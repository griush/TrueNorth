package generator

import "../terrain"
import "core:fmt"
import "core:slice"
import "core:strings"

/*
Sports pitches (leisure=pitch) from OpenStreetMap: ground polygons, stored with the parking lots. Only outdoor ones.

Few have a surface tag, so it otherwise follows from the sport.
*/
Pitch_Tags :: struct { surface: terrain.Road_Surface }

Pitch :: Osm_Ring(Pitch_Tags)

pitch_tags :: proc(tags: []Osm_Tag) -> (info: Pitch_Tags, wanted: bool) {
	by_surface, by_sport: Maybe(terrain.Road_Surface)
	is_pitch := false
	for tag in tags {
		value := tag.value
		switch tag.key {
		case "leisure":                       is_pitch = value == "pitch"
		case "building", "indoor", "covered": if value != "no" { return }
		case "location":                      if value == "underground" || value == "indoor" || value == "roof" { return }
		case "level":                         if value != "0" { return }
		case "layer":                         if strings.has_prefix(value, "-") { return }
		case "surface":
			switch value {
			case "grass", "artificial_turf":                    by_surface = .Grass
			case "clay", "tartan":                              by_surface = .Clay
			case "acrylic", "rubber", "plastic", "hard", "decoturf": by_surface = .Court
			case:                                               by_surface = road_surface(value)
			}
		case "sport":
			sport := value
			if end := strings.index_byte(value, ';'); end >= 0 { sport = value[:end] } // the first of several
			switch sport {
			case "soccer", "football", "american_football", "canadian_football", "australian_football", "rugby", "rugby_union", "rugby_league", "gaelic_games",
			     "baseball", "softball", "cricket", "field_hockey", "lacrosse", "athletics", "golf", "archery", "bowls":
				by_sport = .Grass
			case "tennis", "padel", "pickleball", "paddle_tennis":                                                  by_sport = .Court
			case "basketball", "streetball", "netball", "multi", "handball", "american_handball", "futsal", "volleyball", "badminton", "skateboard",
			     "roller_skating", "four_square":                                                                    by_sport = .Asphalt
			case "beachvolleyball", "boules", "petanque", "equestrian", "horseshoes", "bmx":                         by_sport = .Dirt
			}
		}
	}
	info.surface = by_surface.? or_else (by_sport.? or_return)
	return info, is_pitch
}

pitches_load :: proc(files: []Osm_File) -> (pitches: []Pitch, ok: bool) {
	rings: [dynamic]Pitch
	for &file in files { osm_rings(&file, &rings, pitch_tags, only_near = true) or_return }
	slice.sort_by(rings[:], proc(a, b: Pitch) -> bool { return a.id < b.id if a.id != b.id else a.order < b.order })
	pitches = slice.unique_proc(rings[:], proc(a, b: Pitch) -> bool { return a.id == b.id && a.order == b.order })
	fmt.printfln("%d sports pitches", len(pitches))
	return pitches, true
}
