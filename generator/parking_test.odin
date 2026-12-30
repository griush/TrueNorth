package generator

import "../buildings"
import "../terrain"
import "core:testing"

@(private="file")
test_lot :: proc(tags: []Osm_Tag, width, depth: f64) -> (lot: Lot) {
	context.allocator = context.temp_allocator
	lot.tags, _ = parking_tags(tags)
	lot.rings   = make([][]Point, 1)
	lot.rings[0] = make([]Point, 4)
	copy(lot.rings[0], []Point{{0, 0}, {width, 0}, {width, depth}, {0, depth}})
	lot.low, lot.high = buildings.bounds(lot.rings[0])
	lot.size = width * depth
	lot.ways.allocator, lot.aisles.allocator, lot.streets.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
	lot.walls.allocator, lot.spaces.allocator, lot.rows.allocator   = context.temp_allocator, context.temp_allocator, context.temp_allocator
	return
}

@(private="file")
test_space :: proc(tags: []Osm_Tag, x, y: f64) -> Row {
	info, _ := parking_tags(tags)
	return row_of_space({{x, y}, {x + 2.5, y}, {x + 2.5, y + 5}, {x, y + 5}}, info)
}

@(test)
parking_matches_capacity :: proc(t: ^testing.T) {
	for capacity in ([]string{"3", "10", "25", "50"}) {
		lot := test_lot({{"amenity", "parking"}, {"capacity", capacity}, {"capacity:disabled", "2"}}, 50, 32)
		lay_out(&lot)
		testing.expect_value(t, total(lot.rows[:]), int(lot.tags.capacity))
		disabled := 0
		for r in lot.rows { if r.use == .Disabled { disabled += r.count } }
		testing.expect_value(t, disabled, 2)
	}
	roadside := test_lot({{"amenity", "parking"}, {"parking", "street_side"}, {"orientation", "parallel"}, {"capacity", "5"}}, 30, 2.4)
	lay_out(&roadside)
	testing.expect_value(t, total(roadside.rows[:]), 5)
}

// Mapped spaces are never moved. They are only complemented if the capacity is higher.
@(test)
parking_keeps_mapped_spaces :: proc(t: ^testing.T) {
	SPACE :: []Osm_Tag{{"amenity", "parking_space"}}
	lot := test_lot({{"amenity", "parking"}}, 50, 32)
	append(&lot.spaces, test_space(SPACE, 7, 9), test_space({{"amenity", "parking_space"}, {"parking_space", "disabled"}}, 9.5, 9))
	lay_out(&lot)
	testing.expect_value(t, len(lot.rows), 2)
	testing.expect_value(t, lot.rows[0], lot.spaces[0])
	testing.expect_value(t, lot.rows[1].use, terrain.Parking_Use.Disabled)

	more := test_lot({{"amenity", "parking"}, {"capacity", "20"}}, 50, 32)
	append(&more.spaces, test_space(SPACE, 7, 9), test_space(SPACE, 9.5, 9))
	lay_out(&more)
	testing.expect_value(t, total(more.rows[:]), 20)
	testing.expect_value(t, more.rows[0], more.spaces[0])
	testing.expect_value(t, more.rows[1], more.spaces[1])
}

@(test)
parking_reads_tags :: proc(t: ^testing.T) {
	kind :: proc(tags: []Osm_Tag) -> Parking_Tags { info, _ := parking_tags(tags); return info }
	testing.expect_value(t, kind({{"amenity", "parking"}}).type, kind({{"amenity", "parking"}, {"parking", "surface"}}).type)
	testing.expect_value(t, kind({{"amenity", "parking"}, {"surface", "compacted"}}).surface, kind({{"amenity", "parking"}, {"surface", "gravel"}}).surface)
	for value in ([]string{"underground", "multi-storey", "rooftop", "carports"}) {
		testing.expect(t, kind({{"amenity", "parking"}, {"parking", value}}).type == .Inside)
	}
	testing.expect(t, kind({{"amenity", "parking"}, {"building", "yes"}}).type == .Inside)
	_, wanted := parking_tags({{"amenity", "cafe"}})
	testing.expect(t, !wanted)
	// Each of these counts as a change for `truenorth terrain update`.
	before := kind({{"amenity", "parking"}})
	for tag in ([]Osm_Tag{{"capacity", "40"}, {"capacity:disabled", "2"}, {"surface", "gravel"}, {"orientation", "diagonal"}, {"parking", "underground"}}) {
		testing.expect(t, kind({{"amenity", "parking"}, tag}) != before)
	}
}
