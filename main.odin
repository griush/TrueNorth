package fsim

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
@(require) import "core:os" // only for the log of a bundle on Windows
@(require) import "core:mem" // only used in debug builds
import "core:time"
import "earth"
import "flight"
import "weather"
import "forge:debug_draw"
import "forge:debug_ui"
import "forge:gpu"
import "forge:input"
import "forge:platform"

FSIM_VERSION :: "0.1.0"

Panel :: enum { Flight, World, Performance, Controls, Graphics, Airports, Models }

@(rodata)
PANEL_KEYS := [Panel]platform.Key{
	.Flight      = .F1,
	.World       = .F2,
	.Performance = .F3,
	.Controls    = .F4,
	.Graphics    = .F5,
	.Airports    = .F6,
	.Models      = .F7,
}

// For keyboards where some of those keys do something else.
@(rodata)
PANEL_NUMBERS := [Panel]platform.Key{
	.Flight      = .Num_1,
	.World       = .Num_2,
	.Performance = .Num_3,
	.Controls    = .Num_4,
	.Graphics    = .Num_5,
	.Airports    = .Num_6,
	.Models      = .Num_7,
}

// Set by the build when it makes a bundle, for players.
BUNDLE :: #config(BUNDLE, false)

// A bundle on Windows has no console to write to, so there the log is a file next to the game.
@(private="file") LOG_TO_FILE :: BUNDLE && ODIN_OS == .Windows

@(private="file")
logger_create :: proc() -> log.Logger {
	level: log.Level = .Debug when ODIN_DEBUG else .Info
	when LOG_TO_FILE {
		folder, _ := os.get_executable_directory(context.temp_allocator)
		file, err := os.create(fmt.tprintf("%s/log.txt", folder))
		if err != nil { return log.nil_logger() } // such as in a folder that we can't write to
		return log.create_file_logger(file, level)
	} else {
		return log.create_console_logger(level)
	}
}

@(private="file")
logger_destroy :: proc(logger: log.Logger) {
	when LOG_TO_FILE {
		if logger.data != nil { log.destroy_file_logger(logger) }
	} else {
		log.destroy_console_logger(logger)
	}
}

main :: proc() {
	context.logger = logger_create()
	defer logger_destroy(context.logger)

	// Report leaks and bad frees in debug builds.
	when ODIN_DEBUG {
		tracking: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracking, context.allocator)
		context.allocator = mem.tracking_allocator(&tracking)
		defer {
			for _, leak in tracking.allocation_map {
				log.errorf("Leaked %d bytes from %v", leak.size, leak.location)
			}
			mem.tracking_allocator_destroy(&tracking)
		}
	}

	log.info("fsim", FSIM_VERSION)
	if !run() {
		log.fatal("fsim cannot continue, see the errors above")
	}
}

run :: proc() -> (ok: bool) {
	if err := platform.init(); err != nil {
		return false
	}
	defer platform.shutdown()

	window, window_err := platform.window_create("fsim", {1280, 720})
	if window_err != nil {
		return false
	}
	defer platform.window_destroy(window)

	if err := draw_loop(window); err != nil {
		log.error("Graphics error:", err)
		return false
	}
	return true
}

draw_loop :: proc(window: ^platform.Window) -> gpu.Error {
	device := gpu.device_create({
		app_name   = "fsim",
		required   = {.Compressed_Textures, .Sharp_Textures}, // the colors of the Earth, and the waves
		validation = ODIN_DEBUG,
	}) or_return
	defer gpu.device_destroy(device)
	log.info("Using", device.name)

	swapchain := gpu.swapchain_create(device, {
		window = gpu_window(window),
		size   = window.size,
		vsync  = true,
	}) or_return
	defer gpu.swapchain_destroy(swapchain)

	loader: Loader
	models: Models
	defer models_destroy(&models)
	models_create(&models, device, &loader) or_return
	editor := pack_editor_create()
	defer pack_editor_destroy(editor)

	scene := scene_create(device, swapchain.format, &models) or_return
	defer forests_destroy(&scene.forests)
	defer windsocks_destroy(&scene.windsocks)

	ground: Ground
	defer {
		gpu.device_wait_idle(device)
		ground_destroy(&ground)
	}
	ground_create(&ground, device, &loader) or_return
	windsocks_create(&scene.windsocks, device, &ground.airports) or_return
	loader_start(&loader)
	defer loader_stop(&loader)

	ui := debug_ui.create(device, swapchain.format) or_return
	defer {
		gpu.device_wait_idle(device)
		debug_ui.destroy(ui)
	}
	lines := debug_draw.create(device, swapchain.format, .D32_Float) or_return
	defer {
		gpu.device_wait_idle(device)
		debug_draw.destroy(lines)
	}
	force_view := Force_View{size = 8}
	weather_view := new(Weather_View)
	weather_view.spacing = 100
	defer free(weather_view)
	road_view: Road_View
	defer road_view_destroy(&road_view)
	building_view: Building_View
	defer building_view_destroy(&building_view)
	clock := clock_create()
	defer clock_destroy(&clock)

	plane_look := new(Plane_Mesh) // too large for the stack
	defer free(plane_look)
	wake := new(flight.Wake) // this too
	defer free(wake)
	propeller_angle: f64

	panels: bit_set[Panel] // that are open
	performance: Performance
	waited: f64 // how long the CPU did nothing in the last frame, because of the screen or the GPU

	controls := controls_create()
	defer input.destroy(controls)

	start, has_runway := runway_random(&ground.airports)
	if !has_runway { start = BARCELONA }
	log.info("Starting at", start.name)
	sim := simulation_create(flight.CESSNA_172, start)

	graphics := graphics_default()
	camera   := Camera{near = 0.1}
	chase_direction: [3]f64
	chase_look: [2]f64 // radians, right and up
	last_start: int
	free_camera := false
	title_age: f64
	last_tick := time.tick_now()

	for !window.should_close {
		defer free_all(context.temp_allocator)
		dt := time.duration_seconds(time.tick_lap_time(&last_tick))
		performance_measure(&performance, dt, waited, swapchain.timings[:])

		for event in platform.poll_events(window) {
			#partial switch e in event {
			case platform.Event_Resize:
				gpu.swapchain_resize(swapchain, e.size)
			}
		}
		binding := controls.listening.stage != .No // the next key is for that
		if platform.key_pressed(window, .Escape) {
			if !binding { break }
			input.listen_cancel(controls)
		}

		for key, panel in PANEL_KEYS {
			number := !debug_ui.wants_keyboard(ui) && platform.key_pressed(window, PANEL_NUMBERS[panel])
			if !binding && (number || platform.key_pressed(window, key)) { panels ~= {panel} }
		}

		pack_editor_update(editor, &models, &scene)

		_ = debug_ui.begin(ui, window)
		if .Flight      in panels { flight_panel(ui, &sim, &ground, &force_view) }
		if .World       in panels { world_panel(ui, &sim, &ground, weather_view, &road_view, &building_view, &clock) }
		if .Performance in panels { performance_panel(ui, performance) }
		if .Controls    in panels { controls_panel(ui, controls) }
		if .Graphics    in panels { graphics_panel(ui, &graphics) }
		if .Airports    in panels { airports_panel(ui, &sim, &ground.airports) }
		if .Models      in panels { models_panel(ui, &sim, &ground, &models, &scene.forests, editor) }
		debug_ui.end(ui)
		camera.fov_y = math.to_radians(graphics.field_of_view)
		typing := debug_ui.wants_keyboard(ui)

		// The keyboard flies either the camera or the plane, but a joystick always flies the plane.
		no_keys: bit_set[Action]
		if free_camera { no_keys = FLIGHT_ACTIONS }
		if typing      { no_keys = ~{} }
		input.update(controls, window, platform.poll_devices(), dt, no_keys)

		if input.pressed(controls, Action.Restart) { simulation_restart(&sim) }
		if input.pressed(controls, Action.Switch_Camera) {
			free_camera = !free_camera
			platform.mouse_set_captured(window, false)
		}

		if last_start == sim.starts { sim.controls = flight_controls(controls, sim.controls) }
		simulation_advance(&sim, &ground, dt)
		plane := simulation_blend(sim)

		jumped := last_start != sim.starts
		if jumped {
			// We jumped somewhere else, so go there too, and don't swing around from the old direction.
			last_start      = sim.starts
			wake^           = {}
			input.set_lever(controls, Action.Throttle, sim.controls.throttle)
			input.set_lever(controls, Action.Trim, (sim.controls.trim + 1) / 2)
			chase_direction = flight.nose(plane)
			camera_chase(&camera, &chase_direction, plane, chase_look, 0)
			free_camera     = free_camera && sim.stopped // nobody has to fly it, so keep looking around
		}

		if free_camera {
			// A click on the panel should not also grab the mouse.
			clicking_panel := !window.mouse_captured && debug_ui.wants_mouse(ui) && platform.mouse_down(window, .Right)
			if !typing && !clicking_panel {
				camera_fly(&camera, window, earth.height(camera.position) - ground_height(&ground, camera.position), dt)
			}
		} else {
			camera_turn(&chase_look, {input.value(controls, Action.Look_X), input.value(controls, Action.Look_Y)}, dt)
			if input.pressed(controls, Action.Look_Reset) { chase_look = 0 }
			camera_chase(&camera, &chase_direction, plane, chase_look, dt)
		}
		camera_stay_above(&camera, &ground, sea_state(sim.weather))
		if !free_camera { camera_aim(&camera, plane) }

		// With a joystick, the desktop thinks that nobody is there, and would lock. But when the plane stands still, that's fine.
		platform.window_keep_screen_on(window, !sim.stopped && linalg.length(sim.current.velocity) > 1)

		// Our only instruments, as there is no cockpit.
		title_age += dt
		if title_age > 0.1 {
			title_age = 0
			platform.window_set_title(window, instruments(&sim, &ground))
		}

		wait_start := time.tick_now()
		frame, drawable := gpu.frame_begin(swapchain) or_return
		waited = time.duration_seconds(time.tick_since(wait_start))
		if !drawable {
			time.sleep(10 * time.Millisecond) // minimized: don't use a whole CPU core for nothing
			continue
		}
		ground_update(&ground, camera, plane.position, graphics.terrain_detail)
		windsocks_update(&scene.windsocks, &sim, &ground, camera, dt)

		if !sim.stopped { propeller_angle = math.mod(propeller_angle + plane.propeller_speed * dt, math.TAU) }
		wheels := flight.wheel_contacts(plane, &sim.model, plane.surfaces, environment_at(&sim, plane, &ground))
		plane_mesh(plane_look, &sim.design, &sim.model, plane.surfaces, wheels, propeller_angle, plane.propeller_speed)
		here := earth.location(camera.position)
		scene_draw(&scene, &ground, frame, {
			hour              = clock_hour(&clock, math.to_degrees(here.latitude), math.to_degrees(here.longitude), sim.time),
			camera            = camera,
			plane             = plane_look,
			plane_position    = plane_origin(sim.model, plane),
			plane_orientation = plane.orientation,
			time              = sim.time,
			graphics          = graphics,
			models            = &models,
			model_version     = int(editor.version + 0.5),
			dt                = dt,
			jumped            = jumped,
			sea               = sea_state(sim.weather),
			snow              = &sim.snow,
			snow_shift        = sim.snow_warmer / weather.LAPSE,
			clouds            = {
				weather = sim.weather,
				place   = air_map_place(sim.air_map, earth.axes(sim.air_map.position), camera.position),
				planet  = nil if sim.weather_by_hand else &sim.planet,
			},
		}) or_return
		gpu.cmd_time(frame.cmd, "Lines")
		draw_forces(lines, force_view, &sim, &ground, plane)
		draw_weather(lines, weather_view, &sim, &ground, plane)
		draw_roads(lines, &road_view, &ground, camera.position)
		draw_building_outlines(lines, &building_view, &ground, camera.position)
		draw_air(lines, force_view, &sim, &ground, wake, plane, dt)
		debug_draw.draw(lines, frame, scene.screen_depth if scene.screen_depth != {} else scene.depth, camera_matrix(camera, aspect_ratio(frame.size)), camera.position)
		gpu.cmd_time(frame.cmd, "UI")
		debug_ui.draw(ui, frame)
		wait_start = time.tick_now()
		gpu.frame_end(swapchain, frame) or_return // some drivers wait for the screen in here
		waited += time.duration_seconds(time.tick_since(wait_start))
	}
	return nil
}

// Valid until the end of the frame.
instruments :: proc(sim: ^Simulation, ground: ^Ground) -> string {
	state := sim.current
	environment := environment_at(sim, state, ground)
	r := flight.readings(state, environment.air)
	stalled := is_stalled(flight.forces(state, &sim.model, state.surfaces, environment), r)
	return fmt.tprintf(
		"%s | airspeed %.0f m/s | altitude %.0f m | climb %+.1f m/s | throttle %.0f%% | angle of attack %.1f deg%s",
		sim.design.name, r.airspeed, earth.height(state.position), linalg.dot(state.velocity, earth.axes(state.position).up),
		sim.controls.throttle * 100, math.to_degrees(r.angle_of_attack), " | STALL" if stalled else "",
	)
}

// The one place where platform and gpu meet.
gpu_window :: proc(window: ^platform.Window) -> gpu.Native_Window {
	switch w in platform.native_window(window) {
	case platform.Wayland_Window: return gpu.Wayland_Window{w.display, w.surface}
	case platform.Xlib_Window:    return gpu.Xlib_Window{w.display, w.window}
	case platform.Win32_Window:   return gpu.Win32_Window{w.instance, w.window}
	}
	fmt.panicf("unsupported windowing system")
}
