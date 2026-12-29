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

// Type of the bare ground, and of the rock that is exposed on slopes, for all classes. See generator/rocks.odin.
Rock :: enum u8 {
	Common,
	Volcanic, // basalt
	Sand,     // desert dunes
}

Cover_Cell :: bit_field u8 {
	type: Cover | 4,
	rock: Rock  | 4,
}

COVER_QUADS  :: QUADS * 2
COVER_BORDER :: 2 // wider than 1, for domain warping of class boundaries
COVER_STRIDE :: COVER_QUADS + 1 + 2 * COVER_BORDER

// Row-major, including the border.
Cover_Map :: [COVER_STRIDE * COVER_STRIDE]Cover_Cell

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
	for b, i in bytes {
		cell := transmute(Cover_Cell)b
		if cell.type > max(Cover) { cell.type = .Unknown }
		if cell.rock > max(Rock)  { cell.rock = .Common }
		cover[i] = cell
	}
	return nil
}
