/*
One tile of terrain. The game writes heights to a buffer, and the vertex shader makes the surface out of them.
*/
import frame;
import atmosphere;
import sea;
import ground_color;
import noise;

// As in terrain/tile.odin.
static const int QUADS   = 256;
static const int SAMPLES = QUADS + 1;
static const int BORDER  = 1;
static const int STRIDE  = SAMPLES + 2 * BORDER;
static const uint NO_DATA = 0xFFFF;

static const int POINTS         = 17; // per side of the grid of exact positions
static const int COVER_BORDER   = 2; // as in terrain/cover.odin
static const int COVER_STRIDE   = QUADS * 2 + 1 + 2 * COVER_BORDER;

static const int QUADS_PER_CELL = QUADS / (POINTS - 1);

static const float EARTH_RADIUS = 6371000;

// Must match Terrain_Tile in ground.odin.
struct Terrain_Tile {
	// Calculating where each vertex is needs f64, which is slow on a GPU. So the CPU does that for a few points
	// at sea level, relative to the center of the tile, and we fill in the rest.
	float3 positions[POINTS * POINTS];
	float3 ups[POINTS * POINTS];
	float  height_offset;
	float  height_scale;
	float  skirt;         // meters
	float  detail[POINTS * POINTS]; // from 0 at the edge of a region to 1 well inside it
	uint   heights[(STRIDE * STRIDE + 1) / 2]; // two u16 in each
	uint   cover[(COVER_STRIDE * COVER_STRIDE + 3) / 4]; // four u8 in each, see terrain/cover.odin
};

struct Terrain_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	float3           center; // relative to the camera
	float            switch_distance; // closer than this, `parent` is replaced by this tile and its 3 neighbors
	Terrain_Tile    *parent;
	int2             corner; // of this tile in the parent, in our quads
};
[[vk::push_constant]] ConstantBuffer<Terrain_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // to the camera
	float3 normal   : NORMAL;
	float3 up       : UP;
	float  height   : HEIGHT;
	float2 at       : AT;       // in the tile, from 0 to QUADS
	float  detail   : DETAIL;
	float  land     : LAND;     // 1 for land, 0 for sea, and in between next to a coast
};

uint sample(Terrain_Tile *tile, int2 at) {
	uint i    = (at.y + BORDER) * STRIDE + at.x + BORDER;
	uint pair = tile->heights[i / 2];
	return (i & 1) != 0 ? pair >> 16 : pair & 0xFFFF;
}

float height_or(Terrain_Tile *tile, int2 at, float otherwise) {
	uint s = sample(tile, at);
	return s == NO_DATA ? otherwise : tile->height_offset + tile->height_scale * s;
}

// The height of the parent at our place `at`. It has half of our points, so the others are in the middle of 2 or 4 of its.
float parent_height(int2 at, float otherwise) {
	at += constants.corner;
	int2 a = at >> 1, b = (at + 1) >> 1;
	Terrain_Tile *p = constants.parent;
	return (height_or(p, a, otherwise) + height_or(p, int2(b.x, a.y), otherwise) + height_or(p, int2(a.x, b.y), otherwise) + height_or(p, b, otherwise)) / 4;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Terrain_Tile *tile = constants.tile;

	// After the vertices of the surface come those of the skirt.
	bool is_skirt = index >= SAMPLES * SAMPLES;
	if (is_skirt) { index -= SAMPLES * SAMPLES; }
	int2 at = int2(index % SAMPLES, index / SAMPLES);

	Varyings output;
	if (sample(tile, at) == NO_DATA) {
		// The GPU skips triangles with a vertex that is not a number.
		output          = (Varyings)0;
		output.position = asfloat(0x7FC00000);
		return output;
	}

	int2   cell = min(at / QUADS_PER_CELL, POINTS - 2);
	float2 t    = float2(at - cell * QUADS_PER_CELL) / QUADS_PER_CELL;
	int    i    = cell.y * POINTS + cell.x;
	float3 a = tile->positions[i],          b = tile->positions[i + 1];
	float3 c = tile->positions[i + POINTS], d = tile->positions[i + POINTS + 1];
	float3 up   = normalize(lerp(lerp(tile->ups[i], tile->ups[i + 1], t.x), lerp(tile->ups[i + POINTS], tile->ups[i + POINTS + 1], t.x), t.y));
	float3 base = lerp(lerp(a, b, t.x), lerp(c, d, t.x), t.y);

	// Between those points the Earth bulges above the straight line, by up to 8 km for the largest tiles.
	float2 squared = float2(lerp(dot(b - a, b - a), dot(d - c, d - c), t.y), lerp(dot(c - a, c - a), dot(d - b, d - b), t.x));
	float2 bulge   = t * (1 - t) * squared / (2 * EARTH_RADIUS);
	float height = height_or(tile, at, 0);
	float land   = height != 0 ? 1 : 0; // only the sea is at exactly 0, see terrain/region.odin
	float drop   = is_skirt ? tile->skirt : 0;

	// How the surface moves for one step in x and y. The normal is at right angles to both.
	float3 step_x = lerp(b - a, d - c, t.y) / QUADS_PER_CELL;
	float3 step_y = lerp(c - a, d - b, t.x) / QUADS_PER_CELL;
	// Those are straight lines between the points. Without this, light would show the cells on large, curved tiles.
	step_x -= up * dot(step_x, up);
	step_y -= up * dot(step_y, up);
	float2 slope;
	slope.x = (height_or(tile, at + int2(1, 0), height) - height_or(tile, at - int2(1, 0), height)) / 2;
	slope.y = (height_or(tile, at + int2(0, 1), height) - height_or(tile, at - int2(0, 1), height)) / 2;

	// Become like the parent before it takes our place, or mountains would jump.
	float change = smoothstep(0.7, 1, length(constants.center + base) / constants.switch_distance);
	if (change > 0) {
		float  h = parent_height(at, height);
		float2 s;
		s.x    = (parent_height(at + int2(2, 0), h) - parent_height(at - int2(2, 0), h)) / 4;
		s.y    = (parent_height(at + int2(0, 2), h) - parent_height(at - int2(0, 2), h)) / 4;
		land   = lerp(land, h != 0 ? 1 : 0, change);
		height = lerp(height, h, change);
		slope  = lerp(slope, s, change);
	}
	step_x += up * slope.x;
	step_y += up * slope.y;

	output.relative = constants.center + base + up * (bulge.x + bulge.y + height - drop);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = normalize(cross(step_x, step_y));
	output.up       = up;
	output.height   = height;
	output.at       = at;
	output.detail   = lerp(lerp(tile->detail[i], tile->detail[i + 1], t.x), lerp(tile->detail[i + POINTS], tile->detail[i + POINTS + 1], t.x), t.y);
	output.land     = land;
	return output;
}

uint cover_type(int2 at) {
	at = clamp(at + COVER_BORDER, 0, COVER_STRIDE - 1);
	uint i = at.y * COVER_STRIDE + at.x;
	return (constants.tile->cover[i / 4] >> (i % 4 * 8)) & 0xFF;
}

/*
What is on the ground here: the 4 closest points, and how much each counts.

Points are 10 m apart or more, and up close you would see squares. So we look up a place that is a few meters off, by
an amount that changes smoothly: borders between types become wavy, like in nature.

From far away a pixel covers many points, and picking the closest would flicker. There we take 4 spread over the pixel,
and leave more and more to the satellite, which has the average color.
*/
Ground_Cover cover_at(Frame_Constants *f, Varyings input, float2 dx, float2 dy) {
	float2 wave = float2(ground_noise(f, input.relative, 32), ground_noise(f, input.relative + float3(911, 353, 677), 32));
	float2 p    = input.at * 2 + wave * 0.7;
	float  size = max(length(dx), length(dy)); // how many points a pixel covers
	int2   a    = int2(floor(p));
	float2 t    = p - a;

	Ground_Cover cover;
	cover.detail = input.detail * (1 - 0.8 * smoothstep(3, 16, size));
	if (size > 1) {
		cover.types   = uint4(
			cover_type(int2(round(p + dx * 0.375 + dy * 0.125))), cover_type(int2(round(p - dx * 0.125 + dy * 0.375))),
			cover_type(int2(round(p - dx * 0.375 - dy * 0.125))), cover_type(int2(round(p + dx * 0.125 - dy * 0.375))));
		cover.amounts = 0.25;
		return cover;
	}
	cover.types   = uint4(cover_type(a), cover_type(a + int2(1, 0)), cover_type(a + int2(0, 1)), cover_type(a + int2(1, 1)));
	cover.amounts = float4((1 - t.x) * (1 - t.y), t.x * (1 - t.y), (1 - t.x) * t.y, t.x * t.y);

	// Make the type that has most count for more: a forest ends within a few meters, and does not fade out over 10.
	float4 together;
	for (int i = 0; i < 4; i++) { together[i] = dot(cover.amounts, float4(cover.types == cover.types[i])); }
	cover.amounts *= together * together;
	cover.amounts /= dot(cover.amounts, 1);
	return cover;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Sea_Point point = sea_point(f, input.relative);
	float3    light;
	float2    dx = ddx(input.at) * 2, dy = ddy(input.at) * 2; // here, for the same reason as `sea_point`

	// The coast is halfway between a sample on land and one in the sea.
	if (input.land > 0.5) {
		float3 normal = normalize(input.normal);
		float  slope  = acos(clamp(dot(normal, normalize(input.up)), -1, 1));

		// How much it faces the nearest pole: 1 is a wall facing north, in the northern hemisphere.
		float3 pole  = float3(0, 0, input.up.z > 0 ? 1 : -1);
		float  shade = dot(normal, normalize(pole - input.up * dot(pole, input.up)));

		Ground_Cover cover = cover_at(f, input, dx, dy);
		float water  = 0;
		float3 color = ground_color(f, input.relative, satellite_color(f, point), cover, input.height, slope, shade, normalize(input.up).z, water);
		light = surface_light(f, color, input.relative, normal);
		if (water > 0) { light = lerp(light, water_light(f, input.relative, water_color(input.height)), water); }
	} else {
		light = sea_light(f, input.relative, point);
	}

	float distance = length(input.relative);
	Air   air      = look_through(f, input.relative / distance, distance, 6);
	return float4(light * air.transmitted + air.light, 1);
}

// For shadows: how high it is, seen from above. See shadows.odin.
struct Height_Varyings {
	float4 position : SV_Position;
	float  height   : HEIGHT;
};

[shader("vertex")]
Height_Varyings height_vertex(uint index : SV_VulkanVertexID) {
	Varyings v = vertex_main(index);
	return { v.position, dot(v.relative, constants.frame->local_up) };
}

[shader("fragment")]
float height_fragment(Height_Varyings input) : SV_Target {
	return input.height;
}
