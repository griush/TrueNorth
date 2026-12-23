package terrain

import "core:compress/deflate"

/*
What is on the ground: forest, water, a town... Not its color, as that is up to whoever draws it.

Tiles have twice as many of these points per side as heights, so one every 10 m at level 11. Point (x, y) is at
sample (x / 2, y / 2) of the tile.
*/
Cover :: enum u8 {
	Unknown, // no data. The open sea is also like this.
	Trees,
	Shrubs,
	Grass,
	Crops,
	Town,
	Bare,    // rock, sand...
	Snow,    // all year
	Water,
	Wetland,
	Mangroves,
	Moss,
}

COVER_QUADS  :: QUADS * 2
COVER_BORDER :: 2 // more than one, so that the game can shift borders between types a bit
COVER_STRIDE :: COVER_QUADS + 1 + 2 * COVER_BORDER

// Row by row, including the border.
Cover_Map :: [COVER_STRIDE * COVER_STRIDE]Cover

// `x` and `y` are from -COVER_BORDER to COVER_QUADS + COVER_BORDER.
cover_index :: proc(x, y: int) -> int {
	return (y + COVER_BORDER) * COVER_STRIDE + x + COVER_BORDER
}

@(require_results)
cover_compress :: proc(cover: ^Cover_Map, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	out := make([dynamic]u8, allocator)
	if deflate_err := deflate.compress_raw_to_dynamic(&out, (cast(^[len(Cover_Map)]u8)cover)[:], .Best); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

@(require_results)
cover_decompress :: proc(compressed: []u8, cover: ^Cover_Map) -> Error {
	N :: len(Cover_Map)
	bytes := make([dynamic]u8, 0, N, context.temp_allocator)
	deflate.decompress_raw(&bytes, compressed, N, {max_output_size = N}, context.temp_allocator) or_return
	if len(bytes) != N { return .Corrupt }
	for b, i in bytes { cover[i] = Cover(b) if b <= u8(max(Cover)) else .Unknown }
	return nil
}
