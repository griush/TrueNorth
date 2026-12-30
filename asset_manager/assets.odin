package asset_manager

import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "../folders"

// This endpoint resolves Git LFS objects. TRUENORTH_ASSETS_URL overrides it, for mirrors and tests.
SERVER   :: "https://github.com/griush/essentials/raw/main"
VARIABLE :: "TRUENORTH_ASSETS_URL"

State :: enum {
	Missing,  // not installed
	Current,
	Outdated,
	Changed,  // modified locally, so an update would discard the changes
	Dropped,  // installed, but no longer in the repository
}

Entry :: struct {
	using asset: Asset,  // from the repository index, or from the installed one if dropped
	state:       State,
	installed:   string, // date of the installed version, or "" if unknown
}

List :: struct {
	entries: []Entry,
	arena:   virtual.Arena, // owns all memory of the list
}

// Progress of a worker thread. All fields are accessed atomically.
Work :: struct {
	cancel:      bool,
	done, total: i64, // bytes
}

Problem :: union { string } // allocated with the temporary allocator

list_destroy :: proc(list: ^List) {
	virtual.arena_destroy(&list.arena)
	list^ = {}
}

// Downloads the repository index and compares it to the installed files.
@(require_results)
fetch :: proc(work: ^Work, data: string) -> (list: List, problem: Problem) {
	folder := staging_folder(data) or_return
	path   := fmt.tprintf("%s/%s", folder, INDEX)
	download(work, INDEX, path, 0) or_return
	text, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil { return list, fmt.tprintf("cannot read %s: %v", path, err) }
	return compare(string(text), data)
}

// `text` is the repository index.
@(require_results)
compare :: proc(text, data: string) -> (list: List, problem: Problem) {
	if virtual.arena_init_growing(&list.arena) != nil { return list, "out of memory" }
	defer if problem != nil { list_destroy(&list) }
	allocator := virtual.arena_allocator(&list.arena)
	assets, wrong_line := index_parse(strings.clone(text, allocator), allocator)
	if wrong_line != 0 { return list, fmt.tprintf("syntax error in the index of essentials, line %d. This version of TrueNorth may be outdated", wrong_line) }
	here := installed(data, allocator)

	entries := make([dynamic]Entry, allocator)
	for asset in assets {
		entry := Entry{asset = asset}
		known, is_known := find(here, asset.path)
		if is_known { entry.installed = here[known].date }
		path := fmt.tprintf("%s/%s", data, asset.path)
		if os.is_file(path) {
			now := file_hash(path)
			switch {
			case now == asset.hash:
				entry.state, entry.installed = .Current, asset.date
			case is_known && now != here[known].hash:
				entry.state = .Changed
			case:
				entry.state = .Outdated // or of unknown origin
			}
		} else {
			entry.installed = ""
		}
		append(&entries, entry)
	}
	for asset in here {
		if _, still := find(assets, asset.path); still || !os.is_file(fmt.tprintf("%s/%s", data, asset.path)) { continue }
		append(&entries, Entry{asset = asset, state = .Dropped, installed = asset.date})
	}
	list.entries = entries[:]
	return list, nil
}

// The index of the data directory. Empty if it is missing or invalid.
@(private="file")
installed :: proc(data: string, allocator := context.allocator) -> []Asset {
	text, err := os.read_entire_file(fmt.tprintf("%s/%s", data, INDEX), allocator)
	if err != nil { return nil }
	assets, _ := index_parse(string(text), allocator)
	return assets
}

/*
Downloads files to a staging directory and verifies their hashes. The data directory is not modified. `staged` contains the files to install and the
updated index.
*/
@(require_results)
stage :: proc(work: ^Work, list: List, paths: []string, data: string) -> (staged: string, problem: Problem) {
	staged = fmt.tprintf("%s/new", staging_folder(data) or_return)
	os.remove_all(staged)
	total: i64
	for path in paths {
		i, found := find(list.entries, path)
		if !found || list.entries[i].state == .Dropped { return staged, fmt.tprintf("%s is not in the index of essentials", path) }
		total += list.entries[i].size
	}
	sync.atomic_store(&work.total, total)

	assets := make([dynamic]Asset, context.temp_allocator)
	append(&assets, ..installed(data, context.temp_allocator))
	before: i64
	for path in paths {
		i, _ := find(list.entries, path)
		asset := list.entries[i].asset
		to    := fmt.tprintf("%s/%s", staged, path)
		download(work, path, to, before) or_return
		before += asset.size
		sync.atomic_store(&work.done, before)
		if file_hash(to) != asset.hash { return staged, fmt.tprintf("%s: SHA-256 mismatch. Fetch the index again, as the file may have been updated", path) }
		if known, is_known := find(assets[:], path); is_known { assets[known] = asset } else { append(&assets, asset) }
	}
	index := fmt.tprintf("%s/%s", staged, INDEX)
	if err := os.write_entire_file(index, index_write(assets[:], context.temp_allocator)); err != nil {
		return staged, fmt.tprintf("cannot write %s: %v", index, err)
	}
	return staged, nil
}

// Installs the staged files into the data directory. Each file is replaced atomically. On Windows, the targets must not be open.
@(require_results)
install :: proc(staged, data: string, paths: []string) -> Problem {
	put :: proc(staged, data, path: string) -> Problem {
		to  := fmt.tprintf("%s/%s", data, path)
		new := fmt.tprintf("%s.new", to)
		if err := os.make_directory_all(os.dir(to)); err != nil && err != .Exist { return fmt.tprintf("cannot create the directory of %s: %v", to, err) }
		err := os.copy_file(new, fmt.tprintf("%s/%s", staged, path)) // copy instead of rename, as the cache can be on a different file system
		if err == nil { err = os.rename(new, to) }
		if err != nil {
			os.remove(new)
			return fmt.tprintf("cannot replace %s: %v", to, err)
		}
		return nil
	}
	for path in paths { put(staged, data, path) or_return }
	put(staged, data, INDEX) or_return // last, so that the index never refers to files that aren't installed
	os.remove_all(staged)
	return nil
}

@(require_results)
remove :: proc(data: string, paths: []string) -> Problem {
	for path in paths {
		if !is_safe_path(path) { return fmt.tprintf("%s is not a valid asset path", path) }
		if err := os.remove(fmt.tprintf("%s/%s", data, path)); err != nil { return fmt.tprintf("cannot remove %s/%s: %v", data, path, err) }
	}
	return nil
}

// Tests for write permission.
@(require_results)
can_write :: proc(data: string) -> bool {
	path := fmt.tprintf("%s/.truenorth-can-write", data)
	file, err := os.create(path)
	if err != nil { return false }
	os.close(file)
	os.remove(path)
	return true
}

// Cache directory for downloads. Always absolute, as it is passed to other processes.
@(private="file")
staging_folder :: proc(data: string) -> (folder: string, problem: Problem) {
	if can_write(data) {
		cache, _ := folders.cache()
		folder = fmt.tprintf("%s/assets", cache)
	} else {
		user, err := os.user_cache_dir(context.temp_allocator)
		if err != nil { return "", "no cache directory: HOME is not set" }
		folder = fmt.tprintf("%s/truenorth/assets", user)
	}
	if err := os.make_directory_all(folder); err != nil && err != .Exist { return "", fmt.tprintf("cannot create the directory %s: %v", folder, err) }
	whole, err := os.get_absolute_path(folder, context.temp_allocator)
	if err != nil { return "", fmt.tprintf("cannot resolve the directory %s: %v", folder, err) }
	return whole, nil
}

// "" on read errors.
@(require_results)
file_hash :: proc(path: string, allocator := context.temp_allocator) -> string {
	file, err := os.open(path)
	if err != nil { return "" }
	defer os.close(file)
	h: hash.Context
	hash.init(&h, .SHA256)
	room := make([]u8, 1 << 20, context.temp_allocator)
	for {
		n, read_err := os.read(file, room)
		if n > 0 { hash.update(&h, room[:n]) }
		if read_err == .EOF || (read_err == nil && n == 0) { break }
		if read_err != nil { return "" }
	}
	digest: [32]u8
	hash.final(&h, digest[:])
	return string(hex.encode(digest[:], allocator))
}

// Uses the curl executable for TLS, like the terrain generator. `before` is the number of bytes of `work` that are already complete.
@(private="file")
download :: proc(work: ^Work, name, path: string, before: i64) -> Problem {
	server := os.get_env(VARIABLE, context.temp_allocator)
	if server == "" { server = SERVER }
	if err := os.make_directory_all(os.dir(path)); err != nil && err != .Exist { return fmt.tprintf("cannot create the directory of %s: %v", path, err) }

	errors, their_errors, pipe_err := os.pipe()
	if pipe_err != nil { return fmt.tprintf("cannot start curl: %v", pipe_err) }
	defer os.close(errors)
	process, err := os.process_start({
		command = {"curl", "--fail", "--silent", "--show-error", "--location", "--retry", "3", "--connect-timeout", "20", "--output", path, fmt.tprintf("%s/%s", server, name)},
		stderr  = their_errors,
	})
	os.close(their_errors)
	if err != nil { return fmt.tprintf("curl is required, but cannot be started: %v", err) }

	for {
		state, wait_err := os.process_wait(process, 100 * time.Millisecond)
		if wait_err == .Timeout {
			if sync.atomic_load(&work.cancel) {
				_ = os.process_kill(process)
				_, _ = os.process_wait(process)
				return "cancelled"
			}
			if info, info_err := os.stat(path, context.temp_allocator); info_err == nil { sync.atomic_store(&work.done, before + info.size) }
			continue
		}
		if wait_err != nil { return fmt.tprintf("cannot wait for curl: %v", wait_err) }
		if state.exit_code != 0 || !state.exited {
			message: [512]u8
			n, _ := os.read(errors, message[:])
			return fmt.tprintf("cannot download %s: %s", name, strings.trim_space(strings.clone(string(message[:n]), context.temp_allocator)))
		}
		return nil
	}
}
