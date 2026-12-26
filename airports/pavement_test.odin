package airports

import "core:strings"
import "core:testing"

@(test)
pavement_stays_the_same :: proc(t: ^testing.T) {
	TEXT ::
		"A\tTEST\tTest\t41.300000\t2.080000\n" +
		"T\tN3\t23.00\t0\tway\t41.3000000\t2.0800000\t0.12345\t0\t41.3010000\t2.0810000\t0\t1\n" +
		"T\t\t0.00\t1\tlane\t41.3000000\t2.0800000\t0\t0\t41.3010000\t2.0810000\t0\t0\n" +
		"P\t1\t41.3000000\t2.0800000\t41.3010000\t2.0800000\t41.3010000\t2.0810000\n" +
		"H\t41.3005000\t2.0803000\t41.3006000\t2.0803000\t41.3006000\t2.0804000\n" +
		"P\t0\t41.3000000\t2.0900000\t41.3010000\t2.0900000\t41.3010000\t2.0910000\n"
	list := parse(TEXT)
	defer destroy(list)
	testing.expect_value(t, len(list[0].taxiways), 2)
	testing.expect_value(t, len(list[0].aprons), 2)
	testing.expect_value(t, len(list[0].aprons[0].rings), 2)
	b := strings.builder_make(context.temp_allocator)
	write(&b, list[0])
	testing.expect_value(t, strings.to_string(b), TEXT)
}

@(test)
broken_pavement :: proc(t: ^testing.T) {
	// None of these make sense, and nothing may stay in memory.
	list := parse(
		"P\t1\t41\t2\t41\t3\t42\t3\n" +
		"A\tTEST\tTest\t41.3\t2.08\n" +
		"H\t41\t2\t41\t3\t42\t3\n" +
		"T\tA\t23\t0\tway\t41\t2\t0\t0\n" +
		"T\tA\t23\t0\tway\t41\t2\t0\t0\t41\t200\t0\t0\n" +
		"T\tA\t900\t0\tway\t41\t2\t0\t0\t41\t2.1\t0\t0\n" +
		"T\tA\t23\t9\tway\t41\t2\t0\t0\t41\t2.1\t0\t0\n" +
		"P\t1\t41\t2\t41\t3\n")
	defer destroy(list)
	testing.expect_value(t, len(list[0].taxiways), 0)
	testing.expect_value(t, len(list[0].aprons), 0)
}
