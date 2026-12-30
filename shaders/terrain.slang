/*
Terrain tiles. Vertices are generated in the vertex shader from a height buffer.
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
	float3           center; // camera-relative
	float            switch_distance; // distance below which `parent` is replaced by its 4 children, including this tile
	Terrain_Tile    *parent;
	int2             corner; // of this tile in the parent, in quads of this tile
	int2             origin; // tile origin, in quads of 19 m. See UNIT_LEVEL in ground.odin.
	float            quad;   // size of a quad of this tile, in quads of 19 m
	float            soft_scale;
	float2           soft_colors; // offset of the low-resolution albedo in `tile_colors`, as in Terrain_Tile
	float2           real_colors; // offset of the high-resolution albedo
	float            real_scale;  // scale to the tile that contains it, also for the roads
	float2           road_corner;
	Road_Tile       *roads;       // or null
};
[[vk::push_constant]] ConstantBuffer<Terrain_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // camera-relative
	float3 normal   : NORMAL;
	float3 up       : UP;
	float  height   : HEIGHT;
	float2 at       : AT;       // position in the tile, 0 to QUADS
	float  detail   : DETAIL;
	float  shore    : SHORE;    // m, signed distance to the coastline, negative in the sea
	float3 axis_x   : AXIS_X;   // horizontal directions of `at`
	float3 axis_y   : AXIS_Y;
	float  change   : CHANGE;   // geomorphing factor towards the parent, 0 to 1
	float  cliff    : CLIFF;    // 0 at beaches to 1 at rocky coasts
};

/*
Bathymetry is not available, so the depth is estimated from the distance to the coast and the coast type: gradual at beaches, and several meters
immediately at cliffs. The bottom is not visible below 11 m.
*/
float depth_at(float shore, float cliff) {
	float offshore = max(-shore, 0);
	return min(offshore * 0.06 + cliff * 5 * (1 - exp(-offshore)) * exp(-offshore / 60), 13);
}

/*
Geometry of the sea floor. At steep coasts it must be steep as well, as the terrain would otherwise intersect the water surface at the wrong position.
Only for the mesh: for shading, it would result in dark artifacts.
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

// Height of the parent at `at`. It has half of the sample density, so the other samples are interpolated from 2 or 4 of its samples.
float parent_height(int2 at, float otherwise) {
	at += constants.corner;
	int2 a = at >> 1, b = (at + 1) >> 1;
	Terrain_Tile *p = constants.parent;
	return (height_or(p, a, otherwise) + height_or(p, int2(b.x, a.y), otherwise) + height_or(p, int2(a.x, b.y), otherwise) + height_or(p, b, otherwise)) / 4;
}

Varyings terrain_vertex(uint index, bool below_water) {
	Terrain_Tile *tile = constants.tile;

	// The surface vertices are followed by those of the skirt.
	bool is_skirt = index >= SAMPLES * SAMPLES;
	if (is_skirt) { index -= SAMPLES * SAMPLES; }
	int2 at = int2(index % SAMPLES, index / SAMPLES);

	Varyings output;
	if (sample(tile, at) == NO_DATA) {
		// Triangles with NaN vertices are discarded by the rasterizer.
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

	// Tangents along x and y. The normal is their cross product.
	float3 step_x = place.step_x, step_y = place.step_y;
	// Corrects the linear interpolation between reference positions, which would be visible in the shading of large, curved tiles.
	step_x -= up * dot(step_x, up);
	step_y -= up * dot(step_y, up);
	output.axis_x = step_x / tile->spacing;
	output.axis_y = step_y / tile->spacing;
	float2 slope;
	slope.x = (height_or(tile, at + int2(1, 0), height) - height_or(tile, at - int2(1, 0), height)) / 2;
	slope.y = (height_or(tile, at + int2(0, 1), height) - height_or(tile, at - int2(0, 1), height)) / 2;

	// Geomorphing towards the parent before the LOD switch, to prevent popping.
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

uint cover_cell(int2 at) { return cover_cell(constants.tile, at); }

// Satellite albedo from the tile atlas. See Tile_Colors in terrain/colors.odin.
float3 tile_color(Frame_Constants *f, float2 at) {
	const float2 SIZE = 260 * 32; // as in ground.odin
	return sample_texture_mipmap(f->tile_colors, Sampler.Linear_Clamp, (at + BORDER + 0.5) / SIZE, 0).rgb / 2;
}

// Low resolution, available in the entire region. `far` is the global albedo.
float3 soft_color(Frame_Constants *f, Varyings input, float3 far) {
	if (constants.soft_colors.x < 0) return far;
	float3 color = tile_color(f, constants.soft_colors + input.at * constants.soft_scale);
	return lerp(far, color, input.detail * saturate(dot(color, 1) * 200)); // black marks missing data
}

// High resolution, only around urban areas. Falls back to `soft`.
float3 real_color(Frame_Constants *f, Varyings input, float3 soft) {
	Terrain_Tile *parent = constants.parent;
	if (constants.real_colors.x < 0) return soft;
	float3 color = tile_color(f, constants.real_colors + input.at * constants.real_scale);
	if (input.change > 0 && constants.real_scale == 1) { // otherwise the parent uses the same data
		color = lerp(color, parent->colors.x >= 0 ? tile_color(f, parent->colors + (input.at + constants.corner) / 2) : soft, input.change);
	}
	return lerp(soft, color, input.detail * saturate(dot(color, 1) * 200));
}

/*
Land cover at this position: the 4 nearest samples with their weights.

Samples have a spacing of 10 m or more, which would be visible as squares up close. The lookup position is therefore perturbed by smooth noise, which
results in irregular boundaries.

At a distance the footprint covers many samples, so 4 samples distributed over it are used, to prevent aliasing.
*/
Ground_Cover cover_at(Frame_Constants *f, Varyings input, float2 dx, float2 dy) {
	float2 wave = float2(ground_noise(f, input.relative, 32), ground_noise(f, input.relative + float3(911, 353, 677), 32));
	float2 p    = input.at * 2 + wave * 0.7;
	float  size = max(length(dx), length(dy)); // footprint in samples
	int2   a    = int2(floor(p));
	float2 t    = p - a;

	Ground_Cover cover;
	cover.detail = input.detail;
	if (size > 1) {
		uint4 cells   = uint4(
			cover_cell(int2(round(p + dx * 0.375 + dy * 0.125))), cover_cell(int2(round(p - dx * 0.125 + dy * 0.375))),
			cover_cell(int2(round(p - dx * 0.375 - dy * 0.125))), cover_cell(int2(round(p + dx * 0.125 - dy * 0.375))));
		cover.types   = cells & 0xF;
		cover.rocks   = cells >> 4;
		cover.amounts = 0.25;
		return cover;
	}
	uint4 cells   = uint4(cover_cell(a), cover_cell(a + int2(1, 0)), cover_cell(a + int2(0, 1)), cover_cell(a + int2(1, 1)));
	cover.types   = cells & 0xF;
	cover.rocks   = cells >> 4;
	cover.amounts = float4((1 - t.x) * (1 - t.y), t.x * (1 - t.y), (1 - t.x) * t.y, t.x * t.y);

	// Increases the weight of the dominant class, for transitions of a few meters.
	float4 together;
	for (int i = 0; i < 4; i++) { together[i] = dot(cover.amounts, float4(cover.types == cover.types[i])); }
	cover.amounts *= together * together;
	cover.amounts /= dot(cover.amounts, 1);
	return cover;
}

// Procedural lamps at random positions, one per cell of this many quads, or fewer where `bright` is below that of a city. The value is also the mean
// brightness.
float3 lamps_in_squares(float2 at, float size, uint seed, float bright) {
	const float WIDTH = 0.065; // radius of the light relative to the cell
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
	float  light  = bright / part * exp(-dot(from, from) / (2 * WIDTH * WIDTH)) / (2 * PI * WIDTH * WIDTH) * 5 * square_ * square_; // a small number of lamps provides most of the light
	return light * lerp(CITY_COLOR, random.z < 0.3 ? ORANGE_LAMP : WHITE_LAMP, 0.8);
}

// Two rotated layers, to hide the grid.
float3 lamps_of_size(float2 at, float size, float bright) {
	const float2 TURN = float2(0.8, 0.6);
	float2 turned = float2(dot(at, TURN), dot(at, float2(-TURN.y, TURN.x)));
	return (lamps_in_squares(at, size, 1, bright) + lamps_in_squares(turned, size * 0.77, 2, bright)) / 2;
}

// At a distance, each lamp represents 4, 16 and so on, which keeps their size above a pixel and prevents flicker. `pixel` is in m.
float3 made_up_lamps(Ground_Place on, float pixel, float bright) {
	if (bright < 0.01) return 0;
	const float NEAREST = 3; // quads of 19 m
	float larger = max(log2(pixel * 9 / (19 * NEAREST)), 0);
	if (larger > 6) return CITY_COLOR * bright; // the night lights map has a sufficient resolution
	float2 at    = float2(on.origin) + on.at;
	float  size  = NEAREST * exp2(floor(larger));
	float3 light = lerp(lamps_of_size(at, size, bright), lamps_of_size(at, size * 2, bright), frac(larger));
	return lerp(light, CITY_COLOR * bright, smoothstep(3.5, 6, larger));
}

float3 wet_rock() { return float3(0.06, 0.057, 0.05); }
static const float WET = 0.45; // albedo of wet sand relative to dry sand

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Sea_Point point = sea_point(f, input.relative);
	float4    light;
	float2    dx = ddx(input.at) * 2, dy = ddy(input.at) * 2; // unconditional, for the same reason as in `sea_point`

	// Refraction at the sea surface is approximated by extending the ray to the bottom.
	bool   is_sea  = input.shore < 0 && input.height < 0.3; // cliff triangles don't end exactly at the coastline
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
		float3 orm;
		float  shine;
		float3 color = ground_color(f, on, far, soft, real_color(f, input, soft), snow_line(f, point.map), cover, normal, water, orm, shine);

		// Beach sand, with a lower albedo in the swash zone. Omitted in harbors.
		float town  = dot(cover.amounts, float4(cover.types == TOWN));
		float beach = smoothstep(16, 5, input.shore) * smoothstep(4, 1.5, input.height) * (1 - smoothstep(0.15, 0.35, slope)) * input.detail * (1 - town) * (1 - input.cliff);
		if (beach > 0) {
			Ground_Sample s = sample_material(f, SAND, on.origin, on.at, on.dx, on.dy);
			color = lerp(color, sand() * s.color * lerp(WET, 1, smoothstep(1, 6, input.shore)), beach);
			orm   = lerp(orm, s.orm, beach);
			shine = lerp(shine, LOOSE_SHINE, beach);
			water *= 1 - beach;
		}
		// Wet rock at the base of cliffs.
		color *= lerp(1, 0.5, smoothstep(1.6, 0.4, input.height) * smoothstep(12, 6, input.shore) * input.cliff);

		float detailed = cover.detail * specular_seen(on);
		shine *= detailed;
		Surface surface = { diffuse_part(color, shine), normal, orm.y, shine, orm.z, lerp(1, orm.x, detailed) };
		if (constants.roads != nullptr) {
			float size = constants.real_scale / constants.quad; // `on` uses quads of 19 m
			Paved_Here paved = paved_at(constants.roads, constants.road_corner + input.at * constants.real_scale, on.dx * size, on.dy * size, constants.real_scale == 1 ? input.change : 0);
			add_roads(f, paved, normalize(input.normal), on, surface, water, town);
		}
		light = surface_light(f, surface, input.relative);
		// Without road data, only the night lights map is available. Up close its resolution is insufficient, so procedural lamps are added.
		float dark = lamps_on(f, on.up, 0.5);
		dark *= lerp(1, lamps_end(f, length(input.relative)), input.detail); // inside a region, only beyond the range of individual lamps
		dark *= smoothstep(0.2, 0.08, slope); // at a resolution of 3 km, valley lights extend to the surrounding slopes
		if (dark > 0) {
			float3 cities = made_up_lamps(on, point.size, satellite_lights(f, point)) * (STREET_LIGHT / PI) * dark;
			light.a   *= dot(light.rgb, 1) / max(dot(light.rgb + cities, 1), 1e-20);
			light.rgb += cities;
		}
		if (water > 0) {
			float3 below = light_below(f, input.relative, 20, 0, false, point);
			light = lerp(light, float4(water_light(f, input.relative, below, place, place_x, place_y, 0.35, 0, pixel), 0), water);
		}
	} else {
		float3 bottom = sand() * lerp(WET, 1, smoothstep(0, -15, input.shore)); // consistent with the wet sand on land
		bottom = lerp(bottom, wet_rock(), input.cliff);
		light = float4(light_below(f, surface, depth_at(input.shore, input.cliff), bottom, true, point), 0);
		// Beyond the extent of the displaced mesh (sea_surface.slang), all water components are shaded here.
		if (length(place) > f->sea->reach) {
			float foam = surf(f, surface, -input.shore, 1, input.cliff, pixel);
			light.rgb = water_light(f, surface, light.rgb, place, place_x, place_y, 1, foam, pixel);
		}
	}

	return stored(f, through_air(air_until(f, input.relative), light));
}

// Top-view height map for shadows, see shadows.odin.
struct Height_Varyings {
	float4 position : SV_Position;
	float2 height   : HEIGHT;   // and signed distance to the coastline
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
