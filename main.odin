package truenorth

import "asset_manager"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
@(require) import "core:mem" // only used in debug builds
import "core:time"
import "earth"
import "electrical"
import "flight"
import "folders"
import "generator"
import "weather"
import "forge:debug_draw"
import "forge:debug_ui"
import "forge:gpu"
import "forge:input"
import "forge:platform"

TRUENORTH_VERSION :: "0.1.0"

Panel :: enum { Aircraft, World, Performance, Controls, Graphics, Airports, Models, Assets }

@(rodata)
PANEL_KEYS := [Panel]platform.Key{
	.Aircraft    = .F1,
	.World       = .F2,
	.Performance = .F3,
	.Controls    = .F4,
	.Graphics    = .F5,
	.Airports    = .F6,
	.Models      = .F7,
	.Assets      = .F8,
}

// Alternatives for keyboards that reserve some function keys.
@(rodata)
PANEL_NUMBERS := [Panel]platform.Key{
	.Aircraft    = .Num_1,
	.World       = .Num_2,
	.Performance = .Num_3,
	.Controls    = .Num_4,
	.Graphics    = .Num_5,
	.Airports    = .Num_6,
	.Models      = .Num_7,
	.Assets      = .Num_8,
}

// Set by the build for release bundles.
BUNDLE :: #config(BUNDLE, false)

// Windows bundles have no console, so the log is written to a file in the bundle.
@(private="file") LOG_TO_FILE :: BUNDLE && ODIN_OS == .Windows

@(private="file")
logger_create :: proc() -> log.Logger {
	level: log.Level = .Debug when ODIN_DEBUG else .Info
	when LOG_TO_FILE {
		folder, _ := os.get_executable_directory(context.temp_allocator)
		file, err := os.create(fmt.tprintf("%s/log.txt", folder))
		if err != nil { return log.nil_logger() } // for example without write permission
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

USAGE :: `Open source flight simulator.

	truenorth             Starts the simulator.
	truenorth terrain     Generates detailed terrain from online data sources.
	truenorth assets      Installs, updates and removes assets.

Run "truenorth terrain" without arguments for its usage, and "truenorth assets help" for that of the assets.
`

main :: proc() {
	// Commands are dispatched before any initialization of the game, and without the tracking allocator, which is slow.
	if len(os.args) > 1 {
		console_attach()
		ok: bool
		switch os.args[1] {
		case "terrain": ok = generator.command(os.args[2:])
		case "assets":  ok = asset_manager.command(os.args[2:])
		case "help", "--help", "-h":
			fmt.print(USAGE)
			ok = true
		case "version", "--version":
			fmt.println("TrueNorth", TRUENORTH_VERSION)
			ok = true
		case:
			fmt.eprintfln("Unknown command %q.\n\n%s", os.args[1], USAGE)
		}
		os.exit(0 if ok else 1)
	}

	context.logger = logger_create()
	defer logger_destroy(context.logger)

	// Report leaks and invalid frees in debug builds.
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

	log.info("TrueNorth", TRUENORTH_VERSION)
	if !run() {
		log.fatal("Fatal error, see the log above")
	}
}

run :: proc() -> (ok: bool) {
	if _, found := folders.data(); !found {
		log.warnf("%s: no assets are loaded. Install them with the Asset Manager (F8)", folders.data_problem())
	}

	if err := platform.init(); err != nil {
		return false
	}
	defer platform.shutdown()

	window, window_err := platform.window_create("TrueNorth", {1280, 720})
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
		app_name   = "TrueNorth",
		required   = {.Compressed_Textures, .Sharp_Textures}, // satellite colors and wave spectra
		validation = ODIN_DEBUG,
		power      = .Fast,
	}) or_return
	defer gpu.device_destroy(device)
	log.info("Using", device.name)

	swapchain := gpu.swapchain_create(device, {
		window = platform.native_window(window),
		size   = window.size,
		vsync  = !BENCH,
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
	ground.props = &models.props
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
	maker := new(Terrain_Generator)
	defer { terrain_generator_destroy(maker); free(maker) }
	manager: Asset_Manager
	defer asset_manager_destroy(&manager)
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

	wake := new(flight.Wake) // exceeds the stack
	defer free(wake)
	installed: Installed_Aircraft
	when !BENCH { installed_aircraft_select_default(&installed) }
	defer {
		gpu.device_wait_idle(device)
		installed_aircraft_destroy(&installed, device)
	}

	panels: bit_set[Panel] // visible panels
	performance: Performance
	waited: f64 // CPU idle time in the last frame, in vsync or on GPU fences

	controls := controls_create()
	defer input.destroy(controls)

	start, has_runway := runway_random(&ground.airports)
	if !has_runway { start = BARCELONA }
	log.info("Starting at", start.name)
	sim := simulation_create(start)

	graphics := graphics_default()
	camera   := Camera{near = NEAR_PLANE}
	head     := HEAD_AHEAD
	chase_direction: [3]f64
	chase_look: [2]f64 // radians, right and up
	last_start: int
	mode := Camera_Mode.Cockpit
	placing_camera := 0.0 // s, remaining time during which the free camera follows the ground below the start position, as coarse terrain can be much higher
	loading := 60.0 when !BENCH else 0.0 // s, the most that the window about it remains at the start, in case something never loads
	frames: int
	title_age: f64
	last_tick := time.tick_now()

	when BENCH { bench_create(device) or_return }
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
		binding := controls.listening.stage != .No // the next key press is captured for a binding
		if platform.key_pressed(window, .Escape) {
			if !binding { break }
			input.listen_cancel(controls)
		}

		for key, panel in PANEL_KEYS {
			number := !debug_ui.wants_keyboard(ui) && platform.key_pressed(window, PANEL_NUMBERS[panel])
			if !binding && (number || platform.key_pressed(window, key)) { panels ~= {panel} }
		}

		pack_editor_update(editor, &models, &scene)
		world := World{device, &sim, &scene, &ground, &models, &clock, &road_view, &building_view}
		asset_manager_update(&manager, world, editor, controls, installed.model) or_return
		if terrain_generator_update(maker) { world_reload_ground(world) or_return }

		installed_aircraft_update(&installed, .Aircraft in panels, device, &loader, &sim, controls)
		_ = debug_ui.begin(ui, window)
		if .Aircraft    in panels { aircraft_panel(ui, &sim, &ground, &force_view, &installed) }
		if .World       in panels { world_panel(ui, &sim, &ground, weather_view, &road_view, &building_view, &clock, maker) }
		if .Performance in panels { performance_panel(ui, performance) }
		if .Controls    in panels { controls_panel(ui, controls, installed.model) }
		if .Graphics    in panels { graphics_panel(ui, &graphics) }
		if .Airports    in panels { airports_panel(ui, &sim, &ground.airports) }
		if .Models      in panels { models_panel(ui, &sim, &ground, &models, &scene.forests, editor) }
		if .Assets      in panels { asset_manager_window(ui, &manager) }
		if loading > 0 {
			loading_window(ui, window)
			frames  += 1
			loading -= dt
			if frames > 10 && ground.loading == 0 && !aircraft_textures_loading(installed.model) { loading = 0 } // nothing is requested in the first frames
		}
		debug_ui.end(ui)
		camera.fov_y = math.to_radians(graphics.field_of_view)
		typing := debug_ui.wants_keyboard(ui)

		// The keyboard controls either the camera or the aircraft. Joysticks always control the aircraft.
		modes := bit_set[Camera_Mode]{.Free}
		if sim.has_aircraft { modes += {.Chase} }
		if installed.model != nil && installed.model.eyes != nil { modes += {.Cockpit} }
		if mode not_in modes { mode = .Free }
		last_mode := mode
		no_keys: bit_set[Action]
		if mode == .Free { no_keys = FLIGHT_ACTIONS }
		if typing      { no_keys = ~{} }
		input.update(controls, window, platform.poll_devices(), dt, no_keys, no_extra_keys = typing)
		if installed.model != nil { aircraft_controls_update(installed.model, controls, dt) }

		if input.pressed(controls, Action.Restart) { simulation_restart(&sim) }
		if input.pressed(controls, Action.Switch_Camera) {
			mode = Camera_Mode((int(mode) + 1) % len(Camera_Mode))
			for (mode not_in modes) { mode = Camera_Mode((int(mode) + 1) % len(Camera_Mode)) }
			platform.mouse_set_captured(window, false)
		}

		if last_start == sim.starts { sim.controls = flight_controls(controls, sim.controls, installed.model) }
		simulation_advance(&sim, &ground, world_time(&ground, dt) when !BENCH else 0)
		plane := simulation_blend(sim)

		jumped := last_start != sim.starts
		if jumped {
			// After a teleport, reset the camera instead of interpolating from the previous direction.
			last_start      = sim.starts
			wake^           = {}
			if installed.model != nil { electrical.state_reset(installed.model.circuit, &installed.model.power) }
			input.set_lever(controls, Action.Throttle, sim.controls.throttle)
			input.set_lever(controls, Action.Trim, (sim.controls.trim + 1) / 2)
			if sim.has_aircraft {
				chase_direction = flight.nose(plane)
				camera_chase(&camera, &chase_direction, plane, chase_look, 0)
				if mode == .Free && !sim.stopped { mode = .Chase } // the free camera only persists while the aircraft is frozen
			} else {
				placing_camera = MOST_WAITING
			}
		}

		if placing_camera > 0 {
			camera_place(&camera, &ground, sim.start, installed.model != nil)
			placing_camera -= dt
			if placing_camera < MOST_WAITING - 1 && ground.loading == 0 { placing_camera = 0 } // requests are only issued after the first traversal
		}
		// Clicks on a panel must not capture the mouse, nor its scrolling zoom.
		on_panel       := !window.mouse_captured && debug_ui.wants_mouse(ui)
		clicking_panel := on_panel && platform.mouse_down(window, .Right)
		looking        := [2]f64{input.value(controls, Action.Look_X), input.value(controls, Action.Look_Y)}
		camera.roll     = 0
		cursor         := platform.Cursor.Arrow
		if installed.model != nil && !platform.mouse_down(window, .Left) { installed.model.held = -1 }
		switch mode {
		case .Free:
			before := camera
			if !typing && !clicking_panel {
				camera_fly(&camera, window, earth.height(camera.position) - ground_height(&ground, camera.position), dt)
			}
			if camera != before { placing_camera = 0 }
		case .Cockpit:
			placing_camera = 0
			camera_turn(&head.look, looking, dt)
			if input.pressed(controls, Action.Look_Reset) { head = HEAD_AHEAD }
			if !on_panel { head_move(&head, camera, window) }
			pose := plane_pose(&sim, &ground, installed.model, plane)
			camera_cockpit(&camera, pose, installed.model.eyes.?, &head, dt)
			if !on_panel && !window.mouse_captured && window.size.y > 0 {
				at  := window.mouse_position * window.pixel_scale / linalg.array_cast(window.size, f64) * {2, -2} + {-1, 1}
				ray := camera_ray(camera, aspect_ratio(window.size), at)
				if found, ok := aircraft_control_at(installed.model, pose, camera.position, ray); ok {
					cursor = found.cursor
					if platform.mouse_pressed(window, .Left) { aircraft_control_click(installed.model, found) }
				}
			}
		case .Chase:
			camera_turn(&chase_look, looking, dt)
			if input.pressed(controls, Action.Look_Reset) { chase_look = 0 }
			camera_chase(&camera, &chase_direction, plane, chase_look, dt)
		}
		platform.cursor_set(window, cursor)
		if mode != .Cockpit { camera_stay_above(&camera, &ground, sea_state(sim.weather)) }
		if mode == .Chase { camera_aim(&camera, plane) }
		if mode != last_mode { jumped = true } // for the antialiasing and the exposure
		simulation_follow_camera(&sim, camera)
		when BENCH {
			more: bool
			jumped, more = bench_begin(&sim, &ground, &camera, dt - waited, swapchain.timings[:])
			if !more { break }
			dt = 1.0 / 30
		}

		// Joystick input doesn't reset the idle timer of the desktop. Inhibit the screen lock, except when the aircraft is stationary.
		platform.window_keep_screen_on(window, !sim.stopped && linalg.length(sim.current.velocity) > 1)

		// Minimal instruments in the window title, until there is a cockpit.
		title_age += dt
		if title_age > 0.1 {
			title_age = 0
			platform.window_set_title(window, instruments(&sim, &ground))
		}

		wait_start := time.tick_now()
		frame, drawable := gpu.frame_begin(swapchain) or_return
		waited = time.duration_seconds(time.tick_since(wait_start))
		if !drawable {
			time.sleep(10 * time.Millisecond) // minimized: avoid busy waiting
			continue
		}
		ground_update(&ground, camera, plane.position, graphics.terrain_detail)
		windsocks_update(&scene.windsocks, &sim, &ground, camera, dt)

		if installed.model != nil {
			installed.model.motion = plane
			surfaces := &installed.model.motion.surfaces
			surfaces.roll += sim.model.roll_tab
			surfaces.yaw  += sim.model.yaw_tab
			installed.model.instruments = instruments_at(&sim, plane)
		}

		here := earth.location(camera.position)
		scene_draw(&scene, &ground, frame, {
			hour              = clock_hour(&clock, math.to_degrees(here.latitude), math.to_degrees(here.longitude), sim.time),
			camera            = camera,
			plane             = installed.model,
			plane_pose        = plane_pose(&sim, &ground, installed.model, plane),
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
		if sim.has_aircraft {
			draw_forces(lines, force_view, &sim, &ground, plane)
			draw_design(lines, force_view, &sim, plane)
		}
		draw_weather(lines, weather_view, &sim, &ground, plane)
		draw_roads(lines, &road_view, &ground, camera.position)
		draw_building_outlines(lines, &building_view, &ground, camera.position)
		if sim.has_aircraft { draw_air(lines, force_view, &sim, &ground, wake, plane, dt) }
		debug_draw.draw(lines, frame, scene.screen_depth if scene.screen_depth != {} else scene.depth, camera_matrix(camera, aspect_ratio(frame.size)), camera.position)
		gpu.cmd_time(frame.cmd, "UI")
		debug_ui.draw(ui, frame)
		wait_start = time.tick_now()
		gpu.frame_end(swapchain, frame) or_return // some drivers block on vsync here
		waited += time.duration_seconds(time.tick_since(wait_start))
	}
	return nil
}

// Of the axes in which the aircraft was designed. The simulation integrates the center of mass.
plane_pose :: proc(sim: ^Simulation, ground: ^Ground, model: ^Aircraft_Model, plane: flight.State) -> Pose {
	if sim.has_aircraft { return {plane.orientation, plane.position - flight.to_world(plane, sim.model.center)} }
	return aircraft_parked(model, ground, sim.start) if model != nil else {rotation = 1}
}

// Valid until the end of the frame.
instruments :: proc(sim: ^Simulation, ground: ^Ground) -> string {
	if !sim.has_aircraft { return fmt.tprintf("TrueNorth | no aircraft | altitude %.0f m", earth.height(sim.current.position)) }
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

