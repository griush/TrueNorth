/*
What is in a tile of terrain, for all shaders that need the ground. See ground.odin.
*/
module tile;

import frame;

// As in terrain/tile.odin.
public static const int QUADS   = 256;
public static const int SAMPLES = QUADS + 1;
public static const int BORDER  = 1;
public static const int STRIDE  = SAMPLES + 2 * BORDER;
public static const uint NO_DATA = 0xFFFF;

public static const int POINTS         = 17; // per side of the grid of exact positions
public static const int COVER_BORDER   = 2; // as in terrain/cover.odin
public static const int COVER_STRIDE   = QUADS * 2 + 1 + 2 * COVER_BORDER;

public static const int QUADS_PER_CELL = QUADS / (POINTS - 1);

// Must match Terrain_Tile in ground.odin.
public struct Terrain_Tile {
	// Calculating where each vertex is needs f64, which is slow on a GPU. So the CPU does that for a few points
	// at sea level, relative to the center of the tile, and we fill in the rest.
	public float3 positions[POINTS * POINTS];
	public float3 ups[POINTS * POINTS];
	public float  height_offset;
	public float  height_scale;
	public float  skirt;         // meters
	public float  spacing;       // meters between heights
	public float  shore_reach;   // meters, see `shore_at`
	public float2 colors;        // the corner of its colors in the texture `tile_colors`, in pixels. Negative if it has none.
	public float  detail[POINTS * POINTS]; // from 0 at the edge of a region to 1 well inside it
	public float  cliffs[POINTS * POINTS]; // from 0 at a beach to 1 where the coast is steep rock
	public uint2  fine_blocks;             // a bit for each block of 32 quads, row by row: is there more detail than in the file?
	public uint   heights[(STRIDE * STRIDE + 1) / 2]; // two u16 in each
	public uint   cover[(COVER_STRIDE * COVER_STRIDE + 3) / 4]; // four u8 in each, see terrain/cover.odin
	public uint   shore[(STRIDE * STRIDE + 3) / 4];   // four i8 in each, see `shore_at`
};

public uint sample(Terrain_Tile *tile, int2 at) {
	uint i    = (at.y + BORDER) * STRIDE + at.x + BORDER;
	uint pair = tile->heights[i / 2];
	return (i & 1) != 0 ? pair >> 16 : pair & 0xFFFF;
}

// Meters to the coast, negative in the sea. The square root is stored, so close to the coast we know it best.
public float shore_at(Terrain_Tile *tile, int2 at) {
	uint i = (at.y + BORDER) * STRIDE + at.x + BORDER;
	int  s = int(tile->shore[i / 4] << (24 - i % 4 * 8)) >> 24;
	float root = (s + 0.5) / 128;
	return root * abs(root) * tile->shore_reach;
}

public float height_or(Terrain_Tile *tile, int2 at, float otherwise) {
	uint s = sample(tile, at);
	return s == NO_DATA ? otherwise : tile->height_offset + tile->height_scale * s;
}

public struct Tile_Place {
	public float3 position;       // at sea level, relative to the center of the tile
	public float3 up;
	public float3 step_x, step_y; // how the position changes to the next height, without those heights
	public float  detail;
};

// `at` is in quads of the tile.
public Tile_Place tile_place(Terrain_Tile *tile, float2 at) {
	int2   cell = min(int2(at) / QUADS_PER_CELL, POINTS - 2);
	float2 t    = (at - cell * QUADS_PER_CELL) / QUADS_PER_CELL;
	int    i    = cell.y * POINTS + cell.x;
	float3 a = tile->positions[i],          b = tile->positions[i + 1];
	float3 c = tile->positions[i + POINTS], d = tile->positions[i + POINTS + 1];

	// Between those points the Earth bulges above the straight line, by up to 8 km for the largest tiles.
	float2 squared = float2(lerp(dot(b - a, b - a), dot(d - c, d - c), t.y), lerp(dot(c - a, c - a), dot(d - b, d - b), t.x));
	float2 bulge   = t * (1 - t) * squared / (2 * EARTH_RADIUS);

	Tile_Place place;
	place.up       = normalize(lerp(lerp(tile->ups[i], tile->ups[i + 1], t.x), lerp(tile->ups[i + POINTS], tile->ups[i + POINTS + 1], t.x), t.y));
	place.position = lerp(lerp(a, b, t.x), lerp(c, d, t.x), t.y) + place.up * (bulge.x + bulge.y);
	place.step_x   = lerp(b - a, d - c, t.y) / QUADS_PER_CELL;
	place.step_y   = lerp(c - a, d - b, t.x) / QUADS_PER_CELL;
	place.detail   = lerp(lerp(tile->detail[i], tile->detail[i + 1], t.x), lerp(tile->detail[i + POINTS], tile->detail[i + POINTS + 1], t.x), t.y);
	return place;
}

// Is the coast around here a beach, 0, or a cliff, 1?
public float cliff_at(Terrain_Tile *tile, float2 at) {
	int2   cell = min(int2(at) / QUADS_PER_CELL, POINTS - 2);
	float2 t    = (at - cell * QUADS_PER_CELL) / QUADS_PER_CELL;
	int    i    = cell.y * POINTS + cell.x;
	return lerp(lerp(tile->cliffs[i], tile->cliffs[i + 1], t.x), lerp(tile->cliffs[i + POINTS], tile->cliffs[i + POINTS + 1], t.x), t.y);
}

// See terrain/cover.odin. `at` is in points of the cover, two for each quad.
public uint cover_type(Terrain_Tile *tile, int2 at) {
	at = clamp(at + COVER_BORDER, 0, COVER_STRIDE - 1);
	uint i = at.y * COVER_STRIDE + at.x;
	return (tile->cover[i / 4] >> (i % 4 * 8)) & 0xFF;
}
