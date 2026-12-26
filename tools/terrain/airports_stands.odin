package terrain_tool

import "../../buildings"
import "core:slice"
import "core:strings"

// The yellow line that leads a plane from the taxiway to where it parks. The map has it in the direction in which planes roll, usually.
Lead :: struct {
	id:     i64,
	name:   string, // of the parking place, such as 215
	points: []buildings.Point, // on the map
}

leads_load :: proc(files: []Osm_File) -> (leads: []Lead, ok: bool) {
	all: [dynamic]Lead
	for &file in files {
		ways := osm_ways(&file, string, proc(tags: []Osm_Tag) -> (name: string, wanted: bool) {
			for tag in tags {
				switch tag.key {
				case "aeroway": wanted = tag.value == "parking_position"
				case "ref":     name = tag.value
				}
			}
			if wanted { name = strings.clone(name) }
			return
		}) or_return
		ids: [dynamic]i64
		for way in ways { append(&ids, ..way.nodes) }
		slice.sort(ids[:])
		numbers := slice.unique(ids[:])
		places  := make([][2]f64, len(numbers))
		osm_nodes(file, numbers, places) or_return
		next: for way in ways {
			points := make([]buildings.Point, len(way.nodes))
			for &p, i in points {
				n, found := slice.binary_search(numbers, way.nodes[i])
				if !found || places[n] == {} { continue next }
				p = to_map(places[n])
			}
			append(&all, Lead{way.id, way.info, points})
		}
	}
	slice.sort_by(all[:], proc(a, b: Lead) -> bool { return a.id < b.id })
	return slice.unique_proc(all[:], proc(a, b: Lead) -> bool { return a.id == b.id }), true
}
