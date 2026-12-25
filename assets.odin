package fsim

import "core:log"
import "core:os"
import "core:strings"
import "folders"

/*
What comes from the repository fsim-assets: the coarse Earth, the stars and so on. The build copies it to the data folder.

The game must work without any of it, or with a broken file. So whoever reads something here also has a simple replacement for it.
*/
asset_path :: proc(name: string, allocator := context.temp_allocator) -> (path: string, found: bool) {
	folder := folders.data() or_return
	path    = strings.concatenate({folder, "/", name}, allocator)
	return path, os.is_file(path)
}

// `without` says what the player will notice if it's not there. The result must be deleted.
asset_read :: proc(name, without: string, allocator := context.allocator) -> (bytes: []u8, ok: bool) {
	path, found := asset_path(name)
	if !found {
		log.warnf("There is no data/%s: %s", name, without)
		return
	}
	err: os.Error
	bytes, err = os.read_entire_file(path, allocator)
	if err != nil { log.errorf("Cannot read %s: %v. %s", path, err, without) }
	return bytes, err == nil
}
