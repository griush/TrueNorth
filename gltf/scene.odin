package gltf

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

/*
A glTF file with its objects as separate parts, which can move. This is for aircraft, which are read directly from their .glb, without a pack.
*/
Scene :: struct {
	parts:     []Scene_Part, // parents precede their children
	materials: []Scene_Material,
}

// The mesh is in the axes of the part: z up, in meters, with the scale of the object already applied.
Scene_Part :: struct {
	name:        string, // of the object, may be empty
	parent:      int, // index, or -1
	rotation:    quaternion128, // relative to the parent
	translation: [3]f32,
	vertices:    []Scene_Vertex,
	indices:     []u32, // triangles
	ranges:      []Scene_Range,
}

Scene_Vertex :: struct {
	position, normal: [3]f32,
	uv:               [2]f32,
	open:             f32, // to the sky, 0 to 1, if the file has the custom attribute _OPEN. Otherwise 1.
}

Scene_Range :: struct { first, count, material: int } // in `indices`

// The maps are indices of textures in the file, or -1. They are read later, with `read_image`.
Scene_Material :: struct {
	color:                [3]f32, // linear albedo
	roughness, metalness: f32,
	glass:                bool, // alpha mode BLEND or transmission, as in packs
	opacity:              f32,  // of the glass
	color_map, normal_map, rough_map, open_map: int, // the third one also has the metalness, and the last one is the occlusion
}

// The result is allocated with `allocator`, which should be an arena. `problem` is a user-facing message.
read_scene :: proc(path: string, allocator: runtime.Allocator) -> (scene: Scene, problem: Problem) {
	work: virtual.Arena
	defer virtual.arena_destroy(&work)
	context.allocator = virtual.arena_allocator(&work)
	scene, problem = scene_read(path, allocator)
	if text, failed := problem.?; failed { problem = strings.clone(text, allocator) }
	return
}

@(private="file")
scene_read :: proc(path: string, allocator: runtime.Allocator) -> (scene: Scene, problem: Problem) {
	source := open(path) or_return
	if source.scene < 0 || source.scene >= len(source.scenes) { return scene, "the scene is empty" }
	parts := make([dynamic]Scene_Part, allocator)
	for root in source.scenes[source.scene].nodes { add_part(source, root, -1, 1, 1, 0, &parts, allocator) or_return }
	empty := true
	for part in parts { empty &&= len(part.indices) == 0 }
	if empty { return scene, "it contains no meshes" }
	scene.parts = parts[:]

	scene.materials = make([]Scene_Material, len(source.materials), allocator)
	for m, i in source.materials {
		pbr   := m.pbrMetallicRoughness
		color := pbr.baseColorFactor.? or_else 1
		transmission := m.extensions.KHR_materials_transmission.transmissionFactor
		scene.materials[i] = {
			color      = color.rgb,
			roughness  = pbr.roughnessFactor.? or_else 1,
			metalness  = pbr.metallicFactor.? or_else 1,
			glass      = m.alphaMode == "BLEND" || transmission > 0,
			opacity    = color.a * (1 - transmission),
			color_map  = index_of(pbr.baseColorTexture),
			normal_map = index_of(m.normalTexture),
			rough_map  = index_of(pbr.metallicRoughnessTexture),
			open_map   = index_of(m.occlusionTexture),
		}
	}
	return

	index_of :: proc(texture: Maybe(Texture)) -> int { return texture.?.index if texture != nil else -1 }
}

// `parent_to_world` includes scale, and `parent_pose` is its rigid part.
@(private="file")
add_part :: proc(
	source: Source, index, parent: int, parent_to_world, parent_pose: matrix[4, 4]f32, depth: int,
	parts: ^[dynamic]Scene_Part, allocator: runtime.Allocator,
) -> (problem: Problem) {
	MOST_PARTS :: 10_000
	if index < 0 || index >= len(source.nodes) || depth > 64 || len(parts) >= MOST_PARTS { return "invalid node hierarchy" } // or a cycle
	node     := source.nodes[index]
	to_world := parent_to_world * node_transform(node)
	pose     := rigid_part(to_world)
	relative := linalg.inverse(parent_pose) * pose
	turn     := linalg.quaternion_from_matrix4(relative)
	at       := relative[3].xyz

	part := Scene_Part{
		name        = strings.clone(node.name, allocator),
		parent      = parent,
		rotation    = quaternion(x = turn.x, y = -turn.z, z = turn.y, w = turn.w), // from glTF axes, as in `read_piece`
		translation = {at.x, -at.z, at.y},
	}
	vertices := make([dynamic]Scene_Vertex)
	indices  := make([dynamic]u32)
	ranges   := make([dynamic]Scene_Range)
	known    := make(map[Scene_Vertex]u32)
	if mesh, has_mesh := node.mesh.?; has_mesh {
		if mesh < 0 || mesh >= len(source.meshes) { return "invalid mesh index" }
		for primitive in source.meshes[mesh].primitives {
			if (primitive.mode.? or_else 4) != 4 { return fmt.aprintf("%s contains something other than triangles", node.name) }
			piece := read_piece(source, primitive, linalg.inverse(pose) * to_world) or_return
			first := len(indices)
			for corner in piece.corners {
				vertex := Scene_Vertex{piece.points[corner.point], linalg.normalize0(corner.normal) + 0, corner.uv + 0, corner.open}
				number, found := known[vertex]
				if !found {
					number = u32(len(vertices))
					append(&vertices, vertex)
					known[vertex] = number
				}
				append(&indices, number)
			}
			if len(indices) > first { append(&ranges, Scene_Range{first, len(indices) - first, piece.material}) }
		}
	}
	part.vertices = slice.clone(vertices[:], allocator)
	part.indices  = slice.clone(indices[:], allocator)
	part.ranges   = slice.clone(ranges[:], allocator)
	number := len(parts)
	append(parts, part)
	for child in node.children { add_part(source, child, number, to_world, pose, depth + 1, parts, allocator) or_return }
	return nil
}

// Rotation and translation without scale. The y axis, z in Blender, keeps its direction, as it is the hinge of moving parts.
@(private="file")
rigid_part :: proc(m: matrix[4, 4]f32) -> matrix[4, 4]f32 {
	y := linalg.normalize0(m[1].xyz)
	x := linalg.normalize0(m[0].xyz - y * linalg.dot(m[0].xyz, y))
	if y == 0 || x == 0 { return linalg.matrix4_translate(m[3].xyz) } // flattened by its scale
	z := linalg.cross(x, y)
	result := (matrix[4, 4]f32)(1)
	result[0].xyz, result[1].xyz, result[2].xyz, result[3].xyz = x, y, z, m[3].xyz
	return result
}
