package truenorth

import "aircraft"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import "earth"
import "electrical"
import "flight"
import "forge:gpu"
import "gltf"
import "pack"

/*
Exterior and interior of the selected aircraft, from their .glb. Vertices and shader are those of the models in packs, but each object is a part with its own
pose, in the axes of the aircraft: x is right, y forward and z up.
*/
Aircraft_Model :: struct {
	id, variant:       string,
	parts:             []Aircraft_Part, // parents precede their children
	vertices, indices: gpu.Buffer, // of all parts
	radius:            f32, // m, around the origin
	lowest:            f64, // m, relative to the origin
	design:            flight.Design, // for the physics
	has_design:        bool, // otherwise it is only parked
	controls:          aircraft.Controls,
	values, targets:   []f64, // of these controls and then the built-in ones: where they are, and where they move to
	held:              int, // the button or selector that the mouse holds, or -1
	flaps_steps:       int, // that the mouse moved the flaps lever, until `flight_controls`
	parking_clicked:   bool, // the lever of the parking brake, until `flight_controls`
	instruments:       [aircraft.Instrument]f64, // what they show, in the units of their dials. Set it before drawing.
	circuit:           electrical.Circuit,
	power:             electrical.State, // of that circuit
	powers:            aircraft.Powers, // its loads that others depend on
	lights:            []Aircraft_Light,
	motion:            flight.State, // of the moving parts: surfaces, wheels and propeller. Set it before drawing.
	eyes:              Maybe([3]f64), // of the pilot, if it has an interior
	textures:          []Aircraft_Texture,
	materials:         [][Aircraft_Texture_Kind]int, // indices of their textures, or -1
	loader:            ^Loader, // that loads the textures
	arena:             virtual.Arena,
}

Aircraft_Part :: struct {
	name:            string,
	parent:          int, // or -1
	rotation:        quaternion256, // relative to the parent
	translation:     [3]f64,
	low, size:       [3]f32, // bounding box, for the quantized vertices
	uv_low, uv_size: [2]f32,
	ranges:          []Aircraft_Range,
	solid:           [][3]f32, // corners of its opaque triangles, to click on them. Only of the interior.
	with:            aircraft.Moves_With,
	surface:         flight.Control_Surface, // that moves it
	side:            f64,    // of that, see `aircraft.Moving_Part`
	wheel:           int,    // in the physics model
	control:         int,    // in `Aircraft_Model.values`
	instrument:      aircraft.Instrument,
	dial:            aircraft.Dial,
	angle:           f64,    // radians, with the control at 1
	slide:           f64,    // m, the same
	axis:            [3]f64, // hinge
	blurred:         bool,   // when it turns fast
	lamp:            Maybe(aircraft.Lamp), // it shines while `lamp_load` has power
	lamp_load:       int,
}

// Triangles with a common material.
Aircraft_Range :: struct {
	first, count: int, // in the index buffer
	tint:         [4]u8, // sRGB, and the opacity of glass
	orm:          [4]u8,
	glass:        bool,
	material:     int, // in `Aircraft_Model.materials`
}

// One of its .glb files, while loading.
Aircraft_File :: struct {
	file:   string, // the .lua file, for errors
	name:   string, // of the .glb, for errors
	path:   string,
	moving: []aircraft.Moving_Part,
	scene:  gltf.Scene,
}

// `error` is for the author of the aircraft, and allocated with the temporary allocator. Free the model with `aircraft_model_destroy`, unless this fails.
aircraft_model_load :: proc(device: ^gpu.Device, loader: ^Loader, plane: aircraft.Aircraft, variant: aircraft.Variant) -> (model: ^Aircraft_Model, error: string) {
	started := time.tick_now()
	file := variant.files[.Exterior]
	if file == "" { return nil, "It has no exterior" }
	exterior: aircraft.Exterior
	exterior, error = aircraft.exterior_read(plane.folder, file, context.temp_allocator)
	if error != "" { return }
	interior: aircraft.Interior
	inside := variant.files[.Interior]
	if inside != "" {
		interior, error = aircraft.interior_read(plane.folder, inside, context.temp_allocator)
		if error != "" { return }
	}

	work: virtual.Arena
	defer virtual.arena_destroy(&work)
	both  := [2]Aircraft_File{{file = file, name = exterior.model, moving = exterior.moving}, {file = inside, name = interior.model, moving = interior.moving}}
	files := both[:] if interior.model != "" else both[:1]
	for &f in files {
		problem: gltf.Problem
		f.path = fmt.tprintf("%s/%s", plane.folder, f.name)
		f.scene, problem = gltf.read_scene(f.path, virtual.arena_allocator(&work))
		if text, failed := problem.?; failed { return nil, fmt.tprintf("%s: %s", f.name, text) }
	}

	model = new(Aircraft_Model)
	model.held = -1
	allocator := virtual.arena_allocator(&model.arena)
	model.id       = fmt.aprint(plane.id, allocator = allocator)
	model.variant  = fmt.aprint(variant.id, allocator = allocator)
	for &f in files { f.path = fmt.aprint(f.path, allocator = allocator) } // for the textures
	if inside != "" { model.eyes = interior.eyes }
	if variant.files[.Airframe] != "" || variant.files[.Mass] != "" {
		model.has_design = true
		if model.design, error = aircraft.design_read(plane, variant, allocator); error != "" {
			error = fmt.tprint(error)
			aircraft_model_destroy(device, model)
			return nil, error
		}
	}
	if model.controls, error = aircraft_controls_read(plane, variant, allocator); error != "" {
		error = fmt.tprint(error)
		aircraft_model_destroy(device, model)
		return nil, error
	}
	model.values, model.targets = make([]f64, len(model.controls.list) + len(aircraft.Built_In), allocator), make([]f64, len(model.controls.list) + len(aircraft.Built_In), allocator)
	for control, i in model.controls.list { model.values[i], model.targets[i] = control.start, control.start }
	if model.circuit, model.powers, error = aircraft.electrical_read(plane.folder, variant.files[.Electrical], model.controls, allocator); error != "" {
		error = fmt.tprint(error)
		aircraft_model_destroy(device, model)
		return nil, error
	}
	model.power  = electrical.state_create(model.circuit, allocator)
	model.lights = make([]Aircraft_Light, len(exterior.lights), allocator)
	if error = aircraft_lights_connect(model, file, exterior.lights); error != "" {
		aircraft_model_destroy(device, model)
		return nil, error
	}
	aircraft_textures_find(model, files)
	total := 0
	for f in files { total += len(f.scene.parts) }
	model.parts = make([]Aircraft_Part, total, allocator)
	vertices := make([dynamic]pack.Vertex, virtual.arena_allocator(&work))
	indices  := make([dynamic]u32, virtual.arena_allocator(&work))
	first_part, first_material := 0, 0
	for f, n in files {
		parts := model.parts[first_part:][:len(f.scene.parts)]
		for from, i in f.scene.parts {
			part := &parts[i]
			part^ = {
				name        = fmt.aprint(from.name, allocator = allocator),
				parent      = first_part + from.parent if from.parent >= 0 else -1,
				rotation    = linalg.normalize(quaternion256(from.rotation)),
				translation = linalg.array_cast(from.translation, f64),
				ranges      = make([]Aircraft_Range, len(from.ranges), allocator),
			}
			first_vertex, first_index := u32(len(vertices)), len(indices)
			part_vertices(part, from.vertices, &vertices)
			for index in from.indices { append(&indices, first_vertex + index) }
			for range, r in from.ranges {
				m := f.scene.materials[range.material]
				to := &part.ranges[r]
				to.first, to.count = first_index + range.first, range.count
				for c in 0..<3 { to.tint[c] = unorm8(pack.from_linear(clamp(m.color[c], 0, 1))) }
				to.glass, to.material = m.glass, first_material + range.material
				to.tint.a = unorm8(m.opacity) if m.glass else 255
				for n, c in ([3]f32{1, m.roughness, m.metalness}) { to.orm[c] = unorm8(n) }
			}
			if n == 1 { part.solid = solid_corners(from, f.scene.materials, allocator) }
		}
		if error = aircraft_model_connect(model, parts, f); error != "" {
			aircraft_model_destroy(device, model)
			return nil, error
		}
		if n == 1 {
			if error = aircraft_lamps_connect(model, parts, inside, interior.lamps); error != "" {
				aircraft_model_destroy(device, model)
				return nil, error
			}
		}
		first_part     += len(parts)
		first_material += len(f.scene.materials)
	}
	for name in interior.replaces {
		part := part_find(model.parts[:len(both[0].scene.parts)], name)
		if part == nil {
			aircraft_model_destroy(device, model)
			return nil, fmt.tprintf("%s: replaces: %s has no object %s", inside, exterior.model, name)
		}
		part.ranges = nil
	}
	poses := aircraft_poses(model)
	lowest := math.INF_F64
	for from, i in files[0].scene.parts {
		for v in from.vertices {
			at := poses[i].position + linalg.mul(poses[i].rotation, linalg.array_cast(v.position, f64))
			model.radius = max(model.radius, f32(linalg.length(at)))
			lowest = min(lowest, at.z)
		}
	}
	model.lowest = lowest

	err: gpu.Error
	if model.vertices, err = gpu.buffer_create_from(device, vertices[:]); err == nil { model.indices, err = gpu.buffer_create_from(device, indices[:]) }
	if err != nil {
		aircraft_model_destroy(device, model)
		return nil, fmt.tprintf("Not enough graphics memory: %v", err)
	}
	aircraft_textures_load(model, loader)
	log.infof("Aircraft: %s, %s: %d parts, %d triangles, %d textures, in %.0f ms", plane.name, variant.name, len(model.parts), len(indices) / 3, len(model.textures), time.duration_milliseconds(time.tick_since(started)))
	return
}

@(private="file")
solid_corners :: proc(part: gltf.Scene_Part, materials: []gltf.Scene_Material, allocator: runtime.Allocator) -> [][3]f32 {
	corners := make([dynamic][3]f32, 0, len(part.indices), allocator)
	for range in part.ranges {
		if materials[range.material].glass { continue }
		for index in part.indices[range.first:][:range.count] { append(&corners, part.vertices[index].position) }
	}
	return corners[:]
}

// Assigns controls to the parts, and the surfaces, wheels and propeller of the design. Without a design, the latter don't move.
@(private="file")
aircraft_model_connect :: proc(model: ^Aircraft_Model, parts: []Aircraft_Part, from: Aircraft_File) -> (error: string) {
	file := from.file
	for moving in from.moving {
		part := part_find(parts, moving.object)
		if part == nil {
			known := make([]string, len(parts), context.temp_allocator)
			for p, i in parts { known[i] = p.name }
			return fmt.tprintf("%s: moving.%s: %s has no object with this name, only %s", file, moving.object, from.name, strings.join(known, ", ", context.temp_allocator))
		}
		if !model.has_design && moving.with != .Control { continue }
		needs_side := false
		switch moving.with {
		case .Nothing:
		case .Instrument: part.instrument, part.dial = moving.instrument, moving.dial
		case .Surface:
			for wing in model.design.wings[:model.design.wing_count] {
				for surface in wing.surfaces {
					if surface.name != moving.name { continue }
					part.surface = surface
					needs_side   = wing.mirrored && (surface.inputs.roll != 0 || surface.inputs.yaw != 0)
				}
			}
			if part.surface.name == "" { return fmt.tprintf("%s: moving.%s.surface: no wing of the airframe has the surface %s", file, moving.object, moving.name) }
		case .Wheel, .Steering:
			part.wheel = flight.wheel_index(&model.design, moving.name, moving.side)
			if part.wheel < 0 { return fmt.tprintf("%s: moving.%s: the airframe has no wheel %s", file, moving.object, moving.name) }
			for wheel in model.design.wheels[:model.design.wheel_count] { if wheel.name == moving.name { needs_side = wheel.mirrored } }
		case .Propeller:
			if model.design.engine.propeller.blades == 0 { return fmt.tprintf("%s: moving.%s: the engine has no propeller", file, moving.object) }
		case .Control:
			part.control, part.angle, part.slide = -1, moving.angle, moving.slide
			for control, i in model.controls.list { if control.name == moving.name { part.control = i } }
			for name, i in aircraft.BUILT_IN { if name == moving.name { part.control = built_in_control(model, i) } }
			if part.control < 0 { return fmt.tprintf("%s: moving.%s: the controls file has no control %s", file, moving.object, moving.name) }
		}
		if needs_side && moving.side == 0 {
			return fmt.tprintf("%s: moving.%s.side is missing. It must be left or right, as both sides of %s move differently", file, moving.object, moving.name)
		}
		part.with    = moving.with
		part.side    = moving.side if moving.side != 0 else 1
		part.axis    = moving.axis
		part.blurred = moving.blurred
	}
	return ""
}

@(private="file")
aircraft_lamps_connect :: proc(model: ^Aircraft_Model, parts: []Aircraft_Part, file: string, lamps: []aircraft.Lamp) -> (error: string) {
	for lamp in lamps {
		part := part_find(parts, lamp.object)
		if part == nil { return fmt.tprintf("%s: lamps.%s: the model has no object with this name", file, lamp.object) }
		part.lamp, part.lamp_load = lamp, -1
		for load, i in model.circuit.loads { if load.name == lamp.load { part.lamp_load = i } }
		if part.lamp_load < 0 { return fmt.tprintf("%s: lamps.%s.load: the electrical file has no load %s", file, lamp.object, lamp.load) }
	}
	return ""
}

@(private="file")
part_find :: proc(parts: []Aircraft_Part, name: string) -> ^Aircraft_Part {
	for &part in parts { if part.name == name { return &part } }
	return nil
}

// The GPU must be done with it.
aircraft_model_destroy :: proc(device: ^gpu.Device, model: ^Aircraft_Model) {
	if model == nil { return }
	aircraft_textures_destroy(model, device)
	if model.vertices != {} { gpu.buffer_destroy(device, model.vertices) }
	if model.indices  != {} { gpu.buffer_destroy(device, model.indices) }
	virtual.arena_destroy(&model.arena)
	free(model)
}

@(private="file")
unorm8 :: proc(n: f32) -> u8 { return u8(clamp(n, 0, 1) * 255 + 0.5) }

// Quantizes the vertices relative to the bounding box of the part. At 12 m, the resolution is 0.2 mm.
@(private="file")
part_vertices :: proc(part: ^Aircraft_Part, from: []gltf.Scene_Vertex, to: ^[dynamic]pack.Vertex) {
	if len(from) == 0 { return }
	low, high       := from[0].position, from[0].position
	uv_low, uv_high := from[0].uv, from[0].uv
	for v in from {
		low, high       = linalg.min(low, v.position), linalg.max(high, v.position)
		uv_low, uv_high = linalg.min(uv_low, v.uv), linalg.max(uv_high, v.uv)
	}
	part.low, part.size       = low, linalg.max(high - low, [3]f32{1e-6, 1e-6, 1e-6})
	part.uv_low, part.uv_size = uv_low, linalg.max(uv_high - uv_low, [2]f32{1e-6, 1e-6})
	for v in from {
		vertex := pack.Vertex{open = pack.fraction(v.open), normal = pack.fold_direction(v.normal if v.normal != 0 else {0, 0, 1})}
		for n, c in (v.position - part.low) / part.size  { vertex.position[c] = pack.fraction(n) }
		for n, c in (v.uv - part.uv_low) / part.uv_size { vertex.uv[c] = pack.fraction(n) }
		append(to, vertex)
	}
}

// ---- Drawing

Pose :: struct {
	rotation: quaternion256,
	position: [3]f64,
}

// Radians around its axis.
@(private="file")
part_angle :: proc(model: ^Aircraft_Model, part: Aircraft_Part) -> f64 {
	motion := &model.motion
	switch part.with {
	case .Nothing:
	case .Surface:   return flight.surface_angle(part.surface, part.side, motion.surfaces)
	case .Wheel:     return -math.mod(motion.wheels[part.wheel].turned, math.TAU) // the top moves forward
	case .Propeller: return math.mod(motion.propeller_angle, math.TAU)
	case .Control:   return part.angle * part_value(model, part)
	case .Instrument: return aircraft.dial_angle(part.dial, model.instruments[part.instrument])
	case .Steering:
		index := 0
		for wheel in model.design.wheels[:model.design.wheel_count] {
			index += 2 if wheel.mirrored else 1
			if part.wheel < index { return -flight.wheel_angle(wheel, motion.wheels[part.wheel], motion.surfaces) }
		}
	}
	return 0
}

// Of its control. What moves between positions has a smooth start and end.
part_value :: proc(model: ^Aircraft_Model, part: Aircraft_Part) -> f64 {
	value := model.values[part.control]
	return value if part.control > built_in_control(model, .Parking_Brake) else math.smoothstep(0.0, 1.0, value)
}

// Those that move between positions, and take time for it. They come first in the enum.
BUILT_IN_LEVERS :: bit_set[aircraft.Built_In]{.Flaps, .Parking_Brake}

// Index in `values`.
built_in_control :: proc(model: ^Aircraft_Model, control: aircraft.Built_In) -> int { return len(model.controls.list) + int(control) }

// Of each part, in the axes of the aircraft. Allocated with the temporary allocator.
aircraft_poses :: proc(model: ^Aircraft_Model) -> []Pose {
	poses := make([]Pose, len(model.parts), context.temp_allocator)
	for part, i in model.parts {
		parent := poses[part.parent] if part.parent >= 0 else Pose{rotation = 1}
		turned := linalg.quaternion_angle_axis_f64(part_angle(model, part), part.axis) if part.with != .Nothing else 1
		poses[i] = {parent.rotation * part.rotation * turned, parent.position + linalg.mul(parent.rotation, part.translation)}
		if part.slide != 0 { poses[i].position += linalg.mul(poses[i].rotation, part.axis) * part.slide * part_value(model, part) }
	}
	return poses
}

// The pipeline must be one for model.slang. `frame` determines the view, and `at` is the camera-relative pose of the aircraft. With `glass`, only the
// glass is drawn, otherwise everything else.
aircraft_model_draw :: proc(model: ^Aircraft_Model, device: ^gpu.Device, cmd: ^gpu.Command_Buffer, frame: gpu.Address, at: Pose, glass := false) {
	poses := aircraft_poses(model)
	for part, i in model.parts {
		if part.blurred && blur_angle(model) > 0 { continue }
		constants := part_constants(model, device, part, frame, at, poses[i])
		lit       := lamp_lit(model, part)
		if lit { constants.cut = -1 }
		for range in part.ranges {
			if range.glass != glass { continue }
			range := range
			if lit { for c in 0..<3 { range.tint[c] = unorm8(pack.from_linear(LIGHT_COLORS[part.lamp.?.color][c])) } }
			range_draw(model, cmd, &constants, range)
		}
	}
}

@(private="file")
lamp_lit :: proc(model: ^Aircraft_Model, part: Aircraft_Part) -> bool {
	CLOSE :: 0.01 // of their travel
	lamp, is_lamp := part.lamp.?
	if !is_lamp || model.power.loads[part.lamp_load].volts == 0 { return false }
	flaps, depends := lamp.flaps.?
	return !depends || abs(model.motion.surfaces.flaps - flaps) < CLOSE
}

// Parts that turn fast, averaged over the time that a frame is visible, as many transparent copies. The pipeline must be `Models.blurred`, after the glass.
// Without it, a propeller would seem to stand still or to turn backward. Its shadow is omitted, as it would be very light.
aircraft_model_draw_blurred :: proc(model: ^Aircraft_Model, device: ^gpu.Device, cmd: ^gpu.Command_Buffer, frame: gpu.Address, at: Pose) {
	angle := blur_angle(model)
	if angle == 0 { return }
	COPIES :: 64
	poses := aircraft_poses(model)
	for part, i in model.parts {
		if !part.blurred { continue }
		for copy in 0..<COPIES {
			pose := poses[i]
			pose.rotation *= linalg.quaternion_angle_axis_f64(-angle * f64(copy) / COPIES, part.axis)
			constants := part_constants(model, device, part, frame, at, pose)
			for range in part.ranges {
				range := range
				range.tint.a = 256 / COPIES
				range_draw(model, cmd, &constants, range)
			}
		}
	}
}

// Radians that the blades cover during a frame, at most up to the next blade. 0 if they are slow enough to be drawn as solid.
@(private="file")
blur_angle :: proc(model: ^Aircraft_Model) -> f64 {
	VISIBLE :: 1.0 / 60 // s
	SLOWEST :: 0.25     // radians. Less would be hardly wider than a blade.
	if model.design.engine.propeller.blades == 0 { return 0 }
	angle := model.motion.propeller_speed * VISIBLE
	return min(angle, math.TAU / f64(model.design.engine.propeller.blades)) if angle > SLOWEST else 0
}

@(private="file")
part_constants :: proc(model: ^Aircraft_Model, device: ^gpu.Device, part: Aircraft_Part, frame: gpu.Address, at, pose: Pose) -> Model_Constants {
	return {
		frame    = frame,
		vertices = gpu.buffer_address(device, model.vertices),
		rotation = quaternion_f32(at.rotation * pose.rotation),
		position = vec3_f32(at.position + linalg.mul(at.rotation, pose.position)),
		low      = part.low,
		size     = part.size,
		uv_low   = part.uv_low,
		uv_size  = part.uv_size,
	}
}

@(private="file")
range_draw :: proc(model: ^Aircraft_Model, cmd: ^gpu.Command_Buffer, constants: ^Model_Constants, range: Aircraft_Range) {
	constants.tint, constants.average_orm = range.tint, range.orm
	constants.color  = aircraft_texture(model, range.material, .Color)
	constants.normal = aircraft_texture(model, range.material, .Normal)
	constants.orm    = aircraft_texture(model, range.material, .Orm)
	gpu.cmd_push_constants(cmd, constants)
	gpu.cmd_draw_indexed(cmd, model.indices, range.first, range.count)
}

// World pose at a start position, for an aircraft without physics. Its lowest point touches the ground.
aircraft_parked :: proc(model: ^Aircraft_Model, ground: ^Ground, place: Place) -> Pose {
	position := place_position(place)
	level    := place_orientation(place)
	up       := earth.axes(position).up
	if !place.on_ground { return {level, position} }
	position += up * (ground_height(ground, position) - earth.height(position))
	slope    := ground_normal(ground, position)
	return {linalg.normalize(linalg.quaternion_between_two_vector3_f64(up, slope) * level), position - slope * model.lowest}
}
