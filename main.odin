package fsim

import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
@(require) import "core:mem" // only used in debug builds
import "core:time"
import "earth"
import "flight"
import "forge:debug_ui"
import "forge:gpu"
import "forge:platform"

FSIM_VERSION :: "0.1.0"

main :: proc() {
	context.logger = log.create_console_logger(.Debug when ODIN_DEBUG else .Info)
	defer log.destroy_console_logger(context.logger)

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
	device := gpu.device_create({app_name = "fsim", validation = ODIN_DEBUG}) or_return
	defer gpu.device_destroy(device)
	log.info("Using", device.name)

	swapchain := gpu.swapchain_create(device, {
		window = gpu_window(window),
		size   = window.size,
		vsync  = true,
	}) or_return
	defer gpu.swapchain_destroy(swapchain)

	scene := scene_create(device, swapchain.format) or_return

	ground: Ground
	defer {
		gpu.device_wait_idle(device)
		ground_destroy(&ground)
	}
	ground_create(&ground, device, swapchain.format) or_return

	ui := debug_ui.create(device, swapchain.format) or_return
	defer {
		gpu.device_wait_idle(device)
		debug_ui.destroy(ui)
	}
	show_flight_panel, show_world_panel, show_performance_panel: bool
	performance: Performance

	sim := simulation_create(flight.CESSNA_172, BARCELONA)

	camera := Camera{
		fov_y = math.to_radians(f64(60)),
		near  = 0.1,
	}
	chase_direction: [3]f64
	last_start: int
	free_camera := false
	title_age: f64
	last_tick := time.tick_now()

	for !window.should_close {
		defer free_all(context.temp_allocator)
		dt := time.duration_seconds(time.tick_lap_time(&last_tick))
		performance_measure(&performance, dt)

		for event in platform.poll_events(window) {
			#partial switch e in event {
			case platform.Event_Resize:
				gpu.swapchain_resize(swapchain, e.size)
			}
		}
		if platform.key_pressed(window, .Escape) { break }

		if platform.key_pressed(window, .F1) { show_flight_panel = !show_flight_panel }
		if platform.key_pressed(window, .F2) { show_world_panel  = !show_world_panel }
		if platform.key_pressed(window, .F3) { show_performance_panel = !show_performance_panel }

		_ = debug_ui.begin(ui, window)
		if show_flight_panel { flight_panel(ui, &sim, &ground) }
		if show_world_panel  { world_panel(ui, &sim, &ground) }
		if show_performance_panel { performance_panel(ui, performance) }
		debug_ui.end(ui)
		typing := debug_ui.wants_keyboard(ui)

		if !typing && platform.key_pressed(window, .R) { simulation_restart(&sim) }
		if !typing && platform.key_pressed(window, .C) {
			free_camera = !free_camera
			platform.mouse_set_captured(window, false)
		}

		// Only one gets the keyboard.
		if free_camera || typing || sim.stopped {
			controls_release(&sim.controls)
		} else {
			controls_from_keyboard(&sim.controls, window, dt)
		}
		simulation_advance(&sim, &ground, dt)
		plane := simulation_blend(sim)

		if last_start != sim.starts {
			// We jumped somewhere else, so go there too, and don't swing around from the old direction.
			last_start      = sim.starts
			chase_direction = linalg.quaternion256_mul_vector3(plane.orientation, [3]f64{0, 1, 0})
			camera_chase(&camera, &chase_direction, plane, 0)
			free_camera     = free_camera && sim.stopped // nobody has to fly it, so keep looking around
		}

		if free_camera {
			// A click on the panel should not also grab the mouse.
			clicking_panel := !window.mouse_captured && debug_ui.wants_mouse(ui) && platform.mouse_down(window, .Right)
			if !typing && !clicking_panel {
				camera_fly(&camera, window, earth.height(camera.position) - ground_height(&ground, camera.position), dt)
			}
		} else {
			camera_chase(&camera, &chase_direction, plane, dt)
		}
		camera_stay_above(&camera, &ground)

		// Our only instruments until we can draw text.
		title_age += dt
		if title_age > 0.1 {
			title_age = 0
			platform.window_set_title(window, instruments(sim))
		}

		frame, drawable := gpu.frame_begin(swapchain) or_return
		if !drawable {
			time.sleep(10 * time.Millisecond) // minimized: don't use a whole CPU core for nothing
			continue
		}
		ground_update(&ground, camera, plane.position)
		scene_draw(&scene, &ground, frame, camera, plane, sim.time) or_return
		debug_ui.draw(ui, frame)
		gpu.frame_end(swapchain, frame) or_return
	}
	return nil
}

// Valid until the end of the frame.
instruments :: proc(sim: Simulation) -> string {
	state := sim.current
	r := flight.readings(state, environment_at(state).air)
	stalled := abs(r.angle_of_attack) > sim.params.stall_angle
	return fmt.tprintf(
		"%s | speed %.0f m/s | altitude %.0f m | climb %+.1f m/s | throttle %.0f%% | angle of attack %.1f deg%s",
		sim.params.name, r.airspeed, earth.height(state.position), linalg.dot(state.velocity, earth.axes(state.position).up),
		sim.controls.throttle * 100, math.to_degrees(r.angle_of_attack), " | STALL" if stalled else "",
	)
}

// The one place where platform and gpu meet.
gpu_window :: proc(window: ^platform.Window) -> gpu.Native_Window {
	switch w in platform.native_window(window) {
	case platform.Wayland_Window: return gpu.Wayland_Window{w.display, w.surface}
	case platform.Xlib_Window:    return gpu.Xlib_Window{w.display, w.window}
	}
	fmt.panicf("unsupported windowing system")
}
