package fsim

import "asset_manager"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "folders"
import "forge:debug_ui"
import "forge:gpu"
import "forge:input"
import mu "vendor:microui"

/*
Asset manager, F8: lists the contents of the fsim-assets repository, and installs, updates and removes them. Network and disk I/O run on a
worker thread. The main thread then closes all files, replaces them and reloads the world. Input profiles are applied without reloading the world.
See package asset_manager.
*/
Asset_Manager :: struct {
	list:    asset_manager.List, // empty until the first fetch
	fetched: bool,
	job:     ^Asset_Job, // or nil
	message: [400]u8,
	size:    int,
}

@(private="file") Asset_Task :: enum { Fetch, Install, Remove }

// Outlives the game if it exits during the operation, so everything in it uses the heap allocator.
@(private="file")
Asset_Job :: struct {
	thread:    ^thread.Thread,
	work:      asset_manager.Work,
	task:      Asset_Task,
	data:      string, // data directory
	as_system: bool,   // the data directory requires elevated privileges
	list:      asset_manager.List, // the fetched list, or one borrowed from the manager
	paths:     []string,
	staged:    string, // directory of the staged files
	problem:   string, // "" on success
}

asset_manager_destroy :: proc(manager: ^Asset_Manager) {
	if job := manager.job; job != nil {
		sync.atomic_store(&job.work.cancel, true)
		// The job may be blocked on the authentication dialog. Don't join it, and leak the list that it borrows.
		if job.as_system && !thread.is_done(job.thread) { return }
		thread.join(job.thread)
		if job.task == .Fetch { asset_manager.list_destroy(&job.list) }
		job_free(job)
	}
	asset_manager.list_destroy(&manager.list)
}

@(private="file")
job_free :: proc(job: ^Asset_Job) {
	context.allocator = runtime.heap_allocator()
	thread.destroy(job.thread)
	for path in job.paths { delete(path) }
	delete(job.paths)
	delete(job.data)
	delete(job.staged)
	delete(job.problem)
	free(job)
}

@(private="file")
job_start :: proc(manager: ^Asset_Manager, task: Asset_Task, paths: []string) {
	if manager.job != nil { return }
	data, found := folders.data_new()
	if !found {
		manager.size = copy(manager.message[:], folders.data_problem())
		return
	}
	if task == .Install { os.make_directory_all(data) } // a failure is reported by the installation
	manager.size = 0
	context.allocator = runtime.heap_allocator()
	job := new(Asset_Job)
	job.task, job.data, job.list = task, strings.clone(data), manager.list
	job.as_system = !asset_manager.can_write(data)
	job.paths = make([]string, len(paths))
	for path, i in paths { job.paths[i] = strings.clone(path) }
	manager.job = job
	job.thread  = thread.create_and_start_with_poly_data(job, job_run, runtime.default_context())
}

@(private="file")
job_run :: proc(job: ^Asset_Job) {
	problem: asset_manager.Problem
	switch job.task {
	case .Fetch:
		job.list, problem = asset_manager.fetch(&job.work, job.data)
	case .Install:
		staged: string
		staged, problem = asset_manager.stage(&job.work, job.list, job.paths, job.data)
		job.staged = strings.clone(staged)
		// Blocks on authentication, so it runs on the worker thread. The game keeps its handles to the old files until it reloads.
		if problem == nil && job.as_system { problem = asset_manager.install_as_system(job.staged, job.data) }
	case .Remove:
		if job.as_system { problem = asset_manager.remove_as_system(job.data, job.paths) }
	}
	if text, failed := problem.?; failed { job.problem = strings.clone(text) }
	free_all(context.temp_allocator)
}

// Modifies the data directory. No affected file may be open.
@(private="file")
job_apply :: proc(job: ^Asset_Job) {
	if job.as_system { return } // already done by the worker
	problem: asset_manager.Problem
	#partial switch job.task {
	case .Install: problem = asset_manager.install(job.staged, job.data, job.paths)
	case .Remove:  problem = asset_manager.remove(job.data, job.paths)
	}
	if text, failed := problem.?; failed { job.problem = strings.clone(text, runtime.heap_allocator()) }
}

// Once per frame, before any use of the world.
asset_manager_update :: proc(manager: ^Asset_Manager, world: World, editor: ^Pack_Editor, controls: ^input.State) -> gpu.Error {
	job := manager.job
	if job == nil || !thread.is_done(job.thread) { return nil }
	if job.task != .Fetch && pack_editor_busy(editor) { return nil } // the pack editor reads and writes the same packs
	manager.job = nil
	defer job_free(job)

	if job.task == .Fetch {
		if job.problem == "" {
			asset_manager.list_destroy(&manager.list)
			manager.list, manager.fetched = job.list, true
		}
	} else if job.problem == "" {
		devices: int
		for path in job.paths { if strings.has_prefix(path, "devices/") { devices += 1 } }
		if devices == len(job.paths) {
			job_apply(job)
		} else {
			world_reload_assets(world, job, job_apply) or_return
			editor.id, editor.changing = 0, 0 // the entry selected in the F7 panel may no longer exist
		}
		if devices > 0 { controls_reload_devices(controls) }
		if job.problem == "" {
			for &e in manager.list.entries {
				for path in job.paths {
					if e.path != path { continue }
					if job.task == .Install { e.state, e.installed = .Current, e.date } else { e.installed = ""; if e.state != .Dropped { e.state = .Missing } }
				}
			}
			log.infof("Assets: %v %s", job.task, strings.join(job.paths, ", ", context.temp_allocator))
		}
	}
	text := job.problem
	if text != "" {
		log.errorf("Assets: %s", text)
		text = fmt.tprintf("Failed: %s", text)
	} else if job.task != .Fetch {
		text = "Done"
	}
	manager.size = copy(manager.message[:], text)
	return nil
}

asset_manager_window :: proc(ui: ^debug_ui.State, manager: ^Asset_Manager, editor: ^Pack_Editor) {
	ctx := &ui.ctx
	visible := mu.window(ctx, "Asset Manager", {340, 60, 640, 420}, {.NO_CLOSE}) // scope-deferred: the window ends with this procedure
	if !visible { return }
	job := manager.job
	missing, outdated := make([dynamic]string, context.temp_allocator), make([dynamic]string, context.temp_allocator)
	for e in manager.list.entries {
		#partial switch e.state {
		case .Missing:  append(&missing, e.path)
		case .Outdated: append(&outdated, e.path)
		}
	}

	mu.layout_row(ctx, {-1})
	mu.text(ctx, "Source: github.com/griush/fsim-assets")
	if editor.developing { mu.text(ctx, "Development build: the next build overwrites these files with those in assets/.") }
	if job == nil {
		mu.layout_row(ctx, {120, 150, 170})
		if .SUBMIT in mu.button(ctx, "Fetch") { job_start(manager, .Fetch, nil) }
		if len(outdated) > 0 && .SUBMIT in mu.button(ctx, fmt.tprintf("Update all (%d)", len(outdated)))    { job_start(manager, .Install, outdated[:]) }
		if len(missing)  > 0 && .SUBMIT in mu.button(ctx, fmt.tprintf("Install missing (%d)", len(missing))) { job_start(manager, .Install, missing[:]) }
	} else {
		done, total := sync.atomic_load(&job.work.done), sync.atomic_load(&job.work.total)
		loading     := job.task == .Install && (total == 0 || done < total)
		mu.layout_row(ctx, {-90, -1})
		switch {
		case job.task == .Fetch: mu.label(ctx, "Fetching index...")
		case loading:            mu.label(ctx, fmt.tprintf("Downloading: %.1f of %.1f MB", f64(done) / 1e6, f64(total) / 1e6))
		case job.as_system:      mu.label(ctx, "Elevated privileges required: waiting for authentication...")
		case:                    mu.label(ctx, "Installing...")
		}
		if loading && .SUBMIT in mu.button(ctx, "Cancel") { sync.atomic_store(&job.work.cancel, true) }
	}
	mu.layout_row(ctx, {-1})
	if manager.size > 0 { mu.text(ctx, string(manager.message[:manager.size])) }
	if !manager.fetched {
		mu.label(ctx, "Fetch the index to list available assets and updates.")
		return
	}

	for e in manager.list.entries {
		mu.push_id(ctx, e.path)
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {150, -160, 75, -1})
		mu.label(ctx, e.name)
		mu.label(ctx, asset_manager.describe(e))
		labels := [asset_manager.State]string{.Missing = "Install", .Current = "", .Outdated = "Update", .Changed = "Replace", .Dropped = ""}
		label  := labels[e.state] if job == nil else ""
		if label == "" { mu.label(ctx, "") } else if .SUBMIT in mu.button(ctx, label) { job_start(manager, .Install, {e.path}) }
		// Excludes locally modified files, as they can't be recovered.
		if e.state == .Missing || e.state == .Changed || job != nil { mu.label(ctx, "") } else if .SUBMIT in mu.button(ctx, "Remove") { job_start(manager, .Remove, {e.path}) }
	}
}
