module ground_color;

import frame;
import noise;
import sea;
import ground_material;
import bindless;

// Linear colors: half as much light is 0.5, which looks quite bright.
static const float3 ROCK = float3(0.2, 0.19, 0.17);
static const float3 SNOW = float3(0.8, 0.8, 0.85);
static const float3 FOREST_FLOOR = float3(0.05, 0.048, 0.024);

// These multiply the color from the satellite: darker and greener, or brighter and more yellow.
static const float3 FOREST = float3(0.55, 0.7, 0.6);
static const float3 DRY    = float3(1.5, 1.35, 1.15);

// The height above which there is snow, in meters. It comes from the weather of the last days, see weather/snow.odin. For `map`, see `map_offset`.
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

// How much the ground faces the nearest pole: 1 is a wall facing north, in the northern hemisphere.
public float shade_at(float3 normal, float3 up) {
	float3 pole = float3(0, 0, up.z > 0 ? 1 : -1);
	return dot(normal, normalize(pole - up * dot(pole, up)));
}

/*
How much snow there is, from 0 to 1. No snow line is perfectly level: it's lower in the shade, and a bit random. At the equator the Sun is
overhead, so no side is in the shade. For `line` see `snow_line`, for `shade` see `shade_at`, and `patches` is ground_noise(1024).
*/
public float snow_amount_at(float line, float height, float shade, float sin_latitude, float patches) {
	return smoothstep(line - 100, line + 100, height + shade * 350 * abs(sin_latitude) + patches * 120);
}

// What the land around here looks like from space, without snow. One pixel of it is about 7 km.
public float3 satellite_color(Frame_Constants *f, Sea_Point point) {
	const float2 SIZE = float2(5400, 2700); // as in terrain/colors.odin
	float2 place  = f->place + point.map;
	float2 uv     = float2((place.x + 180) / 360, (90 - place.y) / 180);
	float  pixels = point.size / 7413; // meters per pixel of the image, from north to south
	uv.y = clamp(uv.y, 0.5 / SIZE.y, 1 - 0.5 / SIZE.y); // don't mix the north pole with the south pole
	return sample_texture_mipmap(f->colors, Sampler.Linear_Repeat, uv, log2(max(pixels, 1))).rgb;
}

// How bright cities are at night, from 0 to 1.
public float satellite_lights(Frame_Constants *f, Sea_Point point) {
	const float2 SIZE = float2(13500, 6750); // as in terrain/colors.odin
	float2 place = f->place + point.map;
	float2 uv    = float2((place.x + 180) / 360, clamp((90 - place.y) / 180, 0.5 / SIZE.y, 1 - 0.5 / SIZE.y));
	return sample_texture_mipmap(f->city_lights, Sampler.Linear_Repeat, uv, log2(max(point.size / 2965, 1))).g;
}

// What is on the ground around a pixel. See terrain/cover.odin.
public struct Ground_Cover {
	public uint4  types;   // the 4 closest points
	public float4 amounts; // of each of them, 1 together
	public float  detail;  // 0 where we only know what the satellite sees, 1 where we know the types
};

// How each type looks.
struct Look {
	float3 color;
	uint   material;
	float  rock;  // how much rock shows where it's steep
	float  snow;  // how white it gets in winter
};

public static const uint TREES = 1, CROPS = 4, TOWN = 5, WATER = 8, MANGROVES = 10;

// In the order of Cover in terrain/cover.odin.
static const Look LOOKS[12] = {
	{ float3(0.09,  0.08,  0.04),  GRASSES,   1.0,  1.0  }, // unknown
	{ float3(0.022, 0.036, 0.013), SHRUBS,  0.35, 0.55 }, // trees
	{ float3(0.065, 0.062, 0.027), SHRUBS,  0.6,  0.85 }, // shrubs
	{ float3(0.075, 0.085, 0.034), GRASSES,   0.8,  1.0  }, // grass
	{ float3(0.09,  0.08,  0.04),  GRASSES,   0.8,  1.0  }, // crops: see `field_color`
	{ float3(0.12,  0.11,  0.1),   ASPHALTS, 0.5,  0.7  }, // town: from the satellite
	{ float3(0.21,  0.185, 0.15),  STONES,  1.0,  1.0  }, // bare
	{ SNOW,                        SNOWY,   0.8,  1.0  }, // snow
	{ float3(0.03,  0.04,  0.03),  GRASSES,   0.3,  0.0  }, // water: see `water_light`
	{ float3(0.05,  0.062, 0.026), GRASSES,   0.5,  1.0  }, // wetland
	{ float3(0.02,  0.036, 0.016), SHRUBS,  0.4,  1.0  }, // mangroves
	{ float3(0.1,   0.095, 0.055), SHRUBS,  0.9,  1.0  }, // moss
};

// A place on the ground.
public struct Ground_Place {
	public float3 relative;           // to the camera
	public int2   origin;             // of the tile, and where we are in it, in quads of 19 m. See ground_material.slang.
	public float2 at, dx, dy;         // and how much that changes to the next pixel
	public float  height;             // meters above the sea
	public float  height_x, height_y; // how much that changes
	public float3 axis_x, axis_y;     // where `at` goes, both level
	public float3 up;
	public float  slope;              // how steep it is, in radians. 0 is flat, 0.8 is about 45 degrees, and 1.57 a vertical wall.
	public float  patches;            // ground_noise(1024)
	public float  shade;              // from -1, facing the equator and the sun, to 1, facing the pole
};

// Every field has something else on it. In summer most are ripe or harvested, in winter many are green or plowed.
float3 field_color(Frame_Constants *f, Ground_Place on, float summer, out uint material) {
	const float3 RIPE = float3(0.19, 0.15, 0.07), GREEN = float3(0.05, 0.075, 0.024), SOIL_COLOR = float3(0.115, 0.088, 0.055), HEDGE = float3(0.03, 0.04, 0.016);
	float2 bend  = float2(ground_waves(f, on.relative, 512), ground_waves(f, on.relative + float3(911, 353, 677), 512)) * 5;
	Field  field = field_at(on.origin, on.at, bend, max(length(on.dx), length(on.dy)));

	float  green = lerp(0.6, 0.35, summer); // how many of the fields
	float  ripe  = 1 - lerp(0.1, 0.45, summer);
	bool   bare  = field.kind > green && field.kind < ripe;
	float3 color = field.kind < green ? GREEN : bare ? SOIL_COLOR : RIPE;
	color       *= (0.7 + 0.6 * field.shade) * (1 - 0.25 * field.track); // no two are exactly the same
	material     = bare ? SOIL : GRASSES;

	float3 average = GREEN * green + SOIL_COLOR * (ripe - green) + RIPE * (1 - ripe);
	color = lerp(color, HEDGE, field.edge);
	return lerp(average, color, field.visible);
}

/*
The color of the ground, for every pixel of terrain.

	satellite: what `satellite_color` returns
	soft:      a closer look by a satellite, without details
	real:      the same with details, only in towns
	line:      what `snow_line` returns
	cover:     what is on it
	normal:    which way it faces. This adds the bumps of the material.
	water:     becomes how much of it is water, which is not a color but a mirror: see `water_light`
*/
public float3 ground_color(
	Frame_Constants *f, Ground_Place on, float3 satellite, float3 soft, float3 real, float line, Ground_Cover cover,
	inout float3 normal, out float water
) {
	float patches = on.patches;
	float sin_latitude = on.up.z; /* 0 at the equator, 1 at the north pole, -1 at the south pole */
	water = 0;

	float t_height = snow_amount_at(line, on.height, on.shade, sin_latitude, patches);
	float t_slope = smoothstep(0.4, 0.9, on.slope + patches * 0.06);

	/* the satellite knows the real color, but not the details, so we make those up */
	/* deserts are redder than other land (1.6 times as much red as green in the Sahara, 1.25 in Montserrat), or */
	/* brighter. Nothing grows there, so patches are only a bit darker or brighter. */
	float  redness = satellite.r / max(satellite.g, 0.001);
	float  lush    = (1 - smoothstep(1.3, 1.55, redness)) * (1 - smoothstep(0.12, 0.3, satellite.g));
	float3 forest = lerp(0.8, FOREST, lush);
	float3 dry    = lerp(1.15, DRY, lush);
	float3 plants = satellite * lerp(1, patches > 0 ? dry : forest, saturate(abs(patches)));

	/* where we know what is there, use its material. One pixel is a mix of up to 4 types. */
	float  rock_amount = 1, snow_amount = 1, ground_height = 0.5;
	float2 bumps = 0;
	float  known = cover.detail * (1 - dot(cover.amounts, float4(cover.types == 0)));
	if (known > 0) {
		float  summer = 0.5 - 0.5 * f->season * sign(sin_latitude);
		float3 color = 0;
		float  rock = 0, snow = 0, total = 0;
		ground_height = 0;
		for (int i = 0; i < 4; i++) {
			/* the same type once, for all of its points */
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
				/* the floor below the trees. Further away there are fewer trees, so there it has their color. */
				float away = f->tree_reach > 0 ? length(on.relative) / f->tree_reach : 1;
				float far  = smoothstep(0.1, 0.45, away);
				own   = lerp(FOREST_FLOOR, own, far);
				white = lerp(0.9, white, far);
			}
			if (type == CROPS) { own = field_color(f, on, summer, material); }
			own = type == TOWN ? lerp(own, real, 0.9) : lerp(own, soft, f->tint * (type == CROPS ? 0.6 : 1));

			/* high parts of a material stick out of the other: grass starts between the stones */
			Ground_Sample s = sample_material(f, material, on.origin, on.at, on.dx, on.dy);
			float w = amount * (amount < 0.98 ? 0.1 + s.height * s.height * 2 : 1);
			color += own * s.color * w;
			bumps += s.slope * w * (type == TOWN ? 0.3 : 1);
			ground_height += s.height * w;
			rock  += look.rock * w;
			snow  += white * w;
			total += w;
		}
		color /= total;
		bumps *= known / total;
		ground_height /= total;
		plants      = lerp(plants, color * (1 + patches * 0.25), known);
		rock_amount = lerp(1, rock / total, known);
		snow_amount = lerp(1, snow / total, known);
		/* the source sometimes mistakes a dark shadow on a mountain for water, but that is never on a slope */
		water       = smoothstep(0.35, 0.65, water) * cover.detail * (1 - smoothstep(0.15, 0.3, on.slope));
	}
	float3 bumped = normal - on.axis_x * bumps.x - on.axis_y * bumps.y;

	/* rock. On a wall, look at the texture from the side, or it would be stretched. */
	float  t_rock = t_slope * rock_amount;
	float3 color  = plants;
	if (t_rock > 0) {
		float  steep = smoothstep(0.75, 0.55, dot(normal, on.up)) * cover.detail;
		float  x = dot(normal, on.axis_x), y = dot(normal, on.axis_y);
		bool   along_y = abs(x) > abs(y); /* which way the wall goes */
		float3 rock_normal = 0;
		Ground_Sample s = { 0, 0, 0 };
		if (steep < 1) {
			s = sample_material(f, ROCKS, on.origin, on.at, on.dx, on.dy);
			rock_normal = -(on.axis_x * s.slope.x + on.axis_y * s.slope.y) * (1 - steep);
			s.color *= 1 - steep; s.height *= 1 - steep;
		}
		if (steep > 0) {
			const float QUAD = 19.09; /* m */
			float2 at = float2(along_y ? on.at.y : on.at.x, -on.height / QUAD);
			float2 dx = float2(along_y ? on.dx.y : on.dx.x, -on.height_x / QUAD), dy = float2(along_y ? on.dy.y : on.dy.x, -on.height_y / QUAD);
			Ground_Sample side = sample_material(f, ROCKS, int2(along_y ? on.origin.y : on.origin.x, 0), at, dx, dy);
			rock_normal -= ((along_y ? on.axis_y : on.axis_x) * side.slope.x - on.up * side.slope.y) * steep;
			s.color += side.color * steep; s.height += side.height * steep;
		}
		/* it looks a bit like what is around it: that's what it's made of, and plants grow on it */
		float3 rock_color = lerp(ROCK, soft, 0.5) * lerp(1, s.color, cover.detail);
		float  sharp = smoothstep(0.35, 0.65, t_rock + (s.height - 0.5) * 0.5);
		t_rock = lerp(t_rock, sharp, cover.detail);
		color  = lerp(color, rock_color, t_rock);
		bumped = lerp(bumped, normal + rock_normal * cover.detail, t_rock);
		ground_height = lerp(ground_height, s.height, t_rock);
	}

	/* snow falls everywhere, but stays in low places first, and slides off what is steep */
	float t_snow = t_height * snow_amount * (1 - t_slope * rock_amount);
	if (t_snow > 0) {
		t_snow = lerp(t_snow, smoothstep(0.3, 0.7, t_snow + (0.5 - ground_height) * 0.4), cover.detail);
		Ground_Sample s = sample_material(f, SNOWY, on.origin, on.at, on.dx, on.dy);
		color  = lerp(color, SNOW * lerp(1, s.color, cover.detail), t_snow);
		bumped = lerp(bumped, normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * cover.detail, t_snow);
	}
	normal = normalize(bumped);
	return color;
}
