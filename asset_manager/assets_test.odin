package asset_manager

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private="file") HASH :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(test)
test_index :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	wrong :: proc(line: string) -> int {
		_, number := index_parse(line, context.temp_allocator)
		return number
	}
	assets, line := index_parse("# text\n\nsky/stars.bin 2026-12-31  12 " + HASH + "  The stars\n", context.temp_allocator)
	testing.expect_value(t, line, 0)
	testing.expect_value(t, len(assets), 1)
	testing.expect_value(t, assets[0], Asset{"sky/stars.bin", "2026-12-31", 12, HASH, "The stars"})
	again, _ := index_parse(index_write(assets, context.temp_allocator), context.temp_allocator)
	testing.expect_value(t, again[0], assets[0])

	testing.expect_value(t, wrong("sky/a 2026-12-31 1 " + HASH), 1) // missing name
	testing.expect_value(t, wrong("sky/a 2026-12-31 -1 " + HASH + " A"), 1)
	testing.expect_value(t, wrong("sky/a yesterday 1 " + HASH + " A"), 1)
	testing.expect_value(t, wrong("sky/a 2026-12-31 1 abc A"), 1)
	testing.expect_value(t, wrong("sky/a 2026-12-31 1 " + HASH + " A\nsky/a 2026-12-31 1 " + HASH + " A"), 2)
	testing.expect(t, is_safe_path("devices/sony_gamepad.ini"))
	for path in ([]string{"../a", "sky/../a", "/etc/passwd", "sky/", "sky/.a", "sky/a/b", "settings/a", "sky\\a", "index.txt", "sky/a:b", "sky/-a"}) {
		testing.expectf(t, !is_safe_path(path), "%s", path)
	}
}

@(test)
test_states :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ROOT :: "build/test_asset_manager"
	defer os.remove_all(ROOT)
	os.remove_all(ROOT)
	testing.expect(t, os.make_directory_all(ROOT + "/sky") == nil)
	write :: proc(t: ^testing.T, path, text: string) { testing.expect(t, os.write_entire_file(fmt.tprintf(ROOT + "/%s", path), text) == nil) }
	line :: proc(path, text: string) -> string {
		write_to := ROOT + "/some"
		_ = os.write_entire_file(write_to, text)
		return fmt.tprintf("%s 2026-01-0%d %d %s Name\n", path, len(text), len(text), file_hash(write_to))
	}
	write(t, "sky/same", "a")
	write(t, "sky/old", "a")
	write(t, "sky/changed", "mine")
	write(t, "sky/dropped", "a")
	write(t, "sky/unknown", "a")
	here := strings.concatenate({line("sky/same", "a"), line("sky/old", "a"), line("sky/changed", "a"), line("sky/dropped", "a"), line("sky/removed", "a")}, context.temp_allocator)
	write(t, "index.txt", here)
	there := strings.concatenate({line("sky/same", "a"), line("sky/old", "bb"), line("sky/changed", "bb"), line("sky/unknown", "bb"), line("sky/removed", "bb")}, context.temp_allocator)
	list, problem := compare(there, ROOT)
	defer list_destroy(&list)
	testing.expect(t, problem == nil)
	expected := []State{.Current, .Outdated, .Changed, .Outdated, .Missing, .Dropped}
	testing.expect_value(t, len(list.entries), len(expected))
	for e, i in list.entries { testing.expectf(t, e.state == expected[i], "%s is %v", e.path, e.state) }
	testing.expect_value(t, list.entries[1].installed, "2026-01-01")
	testing.expect_value(t, list.entries[3].installed, "")
}
