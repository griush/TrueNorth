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
