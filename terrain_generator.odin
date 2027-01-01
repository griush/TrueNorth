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
	shape:               Area_Shape,
	latitude, longitude: f64, // degrees, center of the area. For .Center
	width, height:       f64, // km, for .Center
	corners:             terrain.Area, // degrees, for .Corners
	level:               f64,
	name:                Text_Field,
	initialized:         bool, // the area has been initialized

	run:                 ^Terrain_Run, // the most recent run, or nil
	processed:           bool, // its result has been processed
}

// How the area is entered in the panel.
Area_Shape :: enum {
	Center,  // center and extent
	Corners, // southwest and northeast corners
}

@(private="file") MIN_EXTENT :: 5   // km
@(private="file") MAX_EXTENT :: 400 // km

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

// Area in degrees from its center in degrees, and its extent in km.
@(private="file")
area_around :: proc(latitude, longitude, width, height: f64) -> terrain.Area {
	half := [2]f64{width, height} * 500 / earth.meters_per_degree(math.to_radians(latitude))
	return {south = latitude - half.y, west = longitude - half.x, north = latitude + half.y, east = longitude + half.x}
}

// East-west and north-south extent in km, the former at the central latitude.
@(private="file")
area_size :: proc(area: terrain.Area) -> [2]f64 {
	scale := earth.meters_per_degree(math.to_radians((area.south + area.north) / 2))
	return [2]f64{area.east - area.west, area.north - area.south} * scale / 1000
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

	if debug_ui.dropdown(ui, "Area", &panel.shape, [Area_Shape]string{.Center = "Center and extent", .Corners = "SW and NE corners"}) {
		// Keep the same area.
		switch panel.shape {
		case .Corners:
			panel.corners = area_around(panel.latitude, panel.longitude, panel.width, panel.height)
		case .Center:
			c := panel.corners
			panel.latitude, panel.longitude = (c.south + c.north) / 2, (c.west + c.east) / 2
			size := area_size(c)
			panel.width  = clamp(size.x, MIN_EXTENT, MAX_EXTENT)
			panel.height = clamp(size.y, MIN_EXTENT, MAX_EXTENT)
		}
	}
	area: terrain.Area
	size: [2]f64 // km
	latitude, longitude := math.to_degrees(here.latitude), math.to_degrees(here.longitude)
	switch panel.shape {
	case .Center:
		debug_ui.slider(ui, "Latitude",   &panel.latitude,  -85,  85,  "%.3f")
		debug_ui.slider(ui, "Longitude",  &panel.longitude, -180, 180, "%.3f")
		if .SUBMIT in mu.button(ctx, "Use aircraft position") { panel.latitude, panel.longitude = latitude, longitude }
		debug_ui.slider(ui, "Extent E-W", &panel.width,  MIN_EXTENT, MAX_EXTENT, "%.0f km")
		debug_ui.slider(ui, "Extent N-S", &panel.height, MIN_EXTENT, MAX_EXTENT, "%.0f km")
		area = area_around(panel.latitude, panel.longitude, panel.width, panel.height)
		size = {panel.width, panel.height}
	case .Corners:
		c := &panel.corners
		debug_ui.slider(ui, "SW latitude",  &c.south, -85,  85,  "%.4f")
		debug_ui.slider(ui, "SW longitude", &c.west,  -180, 180, "%.4f")
		if .SUBMIT in mu.button(ctx, "Use aircraft position as SW") { c.south, c.west = latitude, longitude }
		debug_ui.slider(ui, "NE latitude",  &c.north, -85,  85,  "%.4f")
		debug_ui.slider(ui, "NE longitude", &c.east,  -180, 180, "%.4f")
		if .SUBMIT in mu.button(ctx, "Use aircraft position as NE") { c.north, c.east = latitude, longitude }
		area = c^
		size = area_size(area)
		debug_ui.value(ui, "Extent", "%.1f x %.1f km", size.x, size.y)
	}
	ordered := area.south < area.north && area.west < area.east
	debug_ui.slider(ui, "Max LOD level", &panel.level, generator.MIN_LEVEL, generator.MAX_LEVEL, "%.0f")
	panel.level = math.round(panel.level)
	level := u8(panel.level)
	debug_ui.value(ui, "Sample spacing", "%.0f m", terrain.level_spacing(level))

	tile   := terrain.level_spacing(level) * terrain.QUADS / 1000 // km
	around := 2 * terrain.BLEND_DISTANCE / 1000.0
	tiles  := (size.x + around + tile) * (size.y + around + tile) / (tile * tile) * 4 / 3 // coarser levels add one third
	if ordered { debug_ui.value(ui, "Tiles", "about %.0f", tiles) }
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
	case !ordered:
		mu.text(ctx, "The NE corner must be north and east of the SW corner")
	case panel.shape == .Corners && max(size.x, size.y) > MAX_EXTENT:
		mu.label(ctx, fmt.tprintf("The area is limited to %d x %d km", MAX_EXTENT, MAX_EXTENT))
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
