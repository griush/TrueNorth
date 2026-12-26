package airports

import "core:math"
import "core:strings"
import "core:testing"

@(test)
stands_stay_the_same :: proc(t: ^testing.T) {
	TEXT ::
		"A\tTEST\tTest\t41.300000\t2.080000\n" +
		"S\t215\t41.3000000\t2.0800000\t0.12345\t41.3010000\t2.0810000\t0\t41.3020000\t2.0810000\t0\n" +
		"S\t\t41.3000000\t2.0800000\t0\t41.3010000\t2.0810000\t0\n" +
		"Q\t1\t41.3000000\t2.0800000\t123.50\t23.0\n" +
		"V\t41.3000000\t2.0700000\n"
	list := parse(TEXT)
	defer destroy(list)
	testing.expect_value(t, len(list[0].stands), 2)
	testing.expect_value(t, len(list[0].windsocks), 1)
	b := strings.builder_make(context.temp_allocator)
	write(&b, list[0])
	testing.expect_value(t, strings.to_string(b), TEXT)
}

@(test)
broken_stands :: proc(t: ^testing.T) {
	list := parse(
		"S\tA\t41\t2\t0\t41\t2.1\t0\n" + // of no airport, but nothing may stay in memory
		"A\tTEST\tTest\t41.3\t2.08\n" +
		"S\tA\t41\t2\t0\n" +
		"S\tA\t41\t2\t0\t41\t200\t0\n" +
		"S\tA\t41\t2\t7\t41\t2.1\t0\n" +
		"Q\t9\t41\t2\t0\t20\n" +
		"Q\t-1\t41\t2\t0\t20\n" +
		"Q\t0\t41\t2\t0\t9000\n" +
		"V\t41\n")
	defer destroy(list)
	testing.expect_value(t, len(list[0].stands), 0)
	testing.expect_value(t, len(list[0].holds), 0)
	testing.expect_value(t, len(list[0].windsocks), 0)
}

@(test)
stand_direction :: proc(t: ^testing.T) {
	// Straight to the east, and then a quarter of a circle to the left ends to the north.
	list := parse(
		"A\tTEST\tTest\t0\t0\n" +
		"S\tA\t0\t0\t0\t0\t0.001\t0\n" +
		"S\tB\t0\t0\t0.41421\t0.001\t0.001\t0\n" +
		"S\tC\t0\t0\t-0.41421\t0.001\t0.001\t0\n")
	defer destroy(list)
	for wanted, i in ([3]f64{90, 0, 90}) {
		_, heading := stand_place(list[0].stands[i])
		away := math.angle_diff(heading, math.to_radians(wanted))
		testing.expectf(t, abs(away) < 0.02, "%v is not %v", math.to_degrees(heading), wanted)
	}
}
