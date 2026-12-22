package terrain

import "core:compress/deflate"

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

world_colors_bytes :: proc() -> (bytes: int) {
	size := WORLD_COLORS_SIZE
	for _ in 0..<WORLD_COLORS_MIPS {
		bytes += (size.x + 3) / 4 * ((size.y + 3) / 4) * 8
		size   = {max(size.x / 2, 1), max(size.y / 2, 1)}
	}
	return
}

@(require_results)
world_colors_compress :: proc(blocks: []u8, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	out := make([dynamic]u8, allocator)
	if deflate_err := deflate.compress_raw_to_dynamic(&out, blocks, .Best); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

@(require_results)
world_colors_decompress :: proc(compressed: []u8, allocator := context.allocator) -> (blocks: []u8, err: Error) {
	size := world_colors_bytes()
	out  := make([dynamic]u8, 0, size, allocator)
	defer if err != nil { delete(out) }
	deflate.decompress_raw(&out, compressed, size, {max_output_size = size}, allocator) or_return
	if len(out) != size { return nil, .Corrupt }
	return out[:], nil
}
