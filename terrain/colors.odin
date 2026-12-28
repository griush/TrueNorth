package terrain

/*
Global land albedo without snow, in equirectangular projection: x is longitude from -180 to 180, and y is latitude from north to south. The
resolution is 7.4 km at the equator.

Stored as BC1 with the full mip chain, largest level first: 8 bytes per block of 4 x 4 texels.
*/
WORLD_COLORS_SIZE :: [2]int{5400, 2700}
WORLD_COLORS_MIPS :: 13 // down to 1 x 1

WORLD_COLORS_NOTICE :: `Global surface albedo: Blue Marble Next Generation by NASA Earth Observatory (Reto Stöckli, NASA/GSFC), modified.`

world_colors_size :: proc(mipmap: int) -> [2]int {
	return {max(WORLD_COLORS_SIZE.x >> uint(mipmap), 1), max(WORLD_COLORS_SIZE.y >> uint(mipmap), 1)}
}

world_colors_bytes :: proc() -> (bytes: int) {
	for mipmap in 0..<WORLD_COLORS_MIPS {
		size  := world_colors_size(mipmap)
		bytes += (size.x + 3) / 4 * ((size.y + 3) / 4) * 8
	}
	return
}

@(require_results)
world_colors_compress :: proc(blocks: []u8, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	return _compress(blocks, allocator)
}

@(require_results)
world_colors_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (blocks: []u8, err: Error) {
	return _decompress(compressed, world_colors_bytes(), allocator)
}

/*
Upward radiance of artificial light at night, in the same format, normalized to the center of a large city. The resolution is 3 km at the equator.
*/
WORLD_LIGHTS_SIZE :: [2]int{13500, 6750}
WORLD_LIGHTS_MIPS :: 14

WORLD_LIGHTS_NOTICE :: `Global night lights: Black Marble 2016 by NASA Earth Observatory (Joshua Stevens, data by Miguel Román, NASA/GSFC), modified.`

world_lights_size :: proc(mipmap: int) -> [2]int {
	return {max(WORLD_LIGHTS_SIZE.x >> uint(mipmap), 1), max(WORLD_LIGHTS_SIZE.y >> uint(mipmap), 1)}
}

world_lights_bytes :: proc() -> (bytes: int) {
	for mipmap in 0..<WORLD_LIGHTS_MIPS {
		size  := world_lights_size(mipmap)
		bytes += (size.x + 3) / 4 * ((size.y + 3) / 4) * 8
	}
	return
}

@(require_results)
world_lights_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (blocks: []u8, err: Error) {
	return _decompress(compressed, world_lights_bytes(), allocator)
}

/*
Satellite albedo of a region tile, with one texel per height sample. Texel (0, 0) corresponds to sample (-1, -1). The size is rounded up to whole
BC blocks, which adds two texels on the opposite sides.

It only modulates the procedural ground materials at low frequencies, as imagery contains baked lighting. Tiles up to SOFT_COLORS_LEVEL are
sufficient for this. Finer tiles only store albedo in urban areas, where streets and roofs have no other data source.

Values are linear reflectance times TILE_COLORS_SCALE, as land albedo is low and BC1 precision is limited. Blocks without data, such as the sea, are
all 0.
*/
Tile_Colors :: [TILE_COLORS_SIZE * TILE_COLORS_SIZE / 2]u8

TILE_COLORS_SIZE  :: SAMPLES + 3
TILE_COLORS_SCALE :: 2
SOFT_COLORS_LEVEL :: 9 // 76 m per texel

@(require_results)
tile_colors_compress :: proc(colors: ^Tile_Colors, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	split := _split_blocks(colors[:], 8, context.temp_allocator) or_return
	return _compress(split, allocator)
}

@(require_results)
tile_colors_decompress :: proc(compressed: []u8, colors: ^Tile_Colors) -> Error {
	split := _decompress(compressed, len(Tile_Colors), context.temp_allocator) or_return
	_join_blocks(split, colors[:], 8)
	return nil
}
