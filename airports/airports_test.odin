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
	testing.expect(t, abs(s.length - 3353) < 20, "length must be 3353 m")
	testing.expect(t, abs(math.to_degrees(heading(r, 0)) - 65.5) < 1, "06L must have a heading of about 65 degrees")
	testing.expect(t, abs(math.to_degrees(heading(r, 1)) - 245.5) < 1)

	place := [2]f64{1000, 12}
	there := from_runway(s, place)
	there.height = 77 // height must be ignored
	testing.expect(t, linalg.distance(to_runway(s, earth.position(there)), place) < 0.05)
	axes := earth.axes(s.start)
	testing.expect(t, linalg.dot(s.across, axes.north) < 0, "right of an eastbound runway is south")

	height, outside, ok := surface_height(s, earth.position(from_runway(s, {s.length / 4, 0})))
	testing.expect(t, ok && outside == 0 && abs(height - 2.5) < 0.01, "midpoint between 2 and 3")
	height, outside, ok = surface_height(s, earth.position(from_runway(s, {s.length / 2, 30 + SLOPE_WIDTH / 2})))
	testing.expect(t, ok && abs(height - 2.7) < 0.02, "midpoint of the shoulder")
	_, _, ok = surface_height(s, earth.position(from_runway(s, {s.length / 2, 30 + SLOPE_WIDTH + 1})))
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
	testing.expect(t, abs(height_along(s, 9999) - 15) < 1e-9, "extrapolation must be bounded")
}

@(test)
runways_that_cross :: proc(t: ^testing.T) {
	make_shape :: proc(a, b: [2]f64) -> Shape {
		return shape_make({width = 40, ends = {{location = earth.location_degrees(a.x, a.y, 0)}, {location = earth.location_degrees(b.x, b.y, 0)}}})
	}
	main     := make_shape({41.3, 2.0}, {41.3, 2.03})
	crossing := make_shape({41.29, 2.01}, {41.31, 2.02})
	beside   := make_shape({41.302, 2.0}, {41.302, 2.03})
	before   := make_shape({41.301, 2.01}, {41.32, 2.02}) // would only intersect if extended
	testing.expect(t, overlap(main, crossing) && overlap(crossing, main))
	testing.expect(t, !overlap(main, beside))
	testing.expect(t, !overlap(main, before))
}

@(test)
areas_lights_and_beacons :: proc(t: ^testing.T) {
	text := "B\t1\t2\t3\t4\t5\t6\n" + // without a preceding airport
		LEBL + "L\tpapi\tW-\t420.0\t-58.5\t420.0\t-58.5\t1\t3000\t3.500\nL\tpapi\tW-\t420\t0\t420\t0\t1\t3000\nL\tedge\tWX\t0\t0\t9\t9\t2\t9\nL\tedge\tWY\t0\t0\t9\t9\t-2\t9\n" +
		"B\t41.1\t2.1\t41.2\t2.1\t41.2\t2.2\nB\t41.1\t2.1\t41.2\t2.1\t41.2\nN\tVOR-DME\tBCN\tBarcelona\t116700000\t41.307121\t2.107808\nN\tX\tBCN\tBarcelona\t1\t41\t2\n"
	list := parse(text)
	defer destroy(list)
	testing.expect_value(t, len(list), 1)
	testing.expect_value(t, len(list[0].areas), 1)
	testing.expect_value(t, len(list[0].runways[0].lights), 0)
	testing.expect_value(t, len(list[0].runways[1].lights), 1)
	testing.expect_value(t, list[0].runways[1].lights[0].angle, 3.5)

	beacons := parse_beacons(text, context.temp_allocator)
	testing.expect_value(t, len(beacons), 1)
	testing.expect_value(t, beacons[0].frequency, 116.7e6)

	b := strings.builder_make(context.temp_allocator)
	write(&b, list[0])
	write_beacon(&b, beacons[0])
	again := parse(strings.to_string(b))
	defer destroy(again)
	c := strings.builder_make(context.temp_allocator)
	write(&c, again[0])
	write_beacon(&c, parse_beacons(strings.to_string(b), context.temp_allocator)[0])
	testing.expect_value(t, strings.to_string(c), strings.to_string(b))
}

@(test)
lights_are_at_the_right_place :: proc(t: ^testing.T) {
	list := parse(LEBL)
	defer destroy(list)
	r := list[0].runways[0] // the threshold of 24R is displaced by 430 m
	length := runway_length(r)
	rows   := make([dynamic]Light_Row, context.temp_allocator)
	lights_standard(r, false, &rows)
	edges, papis, greens, approach := 0, 0, [2]int{}, [2]int{}
	for row in rows {
		if row.kind == .Approach {
			end := 0 if row.seen[0] != .None else 1
			approach[end] += row.count
			testing.expect(t, row.from.x < 0 if end == 0 else row.from.x > length, "pole-mounted, so outside of the runway")
		}
		for i in 0..<row.count {
			at := light_at(row, i)
			if row.kind == .Edge && row.candela > 0 && at.x > 0 && at.x < length {
				edges += 1
				testing.expect(t, abs(abs(at.y) - 33) < 0.01, "3 m beside the runway")
				testing.expect_value(t, row.seen, edge_colors(r, at.x))
			}
			for color, end in row.seen {
				if color != .Green { continue }
				greens[end] += 1
				testing.expect(t, abs(at.x - (-1 if end == 0 else length - 430)) < 0.01, "displaced threshold")
			}
		}
		if row.kind != .Papi { continue }
		papis += 1
		end := 0 if row.seen[0] == .White else 1
		// Left of the runway as seen on approach. On the glide path, two units are white and two are red.
		testing.expect(t, (row.from.y < 0) == (end == 0))
		testing.expect_value(t, row.angle < 3, abs(row.from.y) > 30 + 15 + 13.5)
	}
	testing.expect_value(t, edges, 2 * (int(math.ceil(length / 60)) - 1))
	testing.expect_value(t, papis, 8)
	testing.expect_value(t, approach[1], 16 * 5) // 450 to 900 m before the threshold. The others are within the runway.
	testing.expect(t, approach[0] > 200)
	testing.expect(t, greens[0] > 20 && greens[0] == greens[1])
	testing.expect_value(t, edge_colors(r, 100), [2]Light_Color{.White, .Yellow})
	testing.expect_value(t, edge_colors(r, length - 100), [2]Light_Color{.Yellow, .Red})
	testing.expect_value(t, center_colors(r, length - 100)[0], Light_Color.Red)
}
