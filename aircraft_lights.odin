package truenorth

import "aircraft"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "forge:gpu"

/*
Lights on the outside of the aircraft, which shine while their electrical load has power. They are sprites like those of the airports.
Those with a beam also light what is in front of them, see lights.odin.
*/
Aircraft_Light :: struct {
	position: [3]f64, // in the axes of the aircraft
	candela:  [3]f32,
	sector:   [2]f32, // middle and half width, radians clockwise from the nose
	load:     int,    // in `Aircraft_Model.circuit`
	flash:    aircraft.Flash,
	beam:     bool,   // instead of the sector
	forward:  [3]f64, // of the beam, in the axes of the aircraft
	right:    [3]f64,
	spread:   [2]f32, // see `Beam`
}

// Must match shaders/aircraft_light.slang.
@(private="file")
Aircraft_Light_Constants :: struct {
	frame:    gpu.Address,
	sector:   [2]f32,
	rotation: [4]f32,
	position: [3]f32,
	beam:     b32,
	candela:  [3]f32,
	forward:  [3]f32,
	right:    [3]f32,
	spread:   [2]f32,
}

// Linear, of the light behind the filters.
@(private="file", rodata)
LIGHT_COLORS := [aircraft.Light_Color][3]f32{
	.Red   = {1, 0.03, 0.015},
	.Green = {0.03, 0.8, 0.3},
	.White = {1, 0.95, 0.9},
}

aircraft_lights_pipeline :: proc(device: ^gpu.Device) -> (gpu.Pipeline, gpu.Error) {
	return gpu.pipeline_create(device, {
		shader        = #load("build/shaders/aircraft_light.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		blend         = .Add,
	})
}

// Connects them to the loads of the model. `file` is that of the exterior, for errors, which are allocated with the temporary allocator.
aircraft_lights_connect :: proc(model: ^Aircraft_Model, file: string, lights: []aircraft.Light) -> (error: string) {
	for light, i in lights {
		to := &model.lights[i]
		color := LIGHT_COLORS[light.color]
		to^ = {
			position = light.position,
			candela  = color * f32(light.candela) / linalg.dot(color, [3]f32{0.2126, 0.7152, 0.0722}), // of the filtered light, so colors are equally bright
			sector   = {f32(light.sector[0] + light.sector[1]) / 2, f32(light.sector[1] - light.sector[0]) / 2},
			load     = -1,
			flash    = light.flash,
		}
		if beam, ok := light.beam.?; ok {
			to.beam    = true
			to.spread  = {f32(math.tan(beam.width / 2)), f32(math.tan(beam.height / 2))}
			to.right   = {math.cos(beam.right), -math.sin(beam.right), 0}
			to.forward = {math.sin(beam.right) * math.cos(beam.down), math.cos(beam.right) * math.cos(beam.down), -math.sin(beam.down)}
		}
		for load, l in model.circuit.loads { if load.name == light.load { to.load = l } }
		if to.load < 0 { return fmt.tprintf("%s: lights.%s.load is %s, but the electrical file has no load with this name", file, light.name, light.load) }
	}
	return ""
}

// Whether it has power, and isn't between flashes. All of them flash together. `seconds` is any time.
@(private="file")
light_shines :: proc(model: ^Aircraft_Model, light: Aircraft_Light, seconds: f64) -> bool {
	if model.power.loads[light.load].volts == 0 { return false }
	if light.flash.rate == 0 { return true }
	period := 60 / light.flash.rate
	return math.mod(seconds, period) < light.flash.duration
}

// What its landing and taxi lights illuminate. `model` can be nil, and `at` is its camera-relative pose. Allocated with the temporary allocator.
aircraft_beams :: proc(model: ^Aircraft_Model, at: Pose, seconds: f64) -> []Beam {
	if model == nil { return nil }
	beams := make([dynamic]Beam, context.temp_allocator)
	for light in model.lights {
		if !light.beam || !light_shines(model, light, seconds) { continue }
		append(&beams, Beam{
			position = vec3_f32(at.position + linalg.mul(at.rotation, light.position)),
			forward  = vec3_f32(linalg.mul(at.rotation, light.forward)),
			right    = vec3_f32(linalg.mul(at.rotation, light.right)),
			spread   = light.spread,
			candela  = light.candela,
		})
	}
	return beams[:]
}

// Call with the other lights, after opaque geometry. `at` is the camera-relative pose of the aircraft.
aircraft_lights_draw :: proc(model: ^Aircraft_Model, pipeline: gpu.Pipeline, cmd: ^gpu.Command_Buffer, frame: gpu.Address, at: Pose, seconds: f64) {
	gpu.cmd_set_pipeline(cmd, pipeline)
	for light in model.lights {
		if !light_shines(model, light, seconds) { continue }
		constants := Aircraft_Light_Constants{
			frame    = frame,
			sector   = light.sector,
			rotation = quaternion_f32(at.rotation),
			position = vec3_f32(at.position + linalg.mul(at.rotation, light.position)),
			beam     = b32(light.beam),
			candela  = light.candela,
			forward  = vec3_f32(linalg.mul(at.rotation, light.forward)),
			right    = vec3_f32(linalg.mul(at.rotation, light.right)),
			spread   = light.spread,
		}
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, 6)
	}
}
