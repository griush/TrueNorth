package gltf

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:testing"

/*
A body with a scale of 2, a child with a hinge, and a mirrored one. Each has a triangle with the corners 0, x and y, in glTF axes: y is up, and z backward.
In ours these are 0, x and z.
*/
@(private="file")
FILE :: `{{
	"asset": {{"version": "2.0"}}, "scene": 0, "scenes": [{{"nodes": [0]}}],
	"materials": [
		{{"alphaMode": "BLEND", "pbrMetallicRoughness": {{"baseColorFactor": [1, 1, 1, 0.25]}}}},
		{{"extensions": {{"KHR_materials_transmission": {{"transmissionFactor": 0.75}}}}}},
		{{"pbrMetallicRoughness": {{"baseColorFactor": [1, 1, 1, 0.25]}}}},
		{{"pbrMetallicRoughness": {{"baseColorTexture": {{"index": 2}}, "metallicRoughnessTexture": {{"index": 0}}}}, "normalTexture": {{"index": 1}}, "occlusionTexture": {{"index": 3, "strength": 0.5}}}}
	],
	"nodes": [
		{{"name": "body", "mesh": 0, "scale": [2, 2, 2], "translation": [0, 1, 0], "children": [1, 2]}},
		{{"name": "rudder", "mesh": 0, "translation": [0, 0, 3], "rotation": [%.8f, 0, 0, %.8f]}},
		{{"name": "left", "mesh": 0, "scale": [-1, 1, 1]}}
	],
	"meshes": [{{"primitives": [{{"attributes": {{"POSITION": 0}}}}]}}],
	"accessors": [{{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}}],
	"bufferViews": [{{"buffer": 0, "byteLength": 36}}],
	"buffers": [{{"byteLength": 36, "uri": "data:application/octet-stream;base64,AAAAAAAAAAAAAAAAAACAPwAAAAAAAAAAAAAAAAAAgD8AAAAA"}}]
}}`

@(test)
parts_keep_their_hinges :: proc(t: ^testing.T) {
	PATH :: "build/test_scene.gltf"
	os.make_directory_all("build")
	defer os.remove(PATH)
	angle := math.to_radians(f32(20))
	_ = os.write_entire_file(PATH, fmt.tprintf(FILE, math.sin(angle / 2), math.cos(angle / 2)))
	scene, problem := read_scene(PATH, context.temp_allocator)
	testing.expect_value(t, problem, nil)
	if !testing.expect_value(t, len(scene.parts), 3) { return }
	near :: proc(t: ^testing.T, a, b: [3]f32, loc := #caller_location) { testing.expectf(t, linalg.distance(a, b) < 1e-5, "got %v, expected %v", a, b, loc = loc) }

	body, rudder, left := scene.parts[0], scene.parts[1], scene.parts[2]
	testing.expect_value(t, rudder.name, "rudder")
	testing.expect_value(t, rudder.parent, 0)
	near(t, body.translation, {0, 0, 1})
	near(t, body.vertices[1].position, {2, 0, 0}) // with the scale applied
	near(t, body.vertices[2].position, {0, 0, 2})
	near(t, rudder.translation, {0, -6, 0}) // backward, and scaled by the parent
	near(t, rudder.vertices[2].position, {0, 0, 2}) // along its own axis, which leans back:
	near(t, linalg.mul(rudder.rotation, [3]f32{0, 0, 1}), {0, -math.sin(angle), math.cos(angle)})
	mirrored := false // parts only rotate, so the mirroring is applied to the vertices
	for v in left.vertices { mirrored ||= linalg.distance(linalg.mul(left.rotation, v.position), [3]f32{-2, 0, 0}) < 1e-5 }
	testing.expect(t, mirrored, "the mirrored part extends to the left")
	for part in scene.parts { // normals agree with the winding, also when mirrored
		a, b, c := part.vertices[part.indices[0]], part.vertices[part.indices[1]], part.vertices[part.indices[2]]
		testing.expect(t, linalg.dot(linalg.cross(b.position - a.position, c.position - a.position), a.normal) > 0, part.name)
	}
	material := scene.materials[body.ranges[0].material]
	testing.expect_value(t, material.color, [3]f32{DEFAULT_GREY, DEFAULT_GREY, DEFAULT_GREY})
	textured := scene.materials[3]
	testing.expect_value(t, [4]int{textured.color_map, textured.normal_map, textured.rough_map, textured.open_map}, [4]int{2, 1, 0, 3})
	testing.expect_value(t, scene.materials[0].open_map, -1)
	testing.expect_value(t, scene.materials[0].color_map, -1)
	for glass, i in ([5]bool{true, true, false, false, false}) { // the last one is the default material
		testing.expect_value(t, scene.materials[i].glass, glass)
		if glass { testing.expect_value(t, scene.materials[i].opacity, 0.25) }
	}
}
