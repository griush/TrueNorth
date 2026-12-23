package airports

import "../earth"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"

@(private="file")
LEBL :: "A\tLEBL\tJosep Tarradellas Barcelona-El Prat\t41.2971\t2.0785\n" +
	"R\t06L\t24R\t41.293244\t2.067251\t41.305735\t2.103751\t60\t0\t0\t430\t2.00 3.00 2.50\n" +
	"R\t02\t20\t41.287737\t2.084830\t41.309293\t2.094668\t45\t0\t0\t0\n"

@(test)
text_and_back :: proc(t: ^testing.T) {
	list := parse(LEBL)
	defer destroy(list)
	if !testing.expect_value(t, len(list), 1) { return }
	testing.expect_value(t, len(list[0].runways), 2)
	testing.expect_value(t, list[0].runways[0].ends[1].displaced, 430)
	testing.expect_value(t, len(list[0].runways[0].heights), 3)

	b := strings.builder_make(context.temp_allocator)
	write(&b, list[0])
	again := parse(strings.to_string(b))
	defer destroy(again)
	c := strings.builder_make(context.temp_allocator)
	write(&c, again[0])
	testing.expect_value(t, strings.to_string(c), strings.to_string(b))
}

@(test)
nonsense_is_skipped :: proc(t: ^testing.T) {
	text := "R\t1\t2\n\nA\tX\nA\tAAAA\tGood\t1\t2\nR\t09\t27\t1\t2\t1\t2\t30\t0\t0\t0\nR\t09\t27\t1\t2\tnan\t2\t30\t0\t0\t0\n" +
		"R\t09\t27\t1\t2\t1\t2.01\t30\t99\t0\t0\nR\t09\t27\t1\t2\t1\t2.01\t30\t0\t0\t0\t5 x 7\nR\t09\t27\t1\t2\t1\t2.01\t30\t2\t0\t0\n"
	list := parse(text)
	defer destroy(list)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, len(list[0].runways), 1)
	testing.expect_value(t, list[0].runways[0].surface, Surface.Grass)
}

@(test)
places_on_a_runway :: proc(t: ^testing.T) {
	list := parse(LEBL)
	defer destroy(list)
	r := list[0].runways[0]
	s := shape_make(r)
	testing.expect(t, abs(s.length - 3353) < 20, "it's 3353 m long")
	testing.expect(t, abs(math.to_degrees(heading(r, 0)) - 65.5) < 1, "06L points to about 65 degrees")
	testing.expect(t, abs(math.to_degrees(heading(r, 1)) - 245.5) < 1)

	place := [2]f64{1000, 12}
	there := from_runway(s, place)
	there.height = 77 // the height must not matter
	testing.expect(t, linalg.distance(to_runway(s, earth.position(there)), place) < 0.05)
	axes := earth.axes(s.start)
	testing.expect(t, linalg.dot(s.across, axes.north) < 0, "right of a runway to the east is south")

	height, outside, ok := surface_height(s, earth.position(from_runway(s, {s.length / 4, 0})))
	testing.expect(t, ok && outside == 0 && abs(height - 2.5) < 0.01, "halfway between 2 and 3")
	height, outside, ok = surface_height(s, earth.position(from_runway(s, {s.length / 2, 33})))
	testing.expect(t, ok && abs(height - 2.7) < 0.02, "halfway down the slope next to it")
	_, _, ok = surface_height(s, earth.position(from_runway(s, {s.length / 2, 40})))
	testing.expect(t, !ok)
}

@(test)
names_without_accents :: proc(t: ^testing.T) {
	testing.expect_value(t, simplify("Aeròdrom d’Òdena, ŁÓDŹ Ñ", context.temp_allocator), "aerodrom d'odena, lodz n")
}

@(test)
height_goes_on_beyond_the_end :: proc(t: ^testing.T) {
	heights := []f64{10, 11, 13}
	s := Shape{length = 200, heights = heights}
	testing.expect(t, abs(height_along(s, 150) - 12) < 1e-9)
	testing.expect(t, abs(height_along(s, 250) - 14) < 1e-9)
	testing.expect(t, abs(height_along(s, -50) - 9.5) < 1e-9)
	testing.expect(t, abs(height_along(s, 9999) - 15) < 1e-9, "but not forever")
}

@(test)
runways_that_cross :: proc(t: ^testing.T) {
	make_shape :: proc(a, b: [2]f64) -> Shape {
		return shape_make({width = 40, ends = {{location = earth.location_degrees(a.x, a.y, 0)}, {location = earth.location_degrees(b.x, b.y, 0)}}})
	}
	main     := make_shape({41.3, 2.0}, {41.3, 2.03})
	crossing := make_shape({41.29, 2.01}, {41.31, 2.02})
	beside   := make_shape({41.302, 2.0}, {41.302, 2.03})
	before   := make_shape({41.301, 2.01}, {41.32, 2.02}) // would cross if it was longer
	testing.expect(t, overlap(main, crossing) && overlap(crossing, main))
	testing.expect(t, !overlap(main, beside))
	testing.expect(t, !overlap(main, before))
}
