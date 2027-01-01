package truenorth

import "aircraft"
import "core:fmt"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"
import "core:time"
import "earth"
import "flight"
import "forge:gpu"
import "gltf"
import "pack"

/*
Exterior of the selected aircraft, from its .glb. Vertices and shader are those of the models in packs, but each object is a part with its own pose, in the
axes of the aircraft: x is right, y forward and z up.
*/
Aircraft_Model :: struct {
	aircraft, variant: string, // IDs
	parts:             []Aircraft_Part, // parents precede their children
	vertices, indices: gpu.Buffer, // of all parts
	radius:            f32, // m, around the origin
	lowest:            f64, // m, relative to the origin
	design:            flight.Design, // for the physics
	has_design:        bool, // otherwise it is only parked
	controls:          flight.Controls, // positions of the moving parts. Set it before drawing.
	path:              string, // of the .glb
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
	surface:         flight.Control_Surface, // that moves it, or none
	side:            f64,    // of that, see `aircraft.Moving_Part`
	axis:            [3]f64, // hinge
}

// Triangles with a common material.
Aircraft_Range :: struct {
	first, count: int, // in the index buffer
	tint:         [4]u8, // sRGB, and the opacity of glass
	orm:          [4]u8,
	glass:        bool,
	material:     int, // in `Aircraft_Model.materials`
}

// `error` is for the author of the aircraft, and allocated with the temporary allocator. Free the model with `aircraft_model_destroy`, unless this fails.
aircraft_model_load :: proc(device: ^gpu.Device, loader: ^Loader, plane: aircraft.Aircraft, variant: aircraft.Variant) -> (model: ^Aircraft_Model, error: string) {
	started := time.tick_now()
	file := variant.files[.Exterior]
	if file == "" { return nil, "It has no exterior" }
	exterior: aircraft.Exterior
	exterior, error = aircraft.exterior_read(plane.folder, file, context.temp_allocator)
	if error != "" { return }

	work: virtual.Arena
	defer virtual.arena_destroy(&work)
	path := fmt.tprintf("%s/%s", plane.folder, exterior.model)
	scene, problem := gltf.read_scene(path, virtual.arena_allocator(&work))
	if text, failed := problem.?; failed { return nil, fmt.tprintf("%s: %s", exterior.model, text) }

	model = new(Aircraft_Model)
	allocator := virtual.arena_allocator(&model.arena)
	model.aircraft = fmt.aprint(plane.id, allocator = allocator)
	model.variant  = fmt.aprint(variant.id, allocator = allocator)
	model.path     = fmt.aprint(path, allocator = allocator)
	if variant.files[.Airframe] != "" || variant.files[.Mass] != "" {
		model.has_design = true
		if model.design, error = aircraft.design_read(plane, variant, allocator); error != "" {
			error = fmt.tprint(error)
			aircraft_model_destroy(device, model)
			return nil, error
		}
	}
	aircraft_textures_find(model, scene.materials)
	model.parts    = make([]Aircraft_Part, len(scene.parts), allocator)
	vertices := make([dynamic]pack.Vertex, virtual.arena_allocator(&work))
	indices  := make([dynamic]u32, virtual.arena_allocator(&work))
	for from, i in scene.parts {
		part := &model.parts[i]
		part^ = {
			name        = fmt.aprint(from.name, allocator = allocator),
			parent      = from.parent,
			rotation    = linalg.normalize(quaternion256(from.rotation)),
			translation = linalg.array_cast(from.translation, f64),
			ranges      = make([]Aircraft_Range, len(from.ranges), allocator),
		}
		first_vertex, first_index := u32(len(vertices)), len(indices)
		part_vertices(part, from.vertices, &vertices)
		for index in from.indices { append(&indices, first_vertex + index) }
		for range, r in from.ranges {
			m := scene.materials[range.material]
			to := &part.ranges[r]
			to.first, to.count = first_index + range.first, range.count
			for c in 0..<3 { to.tint[c] = unorm8(pack.from_linear(clamp(m.color[c], 0, 1))) }
			to.glass, to.material = m.glass, range.material
			to.tint.a = unorm8(m.opacity) if m.glass else 255
			for n, c in ([3]f32{1, m.roughness, m.metalness}) { to.orm[c] = unorm8(n) }
		}
	}
	if error = aircraft_model_connect(model, exterior, file); error != "" {
		aircraft_model_destroy(device, model)
		return nil, error
	}
	poses := aircraft_poses(model)
	lowest := math.INF_F64
	for from, i in scene.parts {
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
		return nil, fmt.tprintf("%s: not enough graphics memory: %v", exterior.model, err)
	}
	aircraft_textures_load(model, loader)
	log.infof("Aircraft: %s, %s: %d parts, %d triangles, %d textures, in %.0f ms", plane.name, variant.name, len(model.parts), len(indices) / 3, len(model.textures), time.duration_milliseconds(time.tick_since(started)))
	return
}

// Assigns the control surfaces of the design to the parts. Without a design, they don't move.
@(private="file")
aircraft_model_connect :: proc(model: ^Aircraft_Model, exterior: aircraft.Exterior, file: string) -> (error: string) {
	for moving in exterior.moving {
		part: ^Aircraft_Part
		for &p in model.parts { if p.name == moving.object { part = &p } }
		if part == nil {
			known := make([]string, len(model.parts), context.temp_allocator)
			for p, i in model.parts { known[i] = p.name }
			return fmt.tprintf("%s: moving.%s: %s has no object with this name, only %s", file, moving.object, exterior.model, strings.join(known, ", ", context.temp_allocator))
		}
		if !model.has_design { continue }
		for wing in model.design.wings[:model.design.wing_count] {
			for surface in wing.surfaces {
				if surface.name != moving.surface { continue }
				part.surface = surface
				if wing.mirrored && moving.side == 0 && (surface.inputs.roll != 0 || surface.inputs.yaw != 0) {
					return fmt.tprintf("%s: moving.%s.side is missing. It must be left or right, as both sides of %s move differently", file, moving.object, surface.name)
				}
			}
		}
		if part.surface.name == "" { return fmt.tprintf("%s: moving.%s.surface: no wing of the airframe has the surface %s", file, moving.object, moving.surface) }
		part.side = moving.side if moving.side != 0 else 1
		part.axis = moving.axis
	}
	return ""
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
		vertex := pack.Vertex{open = max(u16), normal = pack.fold_direction(v.normal if v.normal != 0 else {0, 0, 1})}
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

// Of each part, in the axes of the aircraft. Allocated with the temporary allocator.
aircraft_poses :: proc(model: ^Aircraft_Model) -> []Pose {
	poses := make([]Pose, len(model.parts), context.temp_allocator)
	for part, i in model.parts {
		parent := poses[part.parent] if part.parent >= 0 else Pose{rotation = 1}
		turned := linalg.quaternion_angle_axis_f64(flight.surface_angle(part.surface, part.side, model.controls), part.axis) if part.surface.name != "" else 1
		poses[i] = {parent.rotation * part.rotation * turned, parent.position + linalg.mul(parent.rotation, part.translation)}
	}
	return poses
}

// The pipeline must be one for model.slang. `frame` determines the view, and `at` is the camera-relative pose of the aircraft. With `glass`, only the
// glass is drawn, otherwise everything else.
aircraft_model_draw :: proc(model: ^Aircraft_Model, device: ^gpu.Device, cmd: ^gpu.Command_Buffer, frame: gpu.Address, at: Pose, glass := false) {
	poses := aircraft_poses(model)
	for part, i in model.parts {
		constants := Model_Constants{
			frame    = frame,
			vertices = gpu.buffer_address(device, model.vertices),
			rotation = quaternion_f32(at.rotation * poses[i].rotation),
			position = vec3_f32(at.position + linalg.mul(at.rotation, poses[i].position)),
			low      = part.low,
			size     = part.size,
			uv_low   = part.uv_low,
			uv_size  = part.uv_size,
		}
		for range in part.ranges {
			if range.glass != glass { continue }
			constants.tint, constants.average_orm = range.tint, range.orm
			constants.color  = aircraft_texture(model, range.material, .Color)
			constants.normal = aircraft_texture(model, range.material, .Normal)
			constants.orm    = aircraft_texture(model, range.material, .Orm)
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw_indexed(cmd, model.indices, range.first, range.count)
		}
	}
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
