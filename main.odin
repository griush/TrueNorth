package fsim

import "core:fmt"
import "core:log"
import "core:math"
@(require) import "core:mem" // only used in debug builds
import "core:slice"
import "core:time"
import "forge:gpu"
import "forge:platform"

FSIM_VERSION :: "0.1.0"

BACKGROUND :: [4]f32{0.01, 0.02, 0.04, 1}

// Must match the structs with the same names in shaders/triangle.slang.
Vertex :: struct {
	position: [2]f32,
	color:    [3]f32,
}

Triangle_Constants :: struct {
	vertices: gpu.Address,
	offset:   [2]f32,
	scale:    [2]f32,
}

TRIANGLE := [?]Vertex{
	{{ 0.0,  0.5}, {1, 0, 0}},
	{{-0.5, -0.5}, {0, 1, 0}},
	{{ 0.5, -0.5}, {0, 0, 1}},
}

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

	// Compiled from shaders/triangle.slang by build.sh, and embedded in the executable.
	pipeline := gpu.pipeline_create(device, {
		shader         = #load("build/shaders/triangle.spv", []u32),
		vertex_entry   = "vertex_main",
		fragment_entry = "fragment_main",
		color_formats  = {swapchain.format},
	}) or_return

	vertices := gpu.buffer_create(device, size_of(TRIANGLE)) or_return
	copy(gpu.buffer_bytes(device, vertices), slice.to_bytes(TRIANGLE[:]))

	offset: [2]f32
	zoom: f32 = 1
	last_tick := time.tick_now()

	for !window.should_close {
		defer free_all(context.temp_allocator)
		dt := f32(time.duration_seconds(time.tick_lap_time(&last_tick)))

		for event in platform.poll_events(window) {
			#partial switch e in event {
			case platform.Event_Resize:
				gpu.swapchain_resize(swapchain, e.size)
			case platform.Event_Key, platform.Event_Mouse_Button:
				log.debug(e)
			}
		}

		if platform.key_pressed(window, .Escape) { break }
		if platform.key_pressed(window, .R)      { offset, zoom = 0, 1 }
		if platform.key_down(window, .Left)      { offset.x -= dt }
		if platform.key_down(window, .Right)     { offset.x += dt }
		if platform.key_down(window, .Down)      { offset.y -= dt }
		if platform.key_down(window, .Up)        { offset.y += dt }
		zoom = clamp(zoom * math.pow(1.1, f32(window.scroll_delta.y)), 0.1, 10)

		frame, drawable := gpu.frame_begin(swapchain) or_return
		if !drawable {
			time.sleep(10 * time.Millisecond) // minimized: don't use a whole CPU core for nothing
			continue
		}

		// The screen is 2 units wide and 2 high whatever its shape, so compensate for that.
		aspect := f32(frame.size.x) / f32(frame.size.y)
		constants := Triangle_Constants{
			vertices = gpu.buffer_address(device, vertices),
			offset   = offset,
			scale    = {zoom / aspect, zoom},
		}

		gpu.cmd_begin_rendering(frame.cmd, frame.size, {{texture = frame.target, clear_color = BACKGROUND}})
		gpu.cmd_set_pipeline(frame.cmd, pipeline)
		gpu.cmd_push_constants(frame.cmd, &constants)
		gpu.cmd_draw(frame.cmd, len(TRIANGLE))
		gpu.cmd_end_rendering(frame.cmd)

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
