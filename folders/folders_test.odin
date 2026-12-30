package folders

import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_data_folder :: proc(t: ^testing.T) {
	ROOT :: "build/test_folders"
	defer os.remove_all(ROOT)
	roots := []string{ROOT + "/first", ROOT + "/second"}
	make_folder :: proc(t: ^testing.T, parts: ..string) {
		testing.expect(t, os.make_directory_all(strings.concatenate(parts, context.temp_allocator)) == nil)
	}

	make_folder(t, roots[0])
	_, too_early := data_in(roots)
	testing.expect(t, !too_early)

	make_folder(t, roots[1], "/data")
	found, ok := data_in(roots)
	testing.expect(t, ok)
	testing.expect_value(t, found, ROOT + "/second/data")

	make_folder(t, roots[0], "/data")
	found, ok = data_in(roots)
	testing.expect(t, ok)
	testing.expect_value(t, found, ROOT + "/first/data")
}

// The only test that modifies the environment variable, as tests run in parallel.
@(test)
test_variable :: proc(t: ^testing.T) {
	ROOT :: "build/test_folders_variable"
	before, was_set := os.lookup_env(VARIABLE, context.temp_allocator)
	defer {
		if was_set { os.set_env(VARIABLE, before) } else { os.unset_env(VARIABLE) }
		os.remove_all(ROOT)
	}
	testing.expect(t, os.make_directory_all(ROOT) == nil)
	testing.expect(t, os.set_env(VARIABLE, ROOT) == nil)
	found, ok := data()
	testing.expect(t, !ok)
	found, ok = data_new()
	testing.expect(t, ok)
	testing.expect_value(t, found, ROOT + "/data")
	testing.expect(t, !os.exists(found), "only the caller creates the directory")

	testing.expect(t, os.make_directory_all(ROOT + "/data") == nil)
	found, ok = data()
	testing.expect(t, ok)
	testing.expect_value(t, found, ROOT + "/data")
	testing.expect(t, !installed())
	_, developing := assets()
	testing.expect(t, !developing)
	testing.expect(t, os.make_directory_all(ROOT + "/assets") == nil)
	_, developing = assets()
	testing.expect(t, developing)

	// No fallback, even if the game is installed.
	testing.expect(t, os.set_env(VARIABLE, ROOT + "/wrong") == nil)
	_, ok = data()
	testing.expect(t, !ok)
	_, ok = data_new()
	testing.expect(t, !ok, "misspelled directories must not be created")

	// Empty is equivalent to unset.
	testing.expect(t, os.set_env(VARIABLE, "") == nil)
	testing.expect_value(t, installed(), ODIN_OS != .Windows)
}
