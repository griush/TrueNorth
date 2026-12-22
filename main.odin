package fsim

import "core:fmt"
import "core:log"
import "core:math"
@(require) import "core:mem" // only used in debug builds
import "core:time"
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

	camera := Camera{
		position = SCENE_CENTER + {0, 0, 2},
		fov_y    = math.to_radians(f64(60)),
		near     = 0.1,
	}
	last_tick := time.tick_now()

	for !window.should_close {
		defer free_all(context.temp_allocator)
		dt := time.duration_seconds(time.tick_lap_time(&last_tick))

		for event in platform.poll_events(window) {
			#partial switch e in event {
			case platform.Event_Resize:
				gpu.swapchain_resize(swapchain, e.size)
			}
		}
		if platform.key_pressed(window, .Escape) { break }
		camera_fly(&camera, window, dt)

		frame, drawable := gpu.frame_begin(swapchain) or_return
		if !drawable {
			time.sleep(10 * time.Millisecond) // minimized: don't use a whole CPU core for nothing
			continue
		}
		scene_draw(&scene, frame, camera) or_return
		gpu.frame_end(swapchain, frame) or_return
	}
	return nil
}

// The one place where platform and gpu meet.
gpu_window :: proc(window: ^platform.Window) -> gpu.Native_Window {
	switch w in platform.native_window(window) {
	case platform.Wayland_Window: return gpu.Wayland_Window{w.display, w.surface}
	case platform.Xlib_Window:    return gpu.Xlib_Window{w.display, w.window}
	}
	fmt.panicf("unsupported windowing system")
}
