module ground_color;

import frame;
import noise;
import sea;
import ground_material;
import bindless;

// Linear albedos.
static const float3 SNOW = float3(0.8, 0.8, 0.85);
static const float3 FOREST_FLOOR = float3(0.05, 0.048, 0.024);

// Seasonal multipliers for the satellite albedo: darker and greener, or brighter and more yellow.
static const float3 FOREST = float3(0.55, 0.7, 0.6);
static const float3 DRY    = float3(1.5, 1.35, 1.15);

// Snow line in m, from the recent weather, see weather/snow.odin. For `map`, see `map_offset`.
public float snow_line(Frame_Constants *f, float2 map) {
	const int2 SIZE = int2(256, 128); // as in snow.odin
	float2 at   = float2((f->place.x + map.x + 180) / 360, (90 - f->place.y - map.y) / 180) * SIZE - 0.5;
	int2   low  = int2(floor(at));
	float2 part = at - low;
	float  line = 0;
	for (int i = 0; i < 4; i++) {
		int2   o = int2(i & 1, i >> 1);
		float2 w = lerp(1 - part, part, float2(o));
		line += f->snow[clamp(low.y + o.y, 0, SIZE.y - 1) * SIZE.x + ((low.x + o.x) & (SIZE.x - 1))] * w.x * w.y;
	}
	return line + f->snow_shift;
}

// Poleward component of the slope: 1 is a vertical wall facing north, in the northern hemisphere.
public float shade_at(float3 normal, float3 up) {
	float3 pole = float3(0, 0, up.z > 0 ? 1 : -1);
	return dot(normal, normalize(pole - up * dot(pole, up)));
}

/*
Snow cover, 0 to 1. The snow line varies with slope orientation and noise. At the equator orientation has no effect, as the Sun is near the zenith.
For `line` see `snow_line`, for `shade` see `shade_at`, and `patches` is ground_noise(1024).
*/
public float snow_amount_at(float line, float height, float shade, float sin_latitude, float patches) {
	return smoothstep(line - 100, line + 100, height + shade * 350 * abs(sin_latitude) + patches * 120);
}

// Global satellite albedo without snow, at a resolution of about 7 km.
public float3 satellite_color(Frame_Constants *f, Sea_Point point) {
	const float2 SIZE = float2(5400, 2700); // as in terrain/colors.odin
	float2 place  = f->place + point.map;
	float2 uv     = float2((place.x + 180) / 360, (90 - place.y) / 180);
	float  pixels = point.size / 7413; // pixel footprint in texels, in the north-south direction
	uv.y = clamp(uv.y, 0.5 / SIZE.y, 1 - 0.5 / SIZE.y); // prevents filtering across the poles
	return sample_texture_mipmap(f->colors, Sampler.Linear_Repeat, uv, log2(max(pixels, 1))).rgb;
}

// City brightness at night, 0 to 1.
public float satellite_lights(Frame_Constants *f, Sea_Point point) {
	const float2 SIZE = float2(13500, 6750); // as in terrain/colors.odin
	float2 place = f->place + point.map;
	float2 uv    = float2((place.x + 180) / 360, clamp((90 - place.y) / 180, 0.5 / SIZE.y, 1 - 0.5 / SIZE.y));
	return sample_texture_mipmap(f->city_lights, Sampler.Linear_Repeat, uv, log2(max(point.size / 2965, 1))).g;
}

// Land cover in the pixel footprint, see terrain/cover.odin.
public struct Ground_Cover {
	public uint4  types;   // the 4 nearest points
	public uint4  rocks;   // their rock types
	public float4 amounts; // their weights, with a sum of 1
	public float  detail;  // 0 where only satellite albedo is available, 1 where land cover is known
};

// Indexed by Rock in terrain/cover.odin.
static const uint   ROCK_TYPES = 3;
static const float3 ROCK_COLORS[ROCK_TYPES] = {
	float3(0.2, 0.19, 0.17), float3(0.066, 0.058, 0.05), float3(0.26, 0.14, 0.08), // common, basalt as measured on El Hierro, and sand in the Namib
};
static const uint ROCK_MATERIALS[ROCK_TYPES] = { ROCKS, ROCKS_VOLCANIC, SAND_DESERT };
static const uint BARE_MATERIALS[ROCK_TYPES] = { STONES, ROCKS_VOLCANIC, SAND_DESERT }; // on level ground: debris, the surface of lava flows, or dunes

float3 rock_color(Ground_Cover cover) {
	float3 color = 0;
	for (int i = 0; i < 4; i++) { color += ROCK_COLORS[min(cover.rocks[i], ROCK_TYPES - 1)] * cover.amounts[i]; }
	return color;
}

// A second material is only sampled at the boundary between two rock types.
Ground_Sample sample_rock(Frame_Constants *f, Ground_Cover cover, int2 origin, float2 at, float2 dx, float2 dy, bool rough) {
	uint  first = cover.rocks.x;
	bool4 same  = cover.rocks == first;
	Ground_Sample s = sample_material(f, ROCK_MATERIALS[min(first, ROCK_TYPES - 1)], origin, at, dx, dy, rough);
	if (all(same)) return s;
	uint  second = cover.rocks[!same.y ? 1 : !same.z ? 2 : 3];
	float part   = dot(cover.amounts, float4(!same));
	Ground_Sample t = sample_material(f, ROCK_MATERIALS[min(second, ROCK_TYPES - 1)], origin, at, dx, dy, rough);
	return mix_samples(s, t, part);
}

// Appearance of a land cover class.
struct Look {
	float3 color;
	uint   material;
	float  rock;  // rock visibility on steep slopes
	float  snow;  // snow visibility in winter
};

public static const uint TREES = 1, CROPS = 4, TOWN = 5, BARE = 6, WATER = 8, MANGROVES = 10;

// Indexed by Cover in terrain/cover.odin.
static const Look LOOKS[12] = {
	{ float3(0.09,  0.08,  0.04),  GRASSES,   1.0,  1.0  }, // unknown
	{ float3(0.022, 0.036, 0.013), SHRUBS,  0.35, 0.55 }, // trees
	{ float3(0.065, 0.062, 0.027), SHRUBS,  0.6,  0.85 }, // shrubs
	{ float3(0.075, 0.085, 0.034), GRASSES,   0.8,  1.0  }, // grass
	{ float3(0.09,  0.08,  0.04),  GRASSES,   0.8,  1.0  }, // crops: see `field_color`
	{ float3(0.12,  0.11,  0.1),   ASPHALTS, 0.5,  0.7  }, // built-up: from satellite
	{ float3(0.21,  0.185, 0.15),  STONES,  1.0,  1.0  }, // bare: see `rock_color` and BARE_MATERIALS
	{ SNOW,                        SNOWY,   0.8,  1.0  }, // snow
	{ float3(0.03,  0.04,  0.03),  GRASSES,   0.3,  0.0  }, // water: see `water_light`
	{ float3(0.05,  0.062, 0.026), GRASSES,   0.5,  1.0  }, // wetland
	{ float3(0.02,  0.036, 0.016), SHRUBS,  0.4,  1.0  }, // mangroves
	{ float3(0.1,   0.095, 0.055), SHRUBS,  0.9,  1.0  }, // moss
};

// A point on the terrain surface.
public struct Ground_Place {
	public float3 relative;           // camera-relative
	public int2   origin;             // tile origin, and position in the tile, in quads of 19 m. See ground_material.slang.
	public float2 at, dx, dy;         // with screen-space derivatives
	public float  height;             // m MSL
	public float  height_x, height_y; // screen-space derivatives
	public float3 axis_x, axis_y;     // horizontal directions of `at`
	public float3 up;
	public float  slope;              // slope angle in radians
	public float  patches;            // ground_noise(1024)
	public float  shade;              // -1 is facing the equator, 1 is facing the pole
};

// Per-field crop state: mostly ripe or harvested in summer, and partly green or plowed in winter.
float3 field_color(Frame_Constants *f, Ground_Place on, float summer, out uint material) {
	const float3 RIPE = float3(0.19, 0.15, 0.07), GREEN = float3(0.05, 0.075, 0.024), SOIL_COLOR = float3(0.115, 0.088, 0.055), HEDGE = float3(0.03, 0.04, 0.016);
	float2 bend  = float2(ground_waves(f, on.relative, 512), ground_waves(f, on.relative + float3(911, 353, 677), 512)) * 5;
	Field  field = field_at(on.origin, on.at, bend, max(length(on.dx), length(on.dy)));

	float  green = lerp(0.6, 0.35, summer); // fraction of the fields
	float  ripe  = 1 - lerp(0.1, 0.45, summer);
	bool   bare  = field.kind > green && field.kind < ripe;
	float3 color = field.kind < green ? GREEN : bare ? SOIL_COLOR : RIPE;
	color       *= (0.7 + 0.6 * field.shade) * (1 - 0.25 * field.track); // variation per field
	material     = bare ? SOIL : GRASSES;

	float3 average = GREEN * green + SOIL_COLOR * (ripe - green) + RIPE * (1 - ripe);
	color = lerp(color, HEDGE, field.edge);
	return lerp(average, color, field.visible);
}

// Visibility of the specular reflection of rough ground. At a distance it is part of the measured albedo.
public float specular_seen(Ground_Place on) { return smoothstep(3000, 1500, length(on.relative)); }

/*
Terrain albedo.

	satellite: result of `satellite_color`
	soft:      regional satellite albedo at low resolution
	real:      satellite albedo at high resolution, only in urban areas
	line:      result of `snow_line`
	cover:     land cover
	normal:    surface normal, perturbed by the normal map of the material
	water:     output, water fraction, which is shaded separately: see `water_light`
	orm:       output, see Ground_Sample
	shine:     output, specular intensity
*/
public float3 ground_color(
	Frame_Constants *f, Ground_Place on, float3 satellite, float3 soft, float3 real, float line, Ground_Cover cover,
	inout float3 normal, out float water, out float3 orm, out float shine
) {
	float patches = on.patches;
	float sin_latitude = on.up.z; /* sine of the latitude */
	water = 0;
	orm   = mean_orm(f, GRASSES);
	shine = 0;
	bool rough = specular_seen(on) > 0;

	float t_height = snow_amount_at(line, on.height, on.shade, sin_latitude, patches);
	float t_slope = smoothstep(0.4, 0.9, on.slope + patches * 0.06);

	/* the satellite albedo has a low resolution, so procedural detail is added */
	/* deserts have a higher ratio of red to green than other land (1.6 in the Sahara, 1.25 in Montserrat), or */
	/* a higher albedo. As there is no vegetation, only the brightness is varied. */
	float  redness = satellite.r / max(satellite.g, 0.001);
	float  lush    = (1 - smoothstep(1.3, 1.55, redness)) * (1 - smoothstep(0.12, 0.3, satellite.g));
	float3 forest = lerp(0.8, FOREST, lush);
	float3 dry    = lerp(1.15, DRY, lush);
	float3 plants = satellite * lerp(1, patches > 0 ? dry : forest, saturate(abs(patches)));

	/* blend of the materials of up to 4 land cover classes */
	float  rock_amount = 1, snow_amount = 1, ground_height = 0.5;
	float2 bumps = 0;
	float  known = cover.detail * (1 - dot(cover.amounts, float4(cover.types == 0)));
	if (known > 0) {
		float  summer = 0.5 - 0.5 * f->season * sign(sin_latitude);
		float3 color = 0, sum_orm = 0;
		float  rock = 0, snow = 0, total = 0;
		ground_height = 0;
		for (int i = 0; i < 4; i++) {
			/* merge points with the same class */
			uint  type   = cover.types[i];
			float amount = dot(cover.amounts, float4(cover.types == type));
			bool  done   = amount < 0.02;
			for (int j = 0; j < i; j++) { done = done || cover.types[j] == type; }
			if (done) continue;
			if (type == WATER) { water += amount; }

			Look   look     = LOOKS[min(type, 11)];
			uint   material = look.material;
			float3 own      = look.color;
			float  white    = look.snow;
			if (type == TREES || type == MANGROVES) {
				/* forest floor. Converges to the canopy color with distance, as the tree density decreases. */
				float away = f->tree_reach > 0 ? length(on.relative) / f->tree_reach : 1;
				float far  = smoothstep(0.1, 0.45, away);
				own   = lerp(FOREST_FLOOR, own, far);
				white = lerp(0.9, white, far);
			}
			if (type == BARE)  { own = rock_color(cover); material = BARE_MATERIALS[min(cover.rocks[i], ROCK_TYPES - 1)]; }
			if (type == CROPS) { own = field_color(f, on, summer, material); }
			own = type == TOWN ? lerp(own, real, 0.9) : lerp(own, soft, f->tint * (type == CROPS ? 0.6 : 1));

			/* height-based blending, for a sharper transition */
			Ground_Sample s = sample_material(f, material, on.origin, on.at, on.dx, on.dy, rough);
			float w = amount * (amount < 0.98 ? 0.1 + s.height * s.height * 2 : 1);
			color += own * s.color * w;
			bumps += s.slope * w * (type == TOWN ? 0.3 : 1);
			ground_height += s.height * w;
			sum_orm += s.orm * w;
			shine   += material_shine(material) * w;
			rock  += look.rock * w;
			snow  += white * w;
			total += w;
		}
		color /= total;
		bumps *= known / total;
		ground_height /= total;
		orm    = lerp(orm, sum_orm / total, known);
		shine *= known / total;
		plants      = lerp(plants, color * (1 + patches * 0.25), known);
		rock_amount = lerp(1, rock / total, known);
		snow_amount = lerp(1, snow / total, known);
		/* terrain shadows can be misclassified as water, so it is limited to gentle slopes */
		water       = smoothstep(0.35, 0.65, water) * cover.detail * (1 - smoothstep(0.15, 0.3, on.slope));
	}
	float3 bumped = normal - on.axis_x * bumps.x - on.axis_y * bumps.y;

	/* rock, with a lateral projection on steep slopes to prevent stretching */
	float  t_rock = t_slope * rock_amount;
	float3 color  = plants;
	if (t_rock > 0) {
		float  steep = smoothstep(0.75, 0.55, dot(normal, on.up)) * cover.detail;
		float  x = dot(normal, on.axis_x), y = dot(normal, on.axis_y);
		bool   along_y = abs(x) > abs(y); /* horizontal direction along the slope */
		float3 rock_normal = 0;
		Ground_Sample s = no_sample();
		if (steep < 1) {
			Ground_Sample top = sample_rock(f, cover, on.origin, on.at, on.dx, on.dy, rough);
			rock_normal = -(on.axis_x * top.slope.x + on.axis_y * top.slope.y) * (1 - steep);
			add_sample(s, top, 1 - steep);
		}
		if (steep > 0) {
			const float QUAD = 19.09; /* m */
			float2 at = float2(along_y ? on.at.y : on.at.x, -on.height / QUAD);
			float2 dx = float2(along_y ? on.dx.y : on.dx.x, -on.height_x / QUAD), dy = float2(along_y ? on.dy.y : on.dy.x, -on.height_y / QUAD);
			Ground_Sample side = sample_rock(f, cover, int2(along_y ? on.origin.y : on.origin.x, 0), at, dx, dy, rough);
			rock_normal -= ((along_y ? on.axis_y : on.axis_x) * side.slope.x - on.up * side.slope.y) * steep;
			add_sample(s, side, steep);
		}
		/* tinted with the surrounding albedo */
		float3 tinted = lerp(rock_color(cover), soft, 0.5) * lerp(1, s.color, cover.detail);
		float  sharp = smoothstep(0.35, 0.65, t_rock + (s.height - 0.5) * 0.5);
		t_rock = lerp(t_rock, sharp, cover.detail);
		color  = lerp(color, tinted, t_rock);
		bumped = lerp(bumped, normal + rock_normal * cover.detail, t_rock);
		ground_height = lerp(ground_height, s.height, t_rock);
		orm   = lerp(orm, s.orm, t_rock);
		shine = lerp(shine, LOOSE_SHINE, t_rock);
	}

	/* snow accumulates in depressions, and slides off steep slopes */
	float t_snow = t_height * snow_amount * (1 - t_slope * rock_amount);
	if (t_snow > 0) {
		t_snow = lerp(t_snow, smoothstep(0.3, 0.7, t_snow + (0.5 - ground_height) * 0.4), cover.detail);
		Ground_Sample s = sample_material(f, SNOWY, on.origin, on.at, on.dx, on.dy, rough);
		color  = lerp(color, SNOW * lerp(1, s.color, cover.detail), t_snow);
		bumped = lerp(bumped, normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * cover.detail, t_snow);
		orm    = lerp(orm, s.orm, t_snow);
		shine  = lerp(shine, LOOSE_SHINE, t_snow);
	}
	normal = normalize(bumped);
	return color;
}
