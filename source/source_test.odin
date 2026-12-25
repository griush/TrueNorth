package source

import "core:os"
import "core:testing"

@(test)
test_sources :: proc(t: ^testing.T) {
	PATH :: "build/test_source"
	bytes := [?]u8{1, 2, 3, 4, 5, 6, 7, 8}
	testing.expect_value(t, os.write_entire_file(PATH, bytes[:]), nil)
	defer os.remove(PATH)
	file, err := open_file(PATH)
	testing.expect_value(t, err, nil)
	memory := from_memory(bytes[:])
	defer close(&memory)

	for source in ([]Source{file, memory}) {
		testing.expect_value(t, source.size, len(bytes))
		out: [3]u8
		testing.expect_value(t, read(source, out[:], 5), nil)
		testing.expect_value(t, out, [3]u8{6, 7, 8})
		testing.expect_value(t, read(source, nil, 8), nil)
		testing.expect_value(t, read(source, out[:], 6), Source_Error.Outside)
		testing.expect_value(t, read(source, out[:], max(u64)), Source_Error.Outside)
	}
	close(&file)
	close(&file) // nothing happens
	_, missing := open_file("build/there is no such file")
	testing.expect(t, missing != nil)
}
