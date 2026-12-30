package truenorth

import "astronomy"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:time"
import "earth"
import "forge:gpu"
import "weather"

/*
Rendering benchmark, only compiled with -define:BENCH=true. For each viewpoint, waits until the terrain is loaded, averages the GPU time per pass and the CPU
time, and writes a capture. Time and weather are fixed, so captures are comparable between builds.

	TRUENORTH_BENCH       output directory
	TRUENORTH_BENCH_ONLY  optional comma-separated subset of the viewpoints
*/
BENCH :: #config(BENCH, false)

Bench_View :: struct {
	name:                 string,
	latitude, longitude:  f64,
	above:                f64, // m AGL
	heading, pitch, hour: f64, // degrees, and local solar time
}

@(rodata)
BENCH_VIEWS := []Bench_View{
	{"bcn_street", 41.3917, 2.1649, 45, 315, -8, 11},
	{"bcn_air", 41.375, 2.13, 700, 45, -15, 15},
	{"nyc", 40.7005, -74.0190, 350, 30, -12, 10},
	{"nyc_night", 40.7005, -74.0190, 350, 30, -12, 23},
	{"inn_forest", 47.2470, 11.3300, 60, 200, -5, 13},
	{"inn_town", 47.2620, 11.3950, 40, 90, -10, 14},
	{"lebl", 41.2890, 2.0680, 25, 60, -10, 12},
	{"high", 41.35, 2.1, 9000, 20, -25, 12},
	{"bcn_1000", 41.36, 2.1, 1000, 40, -15, 11},
	{"bcn_3000", 41.33, 2.05, 3000, 40, -15, 10},
	{"alps", 47.30, 11.36, 3000, 180, -12, 10},
}

Bench :: struct {
	folder:  string,
	only:    string,
	view:    int,
	frame:   int, // since the start of the view
	settled: int, // frame at which everything was loaded, or 0
	started, measuring: time.Tick,
	cpu:     f64,
	parts:   [dynamic]gpu.Timing,
	buffer:  gpu.Buffer,
	image:   gpu.Texture,
	size:    [2]int,
	pipeline: gpu.Pipeline,
	loads:   i64, // ns, atomic: total time in ground_load
}
bench: Bench

BENCH_SETTLE  :: 50
BENCH_MEASURE :: 60

bench_create :: proc(device: ^gpu.Device) -> (err: gpu.Error) {
	when BENCH {
		bench.folder = os.get_env("TRUENORTH_BENCH", context.allocator)
		bench.only   = os.get_env("TRUENORTH_BENCH_ONLY", context.allocator)
		bench.pipeline = gpu.compute_pipeline_create(device, #load("build/shaders/bench_capture.spv", []u32), "capture_main") or_return
		bench.view = -1
		bench_next()
	}
	return
}

@(private="file")
bench_next :: proc() {
	for {
		bench.view += 1
		if bench.view >= len(BENCH_VIEWS) || bench.only == "" { break }
		found := false
		for name in strings.split(bench.only, ",", context.temp_allocator) { found ||= name == BENCH_VIEWS[bench.view].name }
		if found { break }
	}
	bench.frame, bench.settled, bench.cpu = 0, 0, 0
	bench.loads = 0
	bench.started = time.tick_now()
	clear(&bench.parts)
}

// Overrides the state of the simulation and the camera. Returns whether the camera jumped, and false for `more` at the end.
bench_begin :: proc(sim: ^Simulation, ground: ^Ground, camera: ^Camera, cpu: f64, timings: []gpu.Timing) -> (jumped, more: bool) {
	if bench.view >= len(BENCH_VIEWS) { return false, false }
	v := BENCH_VIEWS[bench.view]
	jumped = bench.frame == 0
	sim.stopped, sim.time_speed = true, 0
	sim.weather, sim.weather_by_hand = weather.NORMAL, true
	JUNE :: 1782000000 / SECONDS_PER_DAY * SECONDS_PER_DAY // 2026-06-21
	sim.time = astronomy.Time(f64(JUNE) + (v.hour - v.longitude / 15) * 3600)
	place := earth.location_degrees(v.latitude, v.longitude, 0)
	at    := earth.position(place)
	place.height = max(ground_height(ground, at), 0) + v.above
	camera.position = earth.position(place)
	camera.heading, camera.pitch = math.to_radians(v.heading), math.to_radians(v.pitch)
	// The cloud field depends on the planar position, and the aircraft must not obstruct the view.
	sim.air_map = {position = camera.position}
	behind := camera.position - camera_axes(camera^).forward * 300
	sim.current.position, sim.previous.position = behind, behind
	if bench.settled > 0 && bench.frame > bench.settled + BENCH_SETTLE {
		bench.cpu += cpu
		outer: for t in timings {
			for &g in bench.parts { if g.name == t.name { g.seconds += t.seconds; continue outer } }
			append(&bench.parts, t)
		}
	}
	return jumped, true
}

// Call at the end of the frame. `draw` renders the final image to `target`.
bench_end :: proc(p: ^Picture, frame: gpu.Frame, ground: ^Ground, image: gpu.Texture, size: [2]int, format: gpu.Format, g: Graphics) -> gpu.Error {
	v := BENCH_VIEWS[bench.view]
	bench.frame += 1
	if bench.settled == 0 && bench.frame > 60 && ground.loading == 0 {
		bench.settled = bench.frame
		fmt.printfln("%s: loaded in %.2f s, %.2f s of loader threads", v.name, time.duration_seconds(time.tick_since(bench.started)), f64(bench.loads) / 1e9)
	}
	if bench.settled == 0 { return nil }
	if bench.frame == bench.settled + BENCH_SETTLE { bench.measuring = time.tick_now() }
	last := bench.settled + BENCH_SETTLE + BENCH_MEASURE
	if bench.frame == last {
		if bench.size != frame.size {
			bench.size   = frame.size
			bench.buffer = gpu.buffer_create(p.device, size.x * size.y * 4) or_return
			bench.image  = gpu.texture_create(p.device, {size = frame.size, format = format}) or_return
		}
		screen := frame
		screen.target = bench.image
		picture_draw(p, screen, image, size, g, 0, false)
		Capture :: struct { pixels: gpu.Address, image, width: u32 }
		constants := Capture{gpu.buffer_address(p.device, bench.buffer), gpu.texture_index(p.device, bench.image), u32(frame.size.x)}
		gpu.cmd_set_pipeline(frame.cmd, bench.pipeline)
		gpu.cmd_push_constants(frame.cmd, &constants)
		gpu.cmd_dispatch(frame.cmd, {(frame.size.x + 7) / 8, (frame.size.y + 7) / 8, 1})
	}
	if bench.frame == last + 4 { // no longer in flight
		pixels := gpu.buffer_bytes(p.device, bench.buffer)
		_ = os.write_entire_file(fmt.tprintf("%s/%s_%d.rgbx", bench.folder, v.name, bench.size.x), pixels) // mapped memory is slow to read per pixel
		count := f64(bench.frame - bench.settled - BENCH_SETTLE - 1)
		total := 0.0
		for t in bench.parts { total += t.seconds }
		fmt.printf("%s: frame %.2f ms", v.name, time.duration_seconds(time.tick_since(bench.measuring)) / count * 1000)
		fmt.printf(" %dx%d cpu %.2f ms, gpu %.2f ms:", bench.size.x, bench.size.y, bench.cpu / count * 1000, total / count * 1000)
		for t in bench.parts { fmt.printf(" %s=%.2f", t.name, t.seconds / count * 1000) }
		fmt.println()
		bench_next()
	}
	return nil
}
