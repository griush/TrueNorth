/*
Directory resolution, independent of the working directory.

	data directory:     game assets and generated terrain
	settings directory: user settings

All results use the temporary allocator.
*/
package folders

import "core:fmt"
import "core:os"
import "core:strings"

// Parent directory of data/. If set, there is no fallback.
VARIABLE :: "TRUENORTH_DATA"

// Development only: a git checkout of the essentials repository.
ESSENTIALS_VARIABLE :: "TRUENORTH_ESSENTIALS"

// The existing data directory. It is optional: without it, only embedded defaults are used.
data :: proc() -> (folder: string, ok: bool) {
	if root := variable(); root != "" { return data_in({root}) }
	return data_in(places())
}

// Target directory for installing data: the existing data directory, or the user's default location, which may have to be created.
data_new :: proc() -> (folder: string, ok: bool) {
	if folder, ok = data(); ok { return }
	root := variable()
	if root != "" {
		if !os.is_directory(root) { return "", false } // probably misspelled
	} else {
		err: os.Error
		when ODIN_OS == .Windows {
			root, err = os.get_executable_directory(context.temp_allocator)
		} else {
			root, err = os.user_home_dir(context.temp_allocator)
			root = fmt.tprintf("%s/.local/share/truenorth", root)
		}
		if err != nil { return "", false }
	}
	return fmt.tprintf("%s/data", root), true
}

// Default search paths, in order of precedence. Each is a parent directory of data/.
places :: proc() -> []string {
	found := make([dynamic]string, context.temp_allocator)
	when ODIN_OS == .Windows {
		// Relocatable bundle.
		if folder, err := os.get_executable_directory(context.temp_allocator); err == nil { append(&found, folder) }
	} else {
		// Installation by `build.sh install`, for each supported PREFIX.
		if home, err := os.user_home_dir(context.temp_allocator); err == nil { append(&found, fmt.tprintf("%s/.local/share/truenorth", home)) }
		append(&found, "/usr/local/share/truenorth", "/usr/share/truenorth")
	}
	return found[:]
}

// Log message for a missing data directory.
data_problem :: proc() -> string {
	if root := variable(); root != "" { return fmt.tprintf("%s is set to %s, which contains no data directory", VARIABLE, root) }
	return fmt.tprintf("No data directory found in %s", strings.join(places(), ", ", context.temp_allocator))
}

@(private)
variable :: proc() -> string {
	return os.get_env(VARIABLE, context.temp_allocator)
}

@(private)
data_in :: proc(roots: []string) -> (folder: string, ok: bool) {
	for root in roots {
		folder = fmt.tprintf("%s/data", root)
		if os.is_directory(folder) { return folder, true }
	}
	return "", false
}

// ~/.config/truenorth on Linux. On Windows, all files are stored in the game directory.
settings :: proc() -> (folder: string, ok: bool) {
	when ODIN_OS == .Windows {
		folder = data_new() or_return
		return fmt.tprintf("%s/settings", folder), true
	} else {
		config, err := os.user_config_dir(context.temp_allocator)
		return fmt.tprintf("%s/truenorth", config), err == nil
	}
}

// Output directory for generated terrain.
terrain_new :: proc() -> (folder: string, ok: bool) {
	folder = data_new() or_return
	when ODIN_OS != .Windows {
		if installed() {
			user, err := os.user_data_dir(context.temp_allocator)
			return fmt.tprintf("%s/truenorth/terrain", user), err == nil
		}
	}
	return fmt.tprintf("%s/terrain", folder), true
}

// Download cache of the terrain generator.
cache :: proc() -> (folder: string, ok: bool) {
	folder = data_new() or_return
	when ODIN_OS != .Windows {
		if installed() {
			user, err := os.user_cache_dir(context.temp_allocator)
			return fmt.tprintf("%s/truenorth", user), err == nil
		}
	}
	return fmt.tprintf("%s/cache", folder), true
}

// The checkout of the essentials repository, for tools that modify its files.
essentials :: proc() -> (folder: string, ok: bool) {
	folder = os.get_env(ESSENTIALS_VARIABLE, context.temp_allocator)
	return folder, folder != "" && os.is_directory(folder)
}

essentials_problem :: proc() -> string {
	return fmt.tprintf("%s must be set to a checkout of the essentials repository", ESSENTIALS_VARIABLE)
}

// Installed: the data directory may be read-only.
@(private)
installed :: proc() -> bool {
	return ODIN_OS != .Windows && variable() == ""
}

// Search paths for region files. They may not exist.
terrain :: proc() -> []string {
	found := make([dynamic]string, context.temp_allocator)
	if folder, ok := data(); ok { append(&found, fmt.tprintf("%s/terrain", folder)) }
	when ODIN_OS != .Windows {
		// ~/.local/share/truenorth/terrain, as the installation directory isn't writable by the user.
		if folder, err := os.user_data_dir(context.temp_allocator); err == nil { append(&found, fmt.tprintf("%s/truenorth/terrain", folder)) }
	}
	return found[:]
}
