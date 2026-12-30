package generator

import "../buildings"
import "../terrain"
import "core:slice"
import "core:testing"

@(test)
pitch_surface :: proc(t: ^testing.T) {
	Case :: struct { tags: []Osm_Tag, surface: terrain.Road_Surface, wanted: bool }
	for c in ([]Case{
		{{{"leisure", "pitch"}, {"sport", "soccer"}, {"surface", "grass"}},     .Grass,   true},
		{{{"sport", "tennis"}, {"surface", "clay"}, {"leisure", "pitch"}},      .Clay,    true},
		{{{"leisure", "pitch"}, {"sport", "tennis"}},                           .Court,   true},
		{{{"leisure", "pitch"}, {"sport", "soccer;basketball"}},                .Grass,   true},
		{{{"leisure", "pitch"}, {"sport", "basketball"}, {"surface", "concrete"}}, .Concrete, true},
		{{{"leisure", "pitch"}},                                                .Asphalt, false},
		{{{"leisure", "pitch"}, {"sport", "soccer"}, {"indoor", "yes"}},        .Asphalt, false},
		{{{"leisure", "park"}, {"sport", "soccer"}},                            .Grass,   false},
	}) {
		info, wanted := pitch_tags(c.tags)
		testing.expect_value(t, wanted, c.wanted)
		if c.wanted { testing.expect_value(t, info.surface, c.surface) }
	}
}

@(test)
stadium_tags :: proc(t: ^testing.T) {
	use :: proc(tags: []Osm_Tag) -> terrain.Building_Use { info, _ := building_tags(tags); return info.use }
	testing.expect_value(t, use({{"building", "stadium"}}), terrain.Building_Use.Stadium)
	testing.expect_value(t, use({{"building", "yes"}, {"leisure", "stadium"}}), terrain.Building_Use.Stadium)
	testing.expect_value(t, use({{"building", "construction"}, {"construction", "stadium"}}), terrain.Building_Use.Stadium)
	testing.expect_value(t, use({{"construction", "apartments"}, {"building", "construction"}}), terrain.Building_Use.Apartments)
	_, is_building := building_tags({{"leisure", "stadium"}})
	testing.expect(t, !is_building)
}

@(private="file")
test_outline :: proc(id: i64, half: f64, hole := 0.0) -> (b: Outline) {
	square :: proc(half: f64) -> []buildings.Point { return slice.clone([]buildings.Point{{-half, -half}, {half, -half}, {half, half}, {-half, half}}, context.temp_allocator) }
	b.id    = id
	b.rings = make([][]buildings.Point, 2 if hole > 0 else 1, context.temp_allocator)
	b.rings[0] = square(half)
	if hole > 0 { b.rings[1] = square(hole) }
	b.low, b.high = -half, half
	b.size = 4 * (half * half - hole * hole)
	return
}

// The courtyard of an outline also applies to a part that is mapped without it, but not to a building inside of the courtyard.
@(test)
parts_have_courtyards :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	list := []Outline{test_outline(1, 100, 40), test_outline(2, 60), test_outline(3, 10)}
	list[0].tags = {use = .Stadium, floors = -1}
	list[1].tags = {part = true, floors = -1, height = 5}
	list[2].tags = {part = true, floors = -1, height = 5}
	choose_parts(list)
	testing.expect_value(t, len(list[1].rings), 2)
	testing.expect_value(t, list[1].size, 4.0 * (60 * 60 - 40 * 40))
	testing.expect_value(t, list[1].tags.use, terrain.Building_Use.Stadium)
	testing.expect_value(t, len(list[2].rings), 1)
}
