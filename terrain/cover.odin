package terrain

/*
Land cover classification: forest, water, urban and others. Independent of appearance.

The resolution is twice that of the heights, 10 m at level 11. Cell (x, y) is located at sample (x / 2, y / 2) of the tile.
*/
Cover :: enum u8 {
	Unknown, // no data, including the open sea
	Trees,
	Shrubs,
	Grass,
	Crops,
	Town,
	Bare,    // rock, sand and other bare ground
	Snow,    // permanent snow
	Water,
	Wetland,
	Mangroves,
	Moss,
}

COVER_QUADS  :: QUADS * 2
COVER_BORDER :: 2 // wider than 1, for domain warping of class boundaries
COVER_STRIDE :: COVER_QUADS + 1 + 2 * COVER_BORDER

// Row-major, including the border.
Cover_Map :: [COVER_STRIDE * COVER_STRIDE]Cover

// `x` and `y` range from -COVER_BORDER to COVER_QUADS + COVER_BORDER.
cover_index :: proc(x, y: int) -> int {
	return (y + COVER_BORDER) * COVER_STRIDE + x + COVER_BORDER
}

@(require_results)
cover_compress :: proc(cover: ^Cover_Map, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	return _compress((cast(^[len(Cover_Map)]u8)cover)[:], allocator)
}

@(require_results)
cover_decompress :: proc(compressed: []u8, cover: ^Cover_Map) -> Error {
	bytes := _decompress(compressed, len(Cover_Map), context.temp_allocator) or_return
	for b, i in bytes { cover[i] = Cover(b) if b <= u8(max(Cover)) else .Unknown }
	return nil
}
