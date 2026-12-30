package asset_manager

import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "../folders"

USAGE :: `Manages the assets from the fsim-assets repository in the data directory. Equivalent to the Asset Manager (F8).

	fsim assets
		Lists all assets and their status.

	fsim assets install <file>...
		Installs assets, overwriting local modifications. <file> is a path such as sky/stars.bin, or a file name such as stars.bin.
		"all" installs every missing asset.

	fsim assets update
		Updates all outdated assets. Locally modified files are skipped.

	fsim assets remove <file>...
		Removes assets from the data directory.

	fsim assets index
		Regenerates assets/index.txt after a change in assets/. Requires the source directory.
`

// `args` are the arguments after `fsim assets`.
command :: proc(args: []string) -> (ok: bool) {
	subcommand := args[0] if len(args) > 0 else "list"
	valid: bool
	switch subcommand {
	case "list", "update", "index": valid = len(args) <= 1
	case "install", "remove":       valid = len(args) >= 2
	}
	if !valid {
		fmt.eprint(USAGE)
		return false
	}
	problem: Problem
	if subcommand == "index" { problem = write_index() } else { problem = run(subcommand, args[min(len(args), 1):]) }
	if text, failed := problem.?; failed {
		fmt.eprintfln("Error: %s", text)
		return false
	}
	return true
}

@(private="file")
run :: proc(subcommand: string, names: []string) -> Problem {
	data, found := folders.data_new()
	if !found { return folders.data_problem() }
	work: Work
	list := fetch(&work, data) or_return
	defer list_destroy(&list)

	if subcommand == "list" {
		for e in list.entries { fmt.printfln("%-28s %-26s %s", e.path, e.name, describe(e)) }
		return nil
	}

	paths := make([dynamic]string, context.temp_allocator)
	if subcommand == "update" || (subcommand == "install" && len(names) == 1 && names[0] == "all") {
		wanted := State.Outdated if subcommand == "update" else .Missing
		for e in list.entries {
			if e.state == wanted { append(&paths, e.path) }
			if e.state == .Changed && subcommand == "update" { fmt.printfln("Skipped %s: modified locally. To overwrite it: fsim assets install %s", e.path, e.path) }
		}
	} else {
		each: for name in names {
			for e in list.entries {
				if e.path != name && os.base(e.path) != name { continue }
				if subcommand == "remove" && e.state == .Missing { return fmt.tprintf("%s is not installed", e.path) }
				if !slice.contains(paths[:], e.path) { append(&paths, e.path) }
				continue each
			}
			return fmt.tprintf("unknown asset: %s", name)
		}
	}
	if len(paths) == 0 {
		fmt.println("No changes.")
		return nil
	}

	if subcommand == "remove" {
		if can_write(data) { remove(data, paths[:]) or_return } else { remove_as_system(data, paths[:]) or_return }
		fmt.println("Removed:", strings.join(paths[:], ", ", context.temp_allocator))
		return nil
	}
	fmt.printfln("Downloading %s...", strings.join(paths[:], ", ", context.temp_allocator))
	os.make_directory_all(data) // a failure is reported by the installation
	staged := stage(&work, list, paths[:], data) or_return
	if can_write(data) { install(staged, data, paths[:]) or_return } else { install_as_system(staged, data) or_return }
	fmt.printfln("Installed %.1f MB", f64(work.total) / 1e6)
	return nil
}

// For example "update from 2026-01-01 to 2026-02-01, 3.4 MB".
@(require_results)
describe :: proc(e: Entry) -> string {
	size := fmt.tprintf("%.1f MB", f64(e.size) / 1e6) if e.size > 1e5 else fmt.tprintf("%.0f kB", math.ceil(f64(e.size) / 1e3))
	switch e.state {
	case .Missing:  return fmt.tprintf("not installed, %s", size)
	case .Current:  return fmt.tprintf("up to date, %s", e.date)
	case .Outdated: return fmt.tprintf("update from %s to %s, %s", e.installed if e.installed != "" else "unknown version", e.date, size)
	case .Changed:  return fmt.tprintf("modified locally, repository: %s", e.date)
	case .Dropped:  return "removed from the repository"
	}
	return ""
}

// Development only: regenerates the repository index from the working tree.
@(private="file")
write_index :: proc() -> Problem {
	folder, developing := folders.assets()
	if !developing { return fmt.tprintf("%s must be set to the source directory, which contains assets/", folders.VARIABLE) }
	path := fmt.tprintf("%s/%s", folder, INDEX)
	old: []Asset
	if text, err := os.read_entire_file(path, context.temp_allocator); err == nil {
		wrong_line: int
		old, wrong_line = index_parse(string(text), context.temp_allocator)
		if wrong_line != 0 { return fmt.tprintf("%s: syntax error in line %d", path, wrong_line) }
	}
	year, month, day := time.date(time.now())
	today := fmt.tprintf("%d-%02d-%02d", year, int(month), day)

	assets := make([dynamic]Asset, context.temp_allocator)
	for sub in FOLDERS {
		files, err := os.read_all_directory_by_path(fmt.tprintf("%s/%s", folder, sub), context.temp_allocator)
		if err != nil { return fmt.tprintf("cannot read assets/%s: %v", sub, err) }
		slice.sort_by(files, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
		for file in files {
			asset := Asset{path = fmt.tprintf("%s/%s", sub, file.name), date = today, size = file.size, name = file.name}
			if file.type != .Regular || !is_safe_path(asset.path) { continue }
			if file.size < 1000 {
				start, _ := os.read_entire_file(file.fullpath, context.temp_allocator)
				if strings.has_prefix(string(start), "version https://git-lfs") { return fmt.tprintf("%s is a Git LFS pointer. Run: git -C assets lfs pull", asset.path) }
			}
			asset.hash = file_hash(file.fullpath)
			if asset.hash == "" { return fmt.tprintf("cannot read %s", asset.path) }
			known, is_known := find(old, asset.path)
			if is_known {
				asset.name = old[known].name
				if old[known].hash == asset.hash { asset.date = old[known].date }
			}
			if !is_known || old[known].hash != asset.hash { fmt.printfln("%s: %s", "new" if !is_known else "changed", asset.path) }
			append(&assets, asset)
		}
	}
	for asset in old { if _, still := find(assets[:], asset.path); !still { fmt.println("removed:", asset.path) } }
	if err := os.write_entire_file(path, index_write(assets[:], context.temp_allocator)); err != nil { return fmt.tprintf("cannot write %s: %v", path, err) }
	fmt.printfln("%s: %d files", path, len(assets))
	return nil
}
