/*
One tile of terrain. The game writes heights to a buffer, and the vertex shader makes the surface out of them.
*/
import frame;
import exposure;
import atmosphere;
import sea;
import ground_color;
import ground_material;
import noise;
import waves;
import bindless;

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

// Must match Terrain_Tile in ground.odin.
struct Terrain_Tile {
	// Calculating where each vertex is needs f64, which is slow on a GPU. So the CPU does that for a few points
	// at sea level, relative to the center of the tile, and we fill in the rest.
	float3 positions[POINTS * POINTS];
	float3 ups[POINTS * POINTS];
	float  height_offset;
	float  height_scale;
	float  skirt;         // meters
	float  spacing;       // meters between heights
	float2 colors;        // the corner of its colors in the texture `tile_colors`, in pixels. Negative if it has none.
	float  detail[POINTS * POINTS]; // from 0 at the edge of a region to 1 well inside it
	uint   heights[(STRIDE * STRIDE + 1) / 2]; // two u16 in each
	uint   cover[(COVER_STRIDE * COVER_STRIDE + 3) / 4]; // four u8 in each, see terrain/cover.odin
	uint   shore[(STRIDE * STRIDE + 3) / 4];   // four i8 in each, see terrain/shore.odin
};

struct Terrain_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	float3           center; // relative to the camera
	float            switch_distance; // closer than this, `parent` is replaced by this tile and its 3 neighbors
	Terrain_Tile    *parent;
	int2             corner; // of this tile in the parent, in our quads
	int2             origin; // where this tile starts, in quads of 19 m. See UNIT_LEVEL in ground.odin.
	float            quad;   // how many of those each of our quads is
	float            soft_scale;
	float2           soft_colors; // where the soft colors of this tile start in `tile_colors`, as in Terrain_Tile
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
	float  shore    : SHORE;    // meters to the coast, negative in the sea
	float3 axis_x   : AXIS_X;   // where `at` goes, level with the ground
	float3 axis_y   : AXIS_Y;
	float  change   : CHANGE;   // from 0 to 1, how much it looks like the parent
};

uint sample(Terrain_Tile *tile, int2 at) {
	uint i    = (at.y + BORDER) * STRIDE + at.x + BORDER;
	uint pair = tile->heights[i / 2];
	return (i & 1) != 0 ? pair >> 16 : pair & 0xFFFF;
}

// Meters to the coast.
float shore_at(Terrain_Tile *tile, int2 at) {
	uint i = (at.y + BORDER) * STRIDE + at.x + BORDER;
	int  s = int(tile->shore[i / 4] << (24 - i % 4 * 8)) >> 24;
	return (s + 0.5) * tile->spacing / 8;
}

/*
Nobody measured the bottom of the sea for us, so it only depends on how far the coast is. Below 11 m you can't see it anyway.

Where the coast is steep, the bottom next to it must be too, or the terrain would come out of the water at the wrong place.
*/
float bottom_at(Terrain_Tile *tile, int2 at, float shore) {
	float depth = min(-shore * 0.06, 13);
	if (shore > -1.5 * tile->spacing && all(at >= 0) && all(at <= QUADS)) {
		float slope = 0, count = 0;
		for (int i = 0; i < 4; i++) {
			int2  n    = at + int2(i == 0 ? 1 : i == 1 ? -1 : 0, i == 2 ? 1 : i == 3 ? -1 : 0);
			float land = shore_at(tile, n);
			uint  s    = sample(tile, n);
			if (land < 0 || s == NO_DATA) continue;
			slope += clamp((tile->height_offset + tile->height_scale * s) / land, 0.01, 1);
			count += 1;
		}
		if (count > 0) depth = -shore * slope / count;
	}
	return -min(depth, 13);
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

Varyings terrain_vertex(uint index, bool below_water) {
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
	float shore  = shore_at(tile, at);
	float drop   = is_skirt ? tile->skirt : 0;

	// How the surface moves for one step in x and y. The normal is at right angles to both.
	float3 step_x = lerp(b - a, d - c, t.y) / QUADS_PER_CELL;
	float3 step_y = lerp(c - a, d - b, t.x) / QUADS_PER_CELL;
	// Those are straight lines between the points. Without this, light would show the cells on large, curved tiles.
	step_x -= up * dot(step_x, up);
	step_y -= up * dot(step_y, up);
	output.axis_x = step_x / tile->spacing;
	output.axis_y = step_y / tile->spacing;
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
		int2  p = at + constants.corner;
		int2  c = p >> 1, e = (p + 1) >> 1;
		float s2 = (shore_at(constants.parent, c) + shore_at(constants.parent, int2(e.x, c.y)) + shore_at(constants.parent, int2(c.x, e.y)) + shore_at(constants.parent, e)) / 4;
		shore  = lerp(shore, s2, change);
		height = lerp(height, h, change);
		slope  = lerp(slope, s, change);
	}
	if (below_water && shore < 0) height = min(bottom_at(tile, at, shore), 0);
	step_x += up * slope.x;
	step_y += up * slope.y;

	output.relative = constants.center + base + up * (bulge.x + bulge.y + height - drop);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = normalize(cross(step_x, step_y));
	output.up       = up;
	output.height   = height;
	output.at       = at;
	output.detail   = lerp(lerp(tile->detail[i], tile->detail[i + 1], t.x), lerp(tile->detail[i + POINTS], tile->detail[i + POINTS + 1], t.x), t.y);
	output.shore    = shore;
	output.change   = change;
	return output;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) { return terrain_vertex(index, true); }

uint cover_type(int2 at) {
	at = clamp(at + COVER_BORDER, 0, COVER_STRIDE - 1);
	uint i = at.y * COVER_STRIDE + at.x;
	return (constants.tile->cover[i / 4] >> (i % 4 * 8)) & 0xFF;
}

// The color that satellites see, at a place in the texture with those of all tiles. See Tile_Colors in terrain/colors.odin.
float3 tile_color(Frame_Constants *f, float2 at) {
	const float2 SIZE = 260 * 32; // as in ground.odin
	return sample_texture_mipmap(f->tile_colors, Sampler.Linear_Clamp, (at + BORDER + 0.5) / SIZE, 0).rgb / 2;
}

// Without details, but everywhere in a region. `far` is that of the land around it.
float3 soft_color(Frame_Constants *f, Varyings input, float3 far) {
	if (constants.soft_colors.x < 0) return far;
	float3 color = tile_color(f, constants.soft_colors + input.at * constants.soft_scale);
	return lerp(far, color, input.detail * saturate(dot(color, 1) * 200)); // black means that there is no data
}

// With details, but only around towns. Elsewhere it's `soft`.
float3 real_color(Frame_Constants *f, Varyings input, float3 soft) {
	Terrain_Tile *tile = constants.tile, *parent = constants.parent;
	if (tile->colors.x < 0) return soft;
	float3 color = tile_color(f, tile->colors + input.at);
	if (input.change > 0) {
		color = lerp(color, parent->colors.x >= 0 ? tile_color(f, parent->colors + (input.at + constants.corner) / 2) : soft, input.change);
	}
	return lerp(soft, color, input.detail * saturate(dot(color, 1) * 200));
}

/*
What is on the ground here: the 4 closest points, and how much each counts.

Points are 10 m apart or more, and up close you would see squares. So we look up a place that is a few meters off, by
an amount that changes smoothly: borders between types become wavy, like in nature.

From far away a pixel covers many points, and picking the closest would flicker. There we take 4 spread over the pixel.
*/
Ground_Cover cover_at(Frame_Constants *f, Varyings input, float2 dx, float2 dy) {
	float2 wave = float2(ground_noise(f, input.relative, 32), ground_noise(f, input.relative + float3(911, 353, 677), 32));
	float2 p    = input.at * 2 + wave * 0.7;
	float  size = max(length(dx), length(dy)); // how many points a pixel covers
	int2   a    = int2(floor(p));
	float2 t    = p - a;

	Ground_Cover cover;
	cover.detail = input.detail;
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

static const float WET = 0.45; // how much light wet sand reflects, compared to dry sand

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Sea_Point point = sea_point(f, input.relative);
	float3    light;
	float2    dx = ddx(input.at) * 2, dy = ddy(input.at) * 2; // here, for the same reason as `sea_point`

	// Where we look through the surface of the sea. We see its bottom further away.
	bool   is_sea  = input.shore < 0;
	float  through = is_sea ? hit_sea(f, input.relative) : -1;
	float3 surface = input.relative * (through > 0 ? min(through, 1) : 1);
	float2 place   = water_place(f, surface);
	float2 place_x = ddx(place), place_y = ddy(place);
	float  height_x = ddx(input.height), height_y = ddy(input.height);
	float  pixel   = min(length(place_x), length(place_y));

	if (!is_sea) {
		float3 normal = normalize(input.normal);
		float  slope  = acos(clamp(dot(normal, normalize(input.up)), -1, 1));

		// How much it faces the nearest pole: 1 is a wall facing north, in the northern hemisphere.
		float3 pole  = float3(0, 0, input.up.z > 0 ? 1 : -1);
		float  shade = dot(normal, normalize(pole - input.up * dot(pole, input.up)));

		Ground_Cover cover = cover_at(f, input, dx, dy);
		float water  = 0;
		float3 far   = satellite_color(f, point);
		float3 soft  = soft_color(f, input, far);

		Ground_Place on;
		on.relative = input.relative;
		on.origin   = constants.origin;
		on.at       = input.at * constants.quad;
		on.dx       = dx / 2 * constants.quad;
		on.dy       = dy / 2 * constants.quad;
		on.height   = input.height;
		on.height_x = height_x;
		on.height_y = height_y;
		on.axis_x   = normalize(input.axis_x);
		on.axis_y   = normalize(input.axis_y);
		on.up       = normalize(input.up);
		on.slope    = slope;
		on.shade    = shade;
		float3 color = ground_color(f, on, far, soft, real_color(f, input, soft), snow_line(f, point), cover, normal, water);

		// Sand next to the sea, darker where waves make it wet. Not in harbors.
		float town  = dot(cover.amounts, float4(cover.types == TOWN));
		float beach = smoothstep(16, 5, input.shore) * smoothstep(4, 1.5, input.height) * (1 - smoothstep(0.15, 0.35, slope)) * input.detail * (1 - town);
		if (beach > 0) {
			Ground_Sample s = sample_material(f, SAND, on.origin, on.at, on.dx, on.dy);
			color = lerp(color, sand() * s.color * lerp(WET, 1, smoothstep(1, 6, input.shore)), beach);
			water *= 1 - beach;
		}
		light = surface_light(f, color, input.relative, normal);
		if (water > 0) {
			float3 below = light_below(f, input.relative, 20, 0, false, point);
			light = lerp(light, water_light(f, input.relative, below, place, place_x, place_y, 0.35, 0, pixel), water);
		}
	} else {
		float3 bottom = sand() * lerp(WET, 1, smoothstep(0, -15, input.shore)); // the same as on land, where waves slide back over it
		light = light_below(f, surface, max(-input.height, 0), bottom, true, point);
		// Further than the surface with real waves (sea_surface.slang), we draw everything here.
		if (length(place) > f->sea->reach) {
			float foam = surf(f, surface, -input.shore, 1, pixel);
			light = water_light(f, surface, light, place, place_x, place_y, 1, foam, pixel);
		}
	}

	return float4(stored(f, through_air(f, light, input.relative)), 1);
}

// For shadows: how high it is, seen from above. See shadows.odin.
struct Height_Varyings {
	float4 position : SV_Position;
	float2 height   : HEIGHT;   // and how far the coast is
};

[shader("vertex")]
Height_Varyings height_vertex(uint index : SV_VulkanVertexID) {
	Varyings v = terrain_vertex(index, false);
	return { v.position, float2(dot(v.relative, constants.frame->local_up), v.shore) };
}

[shader("fragment")]
float2 height_fragment(Height_Varyings input) : SV_Target {
	return input.height;
}
