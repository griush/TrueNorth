package terrain

import "core:mem"

/*
What the ground looks like up close. Each material is a square piece of ground that repeats without visible edges, in two images:

- its color, with its height in the fourth channel (BC3)
- which way each point faces, from the left and from above (BC5): the "normal map", which makes light show bumps that aren't in the triangles

Both have all their mipmaps, see colors.odin. One after another, from the largest, first of the color and then of the other.
*/
Material :: enum {
	Canopy, // a forest from above
	Grass,
	Shrubs,
	Rock,
	Soil,
	Stones,
	Sand,
	Snow,
	Asphalt,
}

MATERIAL_PIXELS :: 1024
MATERIAL_MIPS   :: 11
MATERIAL_BYTES  :: 1_398_128 // of one image: 16 for each block of 4 x 4 pixels

MATERIALS_NOTICE :: `Ground materials: Poly Haven (polyhaven.com), CC0.`

Materials :: struct {
	averages: [Material][3]f32, // colors, linear
	images:   [Material][2][MATERIAL_BYTES]u8,
}

@(require_results)
materials_compress :: proc(materials: ^Materials, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	split := _split_blocks(mem.ptr_to_bytes(materials), 16, context.temp_allocator) or_return
	return _compress(split, allocator)
}

@(require_results)
materials_decompress :: proc(compressed: []u8, materials: ^Materials) -> Error {
	split := _decompress(compressed, size_of(Materials), context.temp_allocator) or_return
	_join_blocks(split, mem.ptr_to_bytes(materials), 16)
	return nil
}
