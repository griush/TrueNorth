package fsim

import "core:math"
import "core:math/linalg"
import "earth"
import "forge:gpu"
import "weather"

/*
Windsocks show pilots the wind on the ground: where it goes, and how fast. The faster it is, the more of the cloth lifts, and from 15 knots on
all of it is straight. There is no model, as it has to bend: shaders/windsock.slang makes the triangles from the wind that our weather has there.
*/
Windsock_Renderer :: struct {
	device:          ^gpu.Device,
	pipeline:        gpu.Pipeline,
	shadow_pipeline: gpu.Pipeline,
	list:            []Windsock,
	near:            [dynamic]int, // to draw in this frame
}

Windsock :: struct {
	position: [3]f64, // of the ground below it
	up:       [3]f64,
	wind:     [3]f64, // m/s, as the cloth feels it: it needs a moment to follow a gust
	phase:    f64,    // radians, of the waves in the cloth
	known:    bool,   // has a wind
	lit:      bool,   // at night
}

WINDSOCK_DISTANCE :: 4000.0 // m. There it is 1 pixel high.
WINDSOCK_VERTICES :: 6 * (28 * 20 + 2 * 20 * 6 + 12 * 4) // as in the shader

// Must match shaders/windsock.slang.
Windsock_Constants :: struct {
	frame:  gpu.Address,
	base:   [3]f32, // relative to the camera
	up:     [3]f32,
	along:  [3]f32, // where the wind goes
	lift:   f32,    // the speed of the wind compared to 15 knots
	phase:  f32,
	shadow: u32,
	lit:    b32,
}

windsocks_create :: proc(w: ^Windsock_Renderer, device: ^gpu.Device, a: ^Airports) -> gpu.Error {
	w.device = device
	desc := gpu.Pipeline_Desc{
		shader        = #load("build/shaders/windsock.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
	}
	w.pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry, desc.fragment_entry, desc.color_formats = "shadow_vertex", "shadow_fragment", {}
	w.shadow_pipeline = gpu.pipeline_create(device, desc) or_return

	list: [dynamic]Windsock
	for airport in a.list {
		for at in airport.windsocks {
			position := earth.position(at)
			append(&list, Windsock{position = position, up = earth.axes(position).up, phase = f64(len(list)) * 2.4, lit = airport_is_lit(airport)})
		}
	}
	w.list = list[:]
	return nil
}

windsocks_destroy :: proc(w: ^Windsock_Renderer) {
	delete(w.list)
	delete(w.near)
}

// Before `scene_draw`. Only the closest ones ask our weather for their wind, as nobody sees the others.
windsocks_update :: proc(w: ^Windsock_Renderer, sim: ^Simulation, ground: ^Ground, camera: Camera, dt: f64) {
	HEIGHT :: 6.0 // m
	clear(&w.near)
	for &sock, i in w.list {
		if linalg.distance(sock.position, camera.position) > WINDSOCK_DISTANCE { sock.known = false; continue }
		height, ok := ground_height(ground, sock.position)
		if !ok { continue }
		sock.position += sock.up * (height - earth.height(sock.position)) // the terrain changes when more detail arrives
		append(&w.near, i)

		at   := sock.position + sock.up * HEIGHT
		air  := weather.air_at(sim.weather, surroundings_at(sim, ground, at))
		wind := air_to_world(air, earth.axes(at)).velocity
		wind -= sock.up * linalg.dot(wind, sock.up)
		if !sock.known { sock.wind, sock.known = wind, true }
		FOLLOW :: 0.7 // s
		sock.wind  = math.lerp(sock.wind, wind, 1 - math.exp(-dt / FOLLOW))
		sock.phase = math.mod(sock.phase + dt * (1.5 + 1.6 * linalg.length(sock.wind)), 1000 * math.TAU)
	}
}

@(private="file")
windsock_constants :: proc(sock: Windsock, frame: gpu.Address, camera: Camera) -> Windsock_Constants {
	FULL  :: 15 * 0.514444 // m/s
	speed := linalg.length(sock.wind)
	along := sock.wind / speed if speed > 0.01 else earth.axes(sock.position).north
	return {
		frame = frame,
		base  = vec3_f32(sock.position - camera.position),
		up    = vec3_f32(sock.up),
		along = vec3_f32(along),
		lift  = f32(speed / FULL),
		phase = f32(sock.phase),
		lit   = b32(sock.lit),
	}
}

windsocks_draw :: proc(w: ^Windsock_Renderer, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	if len(w.near) == 0 { return }
	gpu.cmd_set_pipeline(cmd, w.pipeline)
	planes := view_planes(camera, aspect)
	for i in w.near {
		if !visible(Sphere{w.list[i].position + w.list[i].up * 3, 8}, camera.position, planes) { continue }
		constants := windsock_constants(w.list[i], frame, camera)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, WINDSOCK_VERTICES)
	}
}

// To one of the maps of near_shadows.odin.
windsocks_draw_shadow :: proc(w: ^Windsock_Renderer, s: ^Near_Shadow_Maps, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, index: int) {
	set := false
	for i in w.near {
		if !near_shadows_reach(s, index, Sphere{w.list[i].position, 10}) { continue }
		if !set { gpu.cmd_set_pipeline(cmd, w.shadow_pipeline); set = true }
		constants := windsock_constants(w.list[i], frame, camera)
		constants.shadow = u32(index)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, WINDSOCK_VERTICES)
	}
}
