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

// The folder that has data/ in it. If it's set, we look nowhere else, so that a mistake in it doesn't go unnoticed.
VARIABLE :: "FSIM_DATA"

data :: proc() -> (folder: string, ok: bool) {
	if root := variable(); root != "" { return data_in({root}) }
	return data_in(places())
}

// Where we look without the variable, in this order. Each has data/ in it.
places :: proc() -> []string {
	found := make([dynamic]string, context.temp_allocator)
	when ODIN_OS == .Windows {
		// A bundle, which can be anywhere.
		if folder, err := os.get_executable_directory(context.temp_allocator); err == nil { append(&found, folder) }
	} else {
		// Where `build.sh install` puts it, for each PREFIX that we know.
		if home, err := os.user_home_dir(context.temp_allocator); err == nil { append(&found, fmt.tprintf("%s/.local/share/fsim", home)) }
		append(&found, "/usr/local/share/fsim", "/usr/share/fsim")
	}
	return found[:]
}

// For when there is no data folder: where it should have been.
data_problem :: proc() -> string {
	if root := variable(); root != "" { return fmt.tprintf("%s is %s, but there is no data folder of fsim in it", VARIABLE, root) }
	return fmt.tprintf("There is no data folder of fsim in %s. If it's somewhere else, set %s to the folder that it is in", strings.join(places(), ", ", context.temp_allocator), VARIABLE)
}

@(private)
variable :: proc() -> string {
	return os.get_env(VARIABLE, context.temp_allocator)
}

@(private)
data_in :: proc(roots: []string) -> (folder: string, ok: bool) {
	for root in roots {
		folder = fmt.tprintf("%s/data", root)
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
		if installed() {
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
		if installed() {
			user, err := os.user_cache_dir(context.temp_allocator)
			return fmt.tprintf("%s/fsim", user), err == nil
		}
	}
	return fmt.tprintf("%s/cache", folder), true
}

// The assets repository, while developing: then the variable is the folder of the source code. The build copies it to the data folder, so what
// changes there must change here too.
assets :: proc() -> (folder: string, ok: bool) {
	root := variable()
	if root == "" { return "", false }
	folder = fmt.tprintf("%s/assets", root)
	return folder, os.is_directory(folder)
}

// Then the data folder may belong to the system, so we don't write in it.
@(private)
installed :: proc() -> bool {
	return ODIN_OS != .Windows && variable() == ""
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
