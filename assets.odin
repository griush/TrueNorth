package fsim

import "core:log"
import "core:os"
import "core:strings"
import "folders"

/*
Loads files of the fsim-assets repository: the global terrain, the star catalogue and others. The build copies them to the data directory,
and asset_manager.odin downloads them.

All of them are optional and may be corrupt, so every caller must provide a fallback.
*/
asset_path :: proc(name: string, allocator := context.temp_allocator) -> (path: string, found: bool) {
	folder := folders.data() or_return
	path    = strings.concatenate({folder, "/", name}, allocator)
	return path, os.is_file(path)
}

// `without` describes the fallback for the log. The caller owns the result.
asset_read :: proc(name, without: string, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	path, found := asset_path(name)
	if !found {
		log.warnf("data/%s not found: %s", name, without)
		return
	}
	err: os.Error
	bytes, err = os.read_entire_file(path, allocator)
	if err != nil { log.errorf("Cannot read %s: %v. %s", path, err, without) }
	return bytes, err == nil
}
