/*
One tile of terrain. The game writes heights to a buffer, and the vertex shader makes the surface out of them.
*/
import numbers;
import frame;
import exposure;
import atmosphere;
import sea;
import tile;
import ground_color;
import ground_material;
import noise;
import waves;
import bindless;
import road_surface;
import lamps;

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
	float2           real_colors; // and those with details
	float            real_scale;  // also for the roads
	float2           road_corner;
	Road_Tile       *roads;       // null if there are none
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
	float  cliff    : CLIFF;    // from 0 at a beach to 1 at a coast of rock
};

/*
Nobody measured the bottom of the sea for us, so it depends on how far the coast is, and on what that looks like: next to a beach the water
slowly gets deeper, and next to a cliff it's a few meters deep at once. Below 11 m you can't see it anyway.
*/
float depth_at(float shore, float cliff) {
	float offshore = max(-shore, 0);
	return min(offshore * 0.06 + cliff * 5 * (1 - exp(-offshore)) * exp(-offshore / 60), 13);
}

/*
The shape of the bottom. Where the coast is steep, the bottom next to it must be too, or the terrain would come out of the water at the
wrong place. That is only about triangles, so don't use this for the color of the water: it would show dark holes.
*/
float bottom_at(Terrain_Tile *tile, int2 at, float shore, float cliff) {
	float depth = depth_at(shore, cliff);
	if (shore > -1.5 * tile->spacing && all(at >= 0) && all(at <= QUADS)) {
		float slope = 0, count = 0;
		for (int i = 0; i < 4; i++) {
			int2  n    = at + int2(i == 0 ? 1 : i == 1 ? -1 : 0, i == 2 ? 1 : i == 3 ? -1 : 0);
			float land = shore_at(tile, n);
			uint  s    = sample(tile, n);
			if (land < 0 || s == NO_DATA) continue;
			slope += clamp((tile->height_offset + tile->height_scale * s) / land, 0.01, 4);
			count += 1;
		}
		if (count > 0) depth = max(depth, -shore * slope / count);
	}
	return -min(depth, 13);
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

	Tile_Place place = tile_place(tile, at);
	float3     up    = place.up;
	float height = height_or(tile, at, 0);
	float shore  = shore_at(tile, at);
	float cliff  = cliff_at(tile, at);
	float drop   = is_skirt ? tile->skirt : 0;

	// How the surface moves for one step in x and y. The normal is at right angles to both.
	float3 step_x = place.step_x, step_y = place.step_y;
	// Those are straight lines between the points. Without this, light would show the cells on large, curved tiles.
	step_x -= up * dot(step_x, up);
	step_y -= up * dot(step_y, up);
	output.axis_x = step_x / tile->spacing;
	output.axis_y = step_y / tile->spacing;
	float2 slope;
	slope.x = (height_or(tile, at + int2(1, 0), height) - height_or(tile, at - int2(1, 0), height)) / 2;
	slope.y = (height_or(tile, at + int2(0, 1), height) - height_or(tile, at - int2(0, 1), height)) / 2;

	// Become like the parent before it takes our place, or mountains would jump.
	float change = smoothstep(0.7, 1, length(constants.center + place.position) / constants.switch_distance);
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
		cliff  = lerp(cliff, cliff_at(constants.parent, p / 2.0), change);
	}
	if (below_water && shore < 0) height = min(bottom_at(tile, at, shore, cliff), 0);
	step_x += up * slope.x;
	step_y += up * slope.y;

	output.relative = constants.center + place.position + up * (height - drop);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = normalize(cross(step_x, step_y));
	output.up       = up;
	output.height   = height;
	output.at       = at;
	output.detail   = place.detail;
	output.shore    = shore;
	output.change   = change;
	output.cliff    = cliff;
	return output;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) { return terrain_vertex(index, true); }

uint cover_type(int2 at) { return cover_type(constants.tile, at); }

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
	Terrain_Tile *parent = constants.parent;
	if (constants.real_colors.x < 0) return soft;
	float3 color = tile_color(f, constants.real_colors + input.at * constants.real_scale);
	if (input.change > 0 && constants.real_scale == 1) { // otherwise the parent has the same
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

// Puts the roads on top of the ground.
void add_roads(Frame_Constants *f, Varyings input, Ground_Place on, inout Surface surface, inout float water, float town) {
	float2    at   = constants.road_corner + input.at * constants.real_scale;
	float     size = constants.real_scale / constants.quad; // `on` counts in quads of 19 m
	Road_Here road = road_at(constants.roads, at, on.dx * size, on.dy * size, constants.real_scale == 1 ? input.change : 0);
	if (road.cover == 0 && road.sides == 0) return;
	Road_Look look = road_look(f, road, on.patches, input.relative);

	// Next to it: a sidewalk in towns, and gravel elsewhere.
	surface.color = lerp(surface.color, lerp(float3(0.13, 0.115, 0.085), float3(0.17, 0.165, 0.155), town), road.sides * 0.6);

	// Its stones, if we are close enough to see them.
	const uint MATERIALS[5] = { ASPHALTS, ASPHALTS, ASPHALTS, STONES, SOIL };
	float3 color  = look.color, normal = normalize(input.normal);
	float  close  = smoothstep(200, 100, length(input.relative));
	if (close > 0) {
		Ground_Sample s = sample_material(f, MATERIALS[look.surface], on.origin, on.at, on.dx, on.dy);
		color *= lerp(1, s.color, close);
		normal = normalize(normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * close * 0.7);
	}
	surface.color     = lerp(surface.color, color, road.cover);
	surface.normal    = normalize(lerp(surface.normal, normal, road.cover));
	surface.roughness = look.roughness;
	surface.shine     = road.cover;
	water *= 1 - road.cover;
}

// Lamps at random places, one in each square of this many quads, or less where a place isn't as `bright` as a city. That is also the average.
float3 lamps_in_squares(float2 at, float size, uint seed, float bright) {
	const float WIDTH = 0.065; // of the light around each, compared to the square
	at /= size;
	float2 square = floor(at);
	uint3  v      = uint3(int3(int2(square), int(seed))) * 1664525u + 1013904223u; // PCG, as in air.slang
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	v ^= v >> 16;
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	float3 random = float3(v >> 8) / 16777216.0;
	float2 from   = at - square - lerp(0.2, 0.8, random.xy);
	float  strong = frac(random.z * 16), square_ = strong * strong;
	float  part   = saturate(bright * 1.5);
	if (frac(random.z * 256) >= part) return 0;
	float  light  = bright / part * exp(-dot(from, from) / (2 * WIDTH * WIDTH)) / (2 * PI * WIDTH * WIDTH) * 5 * square_ * square_; // a few give most of the light
	return light * lerp(CITY_COLOR, random.z < 0.3 ? ORANGE_LAMP : WHITE_LAMP, 0.8);
}

// Two of those that are turned, or you would see the squares.
float3 lamps_of_size(float2 at, float size, float bright) {
	const float2 TURN = float2(0.8, 0.6);
	float2 turned = float2(dot(at, TURN), dot(at, float2(-TURN.y, TURN.x)));
	return (lamps_in_squares(at, size, 1, bright) + lamps_in_squares(turned, size * 0.77, 2, bright)) / 2;
}

// From further away one lamp stands for 4, 16 and so on, so they never get smaller than a pixel and don't flicker. `pixel` is in m.
float3 made_up_lamps(Ground_Place on, float pixel, float bright) {
	if (bright < 0.01) return 0;
	const float NEAREST = 3; // quads of 19 m
	float larger = max(log2(pixel * 9 / (19 * NEAREST)), 0);
	if (larger > 6) return CITY_COLOR * bright; // the satellite sees more than we could make up
	float2 at    = float2(on.origin) + on.at;
	float  size  = NEAREST * exp2(floor(larger));
	float3 light = lerp(lamps_of_size(at, size, bright), lamps_of_size(at, size * 2, bright), frac(larger));
	return lerp(light, CITY_COLOR * bright, smoothstep(3.5, 6, larger));
}

float3 wet_rock() { return float3(0.06, 0.057, 0.05); }
static const float WET = 0.45; // how much light wet sand reflects, compared to dry sand

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Sea_Point point = sea_point(f, input.relative);
	float4    light;
	float2    dx = ddx(input.at) * 2, dy = ddy(input.at) * 2; // here, for the same reason as `sea_point`

	// Where we look through the surface of the sea. We see its bottom further away.
	bool   is_sea  = input.shore < 0 && input.height < 0.3; // the triangles of a cliff don't end exactly at the coast
	float  through = is_sea ? hit_sea(f, input.relative) : -1;
	float3 surface = input.relative * (through > 0 ? min(through, 1) : 1);
	float2 place   = water_place(f, surface);
	float2 place_x = ddx(place), place_y = ddy(place);
	float  height_x = ddx(input.height), height_y = ddy(input.height);
	float  pixel   = min(length(place_x), length(place_y));

	if (!is_sea) {
		float3 normal = normalize(input.normal);
		float  slope  = acos(clamp(dot(normal, normalize(input.up)), -1, 1));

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
		on.shade    = shade_at(normal, input.up);
		on.patches  = ground_noise(f, input.relative, 1024);
		float3 color = ground_color(f, on, far, soft, real_color(f, input, soft), snow_line(f, point.map), cover, normal, water);

		// Sand next to the sea, darker where waves make it wet. Not in harbors.
		float town  = dot(cover.amounts, float4(cover.types == TOWN));
		float beach = smoothstep(16, 5, input.shore) * smoothstep(4, 1.5, input.height) * (1 - smoothstep(0.15, 0.35, slope)) * input.detail * (1 - town) * (1 - input.cliff);
		if (beach > 0) {
			Ground_Sample s = sample_material(f, SAND, on.origin, on.at, on.dx, on.dy);
			color = lerp(color, sand() * s.color * lerp(WET, 1, smoothstep(1, 6, input.shore)), beach);
			water *= 1 - beach;
		}
		// Waves keep the foot of a cliff wet.
		color *= lerp(1, 0.5, smoothstep(1.6, 0.4, input.height) * smoothstep(12, 6, input.shore) * input.cliff);

		Surface surface = { color, normal, 1, 0 };
		if (constants.roads != nullptr) { add_roads(f, input, on, surface, water, dot(cover.amounts, float4(cover.types == TOWN))); }
		light = surface_light(f, surface, input.relative);
		// Where we have no streets, there are only the lights that a satellite saw. Up close those are too blurry, so we make up lamps.
		float dark = lamps_on(f, on.up, 0.5);
		dark *= lerp(1, lamps_end(f, length(input.relative)), input.detail); // in a region, only behind the last real lamps
		dark *= smoothstep(0.2, 0.08, slope); // its pixels are 3 km wide, so the lights of a valley reach up the mountains around it
		if (dark > 0) {
			float3 cities = made_up_lamps(on, point.size, satellite_lights(f, point)) * (CITY_LIGHT / PI) * dark;
			light.a   *= dot(light.rgb, 1) / max(dot(light.rgb + cities, 1), 1e-20);
			light.rgb += cities;
		}
		if (water > 0) {
			float3 below = light_below(f, input.relative, 20, 0, false, point);
			light = lerp(light, float4(water_light(f, input.relative, below, place, place_x, place_y, 0.35, 0, pixel), 0), water);
		}
	} else {
		float3 bottom = sand() * lerp(WET, 1, smoothstep(0, -15, input.shore)); // the same as on land, where waves slide back over it
		bottom = lerp(bottom, wet_rock(), input.cliff);
		light = float4(light_below(f, surface, depth_at(input.shore, input.cliff), bottom, true, point), 0);
		// Further than the surface with real waves (sea_surface.slang), we draw everything here.
		if (length(place) > f->sea->reach) {
			float foam = surf(f, surface, -input.shore, 1, input.cliff, pixel);
			light.rgb = water_light(f, surface, light.rgb, place, place_x, place_y, 1, foam, pixel);
		}
	}

	return stored(f, through_air(air_until(f, input.relative), light));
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
