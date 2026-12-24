package folders

import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_data_folder :: proc(t: ^testing.T) {
	ROOT :: "build/test_folders"
	defer os.remove_all(ROOT)
	Case :: struct { executable, data: string }
	for c in ([]Case{
		{"/bundle",       "/bundle/data"},
		{"/source/build", "/source/data"},
		{"/usr/bin",      "/usr/share/fsim/data"},
	}) {
		executable := strings.concatenate({ROOT, c.executable}, context.temp_allocator)
		data       := strings.concatenate({ROOT, c.data}, context.temp_allocator)
		testing.expect(t, os.make_directory_all(executable) == nil)
		testing.expect(t, os.make_directory_all(data) == nil)
		_, too_early := data_from(executable)
		testing.expect(t, !too_early, "a data folder of somebody else")

		testing.expect(t, os.make_directory_all(strings.concatenate({data, "/devices"}, context.temp_allocator)) == nil)
		found, ok := data_from(executable)
		testing.expect(t, ok, c.executable)
		testing.expect(t, installed(found) == (c.executable == "/usr/bin"), c.executable)
		a, a_err := os.stat(found, context.temp_allocator)
		b, b_err := os.stat(data, context.temp_allocator)
		testing.expect(t, a_err == nil && b_err == nil && a.fullpath == b.fullpath, c.executable)
	}
}
