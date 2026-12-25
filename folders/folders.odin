/*
Where the files of the game are. It never matters from which folder somebody starts it.

	data folder:     what comes with the game, and the terrain that was generated for it
	settings folder: what the player changed

All results are in the temporary allocator.
*/
package folders

import "core:fmt"
import "core:os"
import "core:strings"

// From the folder of the executable. The first one that exists is used.
@(private, rodata)
PLACES := [?]string{
	"data",               // a bundle, which can be anywhere
	"../data",            // while developing, as the executable is in build/
	"../share/fsim/data", // installed on Linux, with the executable in bin/
}

data :: proc() -> (folder: string, ok: bool) {
	// Links are already followed here, so a link to the executable works too.
	executable, err := os.get_executable_directory(context.temp_allocator)
	if err != nil { return }
	return data_from(executable)
}

@(private)
data_from :: proc(executable: string) -> (folder: string, ok: bool) {
	for place in PLACES {
		folder = fmt.tprintf("%s/%s", executable, place)
		// Others may have a folder called data too, but not with this in it.
		if os.is_directory(fmt.tprintf("%s/devices", folder)) { return folder, true }
	}
	return "", false
}

// ~/.config/fsim on Linux. On Windows the game keeps everything in its own folder.
settings :: proc() -> (folder: string, ok: bool) {
	when ODIN_OS == .Windows {
		folder = data() or_return
		return fmt.tprintf("%s/settings", folder), true
	} else {
		config, err := os.user_config_dir(context.temp_allocator)
		return fmt.tprintf("%s/fsim", config), err == nil
	}
}

// Where new terrain goes.
terrain_new :: proc() -> (folder: string, ok: bool) {
	folder = data() or_return
	when ODIN_OS != .Windows {
		if installed(folder) {
			user, err := os.user_data_dir(context.temp_allocator)
			return fmt.tprintf("%s/fsim/terrain", user), err == nil
		}
	}
	return fmt.tprintf("%s/terrain", folder), true
}

// What the terrain generator downloads.
cache :: proc() -> (folder: string, ok: bool) {
	folder = data() or_return
	when ODIN_OS != .Windows {
		if installed(folder) {
			user, err := os.user_cache_dir(context.temp_allocator)
			return fmt.tprintf("%s/fsim", user), err == nil
		}
	}
	return fmt.tprintf("%s/cache", folder), true
}

// The assets repository, while developing. The build copies it to the data folder, so what changes there must change here too.
assets :: proc() -> (folder: string, ok: bool) {
	folder = data() or_return
	if !strings.has_suffix(folder, PLACES[1]) { return "", false }
	folder = fmt.tprintf("%s/../assets", folder)
	return folder, os.is_directory(folder)
}

// Then the data folder may belong to the system, so we don't write in it.
@(private)
installed :: proc(data: string) -> bool {
	return strings.has_suffix(data, PLACES[2])
}

// Everywhere that may have terrain. Not all of them have to exist.
terrain :: proc() -> []string {
	found := make([dynamic]string, context.temp_allocator)
	if folder, ok := data(); ok { append(&found, fmt.tprintf("%s/terrain", folder)) }
	when ODIN_OS != .Windows {
		// ~/.local/share/fsim/terrain, as players can't write where the system installs a game.
		if folder, err := os.user_data_dir(context.temp_allocator); err == nil { append(&found, fmt.tprintf("%s/fsim/terrain", folder)) }
	}
	return found[:]
}
