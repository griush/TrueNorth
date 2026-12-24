package fsim

import "forge:gpu"
import "terrain"

// The materials of the ground on the graphics card. Made by `build/terrain materials`, see terrain/materials.odin and ground_material.slang.
MATERIALS := #load("assets/earth/materials.bin")

// Must match Material in shaders/common/frame.slang.
Ground_Material :: struct {
	average: [3]f32,
	color:   u32, // textures
	normal:  u32,
	repeats: f32,
	largest: f32,
	_:       u32,
}

// How often each material repeats in 19 m, a quad at UNIT_LEVEL. Only powers of 2, so that it fits in every tile.
@(rodata)
MATERIAL_REPEATS := [terrain.Material]f32{
	.Canopy  = 0.25, // 76 m
	.Grass   = 8,    // 2.4 m
	.Shrubs  = 8,
	.Rock    = 0.5,  // 38 m
	.Soil    = 8,
	.Stones  = 8,
	.Sand    = 1,    // 19 m
	.Snow    = 8,
	.Asphalt = 1,
}

// How many times it may become 4 times as large, for seeing it from far away. Trees can't: you know how large they are.
@(rodata)
MATERIAL_LARGEST := [terrain.Material]f32{
	.Canopy  = 0,
	.Grass   = 3,
	.Shrubs  = 3,
	.Rock    = 2,
	.Soil    = 3,
	.Stones  = 4,
	.Sand    = 2,
	.Snow    = 4,
	.Asphalt = 0,
}

materials_create :: proc(device: ^gpu.Device) -> (buffer: gpu.Buffer, err: gpu.Error) {
	materials := new(terrain.Materials)
	defer free(materials)
	assert(terrain.materials_decompress(MATERIALS, materials) == nil, "assets/earth/materials.bin is broken")

	table: [terrain.Material]Ground_Material
	for &m, material in table {
		create :: proc(device: ^gpu.Device, format: gpu.Format, pixels: []u8) -> (index: u32, err: gpu.Error) {
			texture := gpu.texture_create(device, {size = terrain.MATERIAL_PIXELS, format = format, pixels = pixels, mipmaps = terrain.MATERIAL_MIPS}) or_return
			return gpu.texture_index(device, texture), nil
		}
		images := &materials.images[material]
		m = {
			average = materials.averages[material],
			color   = create(device, .BC3_Srgb,  images[0][:]) or_return,
			normal  = create(device, .BC5_Unorm, images[1][:]) or_return,
			repeats = MATERIAL_REPEATS[material],
			largest = MATERIAL_LARGEST[material],
		}
	}
	return gpu.buffer_create_from(device, ([^]Ground_Material)(&table)[:len(table)])
}
