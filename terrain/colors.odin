package terrain

/*
What the land looks like from space, without snow. One image of the whole Earth: x goes from longitude -180 to
180, and y from the north pole to the south pole, which makes a pixel 7.4 km at the equator.

It has all its "mipmaps": the same image at half the size, at a quarter, and so on, for seeing it from far away.
They are one after another, the largest first, in the BC1 format that graphics cards read directly: every block
of 4 x 4 pixels takes 8 bytes.
*/
WORLD_COLORS_SIZE :: [2]int{5400, 2700}
WORLD_COLORS_MIPS :: 13 // until 1 x 1

WORLD_COLORS_NOTICE :: `Colors of the land: Blue Marble Next Generation by NASA Earth Observatory (Reto Stöckli, NASA/GSFC), changed.`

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
How much light cities send up at night, in the same format: 1 is the middle of a large city. A pixel is 3 km at the equator.
*/
WORLD_LIGHTS_SIZE :: [2]int{13500, 6750}
WORLD_LIGHTS_MIPS :: 14

WORLD_LIGHTS_NOTICE :: `Lights of cities: Black Marble 2016 by NASA Earth Observatory (Joshua Stevens, data by Miguel Román, NASA/GSFC), changed.`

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
The colors of a tile in a region, from satellites too, but with a pixel for every height. Pixel (0, 0) is sample (-1, -1). The size is a whole
number of blocks, so there are two more than needed on the other side.

The game has its own materials for forests, fields and so on, and only lets these colors change them a little, over large areas. A photo of
the ground looks like a photo, and not like the ground. So for that, tiles up to SOFT_COLORS_LEVEL are enough. More detailed ones only have
colors when there are towns, as those have streets and roofs that we know nothing else about.

They are how much light the ground reflects, times TILE_COLORS_SCALE: land is darker than you'd think, and this uses more of the few
steps that BC1 has. Blocks without data, such as the sea, are all 0, which is black.
*/
Tile_Colors :: [TILE_COLORS_SIZE * TILE_COLORS_SIZE / 2]u8

TILE_COLORS_SIZE  :: SAMPLES + 3
TILE_COLORS_SCALE :: 2
SOFT_COLORS_LEVEL :: 9 // 76 m for a pixel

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
