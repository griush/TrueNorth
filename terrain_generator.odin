package truenorth

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "earth"
import "folders"
import "forge:debug_ui"
import "generator"
import "terrain"
import mu "vendor:microui"

/*
Terrain generation from the F2 panel. Runs `truenorth terrain` as a child process, for memory isolation (several GB) and for cancellation at any point. A
reader thread captures its output for the panel. On completion, the terrain is reloaded.
*/
Terrain_Generator :: struct {
	latitude, longitude: f64, // degrees, center of the area
	width, height:       f64, // km
	level:               f64,
	name:                Text_Field,
	initialized:         bool, // the center has been initialized

	run:                 ^Terrain_Run, // the most recent run, or nil
	processed:           bool, // its result has been processed
}

@(private="file") LINES      :: 5
@(private="file") LINE_BYTES :: 200

@(private="file")
Terrain_Run :: struct {
	thread:  ^thread.Thread,
	process: os.Process,
	output:  ^os.File,
	started: time.Tick,
	seconds: f64,    // duration
	path:    string, // output file

	mutex:   sync.Mutex, // protects the fields below
	ended:   bool,
	stopped: bool, // cancelled by the user
	ok:      bool,
	lines:   [LINES][LINE_BYTES]u8,
	sizes:   [LINES]int,
	count:   int, // total number of lines
}

@(private="file")
running :: proc(panel: ^Terrain_Generator) -> bool { return panel.run != nil && !panel.processed }

@(private="file")
start :: proc(panel: ^Terrain_Generator, path: string, args: ..string) -> (problem: string) {
	program, err := os.get_executable_path(context.temp_allocator)
	if err != nil { return "cannot locate the executable" }
	command := make([dynamic]string, context.temp_allocator)
	lower_priority(&command)
	append(&command, program, "terrain")
	append(&command, ..args)

	output, input, pipe_err := os.pipe()
	if pipe_err != nil { return fmt.tprintf("cannot create a pipe: %v", pipe_err) }
	process, start_err := os.process_start({command = command[:], stdout = input, stderr = input})
	os.close(input)
	if start_err != nil {
		os.close(output)
		return fmt.tprintf("cannot start the process: %v", start_err)
	}
	context.allocator = runtime.heap_allocator() // shared with the reader thread
	run_free(panel.run)
	panel.run, panel.processed = new(Terrain_Run), false
	panel.run^ = {process = process, output = output, started = time.tick_now(), path = strings.clone(path)}
	panel.run.thread = thread.create_and_start_with_poly_data(panel.run, read_output, runtime.default_context())
	return ""
}

@(private="file")
run_free :: proc(run: ^Terrain_Run) {
	if run == nil { return }
	context.allocator = runtime.heap_allocator()
	thread.join(run.thread)
	thread.destroy(run.thread)
	delete(run.path)
	free(run)
}

// Reader thread, runs until the child process exits.
@(private="file")
read_output :: proc(run: ^Terrain_Run) {
	bytes: [512]u8
	for {
		n, err := os.read(run.output, bytes[:])
		if err != nil || n == 0 { break }
		sync.guard(&run.mutex)
		for b in bytes[:n] {
			at := run.count % LINES
			if b == '\n' {
				if run.sizes[at] == 0 { continue }
				run.count += 1
				run.sizes[run.count % LINES] = 0
			} else if run.sizes[at] < LINE_BYTES {
				run.lines[at][run.sizes[at]] = b if b < 128 else '?' // the font only covers ASCII
				run.sizes[at] += 1
			}
		}
	}
	os.close(run.output)
	// The process has exited or is about to. It must not be killed after this point, as its PID can be reused.
	sync.guard(&run.mutex)
	state, err := os.process_wait(run.process)
	run.ok      = err == nil && state.exited && state.exit_code == 0 && !run.stopped
	run.seconds = time.duration_seconds(time.tick_since(run.started))
	run.ended   = true
}

@(private="file")
stop :: proc(run: ^Terrain_Run) {
	sync.guard(&run.mutex)
	if run.ended { return }
	run.stopped = true
	_ = os.process_kill(run.process)
}

terrain_generator_destroy :: proc(panel: ^Terrain_Generator) {
	if panel.run == nil { return }
	stop(panel.run)
	remove_unfinished(panel.run)
	run_free(panel.run)
	panel.run = nil
}

@(private="file")
remove_unfinished :: proc(run: ^Terrain_Run) {
	thread.join(run.thread)
	if run.stopped { os.remove(fmt.tprintf("%s.unfinished", run.path)) }
}

// Once per frame. Returns whether new terrain requires a reload.
terrain_generator_update :: proc(panel: ^Terrain_Generator) -> (new_terrain: bool) {
	if !running(panel) || !thread.is_done(panel.run.thread) { return false }
	panel.processed = true
	remove_unfinished(panel.run)
	return panel.run.ok
}

terrain_generator_section :: proc(ui: ^debug_ui.State, panel: ^Terrain_Generator, sim: ^Simulation, ground: ^Ground) {
	ctx := &ui.ctx
	if .ACTIVE not_in mu.header(ctx, "Terrain generation") { return }
	mu.push_id(ctx, "terrain generator")
	defer mu.pop_id(ctx)
	here := earth.location(sim.current.position)
	if !panel.initialized {
		panel.initialized = true
		panel.latitude, panel.longitude = math.to_degrees(here.latitude), math.to_degrees(here.longitude)
		panel.width, panel.height, panel.level = 30, 30, generator.DEFAULT_LEVEL
		field_set(&panel.name, "region")
	}

	debug_ui.slider(ui, "Latitude",      &panel.latitude,  -85,  85,  "%.3f")
	debug_ui.slider(ui, "Longitude",     &panel.longitude, -180, 180, "%.3f")
	if .SUBMIT in mu.button(ctx, "Use aircraft position") { panel.latitude, panel.longitude = math.to_degrees(here.latitude), math.to_degrees(here.longitude) }
	debug_ui.slider(ui, "Extent E-W",    &panel.width,  5, 400, "%.0f km")
	debug_ui.slider(ui, "Extent N-S",    &panel.height, 5, 400, "%.0f km")
	debug_ui.slider(ui, "Max LOD level", &panel.level, generator.MIN_LEVEL, generator.MAX_LEVEL, "%.0f")
	panel.level = math.round(panel.level)
	level := u8(panel.level)
	debug_ui.value(ui, "Sample spacing", "%.0f m", terrain.level_spacing(level))

	scale  := earth.meters_per_degree(math.to_radians(panel.latitude)) // m per degree of longitude and latitude
	half   := [2]f64{panel.width, panel.height} * 500 / scale
	area   := terrain.Area{south = panel.latitude - half.y, west = panel.longitude - half.x, north = panel.latitude + half.y, east = panel.longitude + half.x}
	tile   := terrain.level_spacing(level) * terrain.QUADS / 1000 // km
	around := 2 * terrain.BLEND_DISTANCE / 1000.0
	tiles  := (panel.width + around + tile) * (panel.height + around + tile) / (tile * tile) * 4 / 3 // coarser levels add one third
	debug_ui.value(ui, "Tiles", "about %.0f", tiles)
	text_row(ui, "Name", panel.name.bytes[:32], &panel.name.size)
	mu.text(ctx, "Downloads several GB on the first run.")
	mu.text(ctx, "Memory usage: about 12 GB for 270 x 270 km.")
	when ODIN_DEBUG { mu.text(ctx, "Debug build: generation is significantly slower. Use ./build.sh release run") }
	for name in ([]string{"packs/default.pack", "earth/world.terrain"}) {
		if _, found := asset_path(name); !found {
			mu.text(ctx, fmt.tprintf("%s not found: %s. Install it with the Asset Manager (F8).", name,
				"trees and detailed ground materials are disabled" if name == "packs/default.pack" else "only sea outside of the detailed regions"))
		}
	}

	name := field_text(&panel.name)
	folder, has_folder := folders.terrain_new()
	path := fmt.tprintf("%s/%s.terrain", folder, name)
	switch {
	case running(panel):
		mu.label(ctx, fmt.tprintf("Running, %.0f s", time.duration_seconds(time.tick_since(panel.run.started))))
		if .SUBMIT in mu.button(ctx, "Cancel") { stop(panel.run) }
	case !is_simple_name(name):
		mu.label(ctx, "File names are limited to a-z, 0-9, - and _")
	case !has_folder:
		mu.text(ctx, fmt.tprintf("No terrain directory: HOME is not set, or %s is not a directory", folders.VARIABLE))
	case area.west < -180 || area.east > 180:
		mu.label(ctx, "The area can't cross the 180 degree meridian")
	case:
		if os.exists(path) { mu.text(ctx, fmt.tprintf("Overwrites the existing %s.terrain.", name)) }
		if .SUBMIT in mu.button(ctx, "Generate") {
			try(panel, path, fmt.tprintf("%.4f", area.south), fmt.tprintf("%.4f", area.west), fmt.tprintf("%.4f", area.north), fmt.tprintf("%.4f", area.east), path, fmt.tprintf("%d", level))
		}
	}
	output_rows(ctx, panel)

	if len(ground.files) == 0 { return }
	mu.label(ctx, "Installed regions")
	for file, i in ground.files {
		mu.push_id(ctx, uintptr(i))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {-80, -1})
		mu.label(ctx, fmt.tprintf("%s, level %d", file, ground.regions[i + 1].header.max_level))
		if running(panel) { mu.label(ctx, "") } else if .SUBMIT in mu.button(ctx, "Update") {
			// Matched by full path, as file names are not unique across the data directories.
			for place in folders.terrain() {
				old := fmt.tprintf("%s/%s", place, file)
				if os.exists(old) { try(panel, old, "update", old); break }
			}
		}
	}
	mu.layout_row(ctx, {-1})
	mu.text(ctx, "Update: regenerate after OpenStreetMap changes.")
}

@(private="file")
try :: proc(panel: ^Terrain_Generator, path: string, args: ..string) {
	problem := start(panel, path, ..args)
	if problem != "" { fail(panel, problem) }
}

// Reports an error in the output area.
@(private="file")
fail :: proc(panel: ^Terrain_Generator, problem: string) {
	context.allocator = runtime.heap_allocator()
	run_free(panel.run)
	panel.run, panel.processed = new(Terrain_Run), true
	panel.run.thread = thread.create_and_start(proc() {}, runtime.default_context())
	panel.run.sizes[0] = copy(panel.run.lines[0][:], problem)
	panel.run.count, panel.run.ended = 1, true
}

@(private="file")
output_rows :: proc(ctx: ^mu.Context, panel: ^Terrain_Generator) {
	run := panel.run
	if run == nil { return }
	sync.guard(&run.mutex)
	for i in max(run.count - LINES + 1, 0)..=run.count {
		line := run.lines[i % LINES][:run.sizes[i % LINES]]
		if len(line) > 0 { mu.text(ctx, strings.trim_right_space(string(line))) }
	}
	if !panel.processed { return }
	switch {
	case run.stopped: mu.label(ctx, "Cancelled. Completed downloads remain cached.")
	case run.ok:      mu.label(ctx, fmt.tprintf("Completed in %.0f s", run.seconds))
	case:             mu.label(ctx, "Generation failed")
	}
}
