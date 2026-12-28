package vegetation

import "core:log"
import "core:os"
import "core:testing"

@(test)
test_places :: proc(t: ^testing.T) {
	PINE, FIR, JACARANDA :: "tree pine mediterranean temperate", "tree fir cold", "tree jacaranda yungas gardens" // as in default.pack
	text, err := os.read_entire_file(#directory + "../assets/earth/plants.txt", context.allocator)
	if err != nil { // assets are in a separate repository and optional
		log.warn("Skipped, file not found: assets/earth/plants.txt")
		return
	}
	defer delete(text)
	areas, wrong_line := parse(string(text))
	defer delete(areas)
	testing.expect_value(t, wrong_line, 0)

	at :: proc(areas: []Area, tags: string, latitude, longitude, height: f64) -> (forest, town: f64) {
		return chance(areas, .Forest, tags, latitude, longitude, height), chance(areas, .Town, tags, latitude, longitude, height)
	}
	forest, town := at(areas, JACARANDA, 61, 7, 50) // western Norway
	testing.expect(t, forest == 0 && town == 0)
	fir, _  := at(areas, FIR, 61, 7, 50)
	pine, _ := at(areas, PINE, 61, 7, 50)
	testing.expect(t, fir > 0 && pine > 0)

	forest, town = at(areas, JACARANDA, -17.8, -63.2, 400) // Santa Cruz, in Bolivia
	testing.expect(t, forest > 0 && town > 0)
	forest, town = at(areas, JACARANDA, 41.4, 2.2, 20) // Barcelona
	testing.expect(t, forest == 0 && town > 0)
	_, town = at(areas, JACARANDA, 42.4, 1.1, 1200) // Pyrenees
	testing.expect_value(t, town, 0)
	_, town = at(areas, JACARANDA, 40.7, -74, 10) // New York
	testing.expect_value(t, town, 0)

	// Pines on the Catalan coast, and firs in the mountains.
	fir, _  = at(areas, FIR, 41.7, 2.8, 100)
	pine, _ = at(areas, PINE, 41.7, 2.8, 100)
	testing.expect(t, fir == 0 && pine > 0)
	fir, _  = at(areas, FIR, 42.5, 1.5, 1900)
	pine, _ = at(areas, PINE, 42.5, 1.5, 1900)
	testing.expect(t, fir > 1 && pine == 0)

	BURKEA :: "tree burkea savanna miombo"
	burkea, _ := at(areas, BURKEA, -13, 28, 1250) // Zambia
	fir, _     = at(areas, FIR, -13, 28, 1250)
	testing.expect(t, burkea > 0 && fir == 0)
	burkea, _  = at(areas, BURKEA, 41.7, 2.8, 100)
	testing.expect_value(t, burkea, 0)
}

@(test)
test_mistakes :: proc(t: ^testing.T) {
	wrong :: proc(text: string) -> int {
		areas, line := parse(text, context.temp_allocator)
		_ = areas
		return line
	}
	defer free_all(context.temp_allocator)
	testing.expect_value(t, wrong("# nothing\n\n"), 0)
	testing.expect_value(t, wrong("forest 0 1 0 1 0 1 1 tag"), 0)
	testing.expect_value(t, wrong("# this one has no tags\nforest 0 1 0 1 0 1 1"), 2)
	testing.expect_value(t, wrong("sea 0 1 0 1 0 1 1 tag"), 1)
	testing.expect_value(t, wrong("forest 1 0 0 1 0 1 1 tag"), 1)
	testing.expect_value(t, wrong("forest 0 one 0 1 0 1 1 tag"), 1)
	testing.expect(t, !matches("cold wet", "colder") && matches("cold wet", "dry wet"))
}
