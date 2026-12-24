module ground_color;

import frame;
import noise;
import sea;
import bindless;

// Linear colors: half as much light is 0.5, which looks quite bright.
static const float3 ROCK = float3(0.2, 0.19, 0.17);
static const float3 SNOW = float3(0.8, 0.8, 0.85);

// These multiply the color from the satellite: darker and greener, or brighter and more yellow.
static const float3 FOREST = float3(0.55, 0.7, 0.6);
static const float3 DRY    = float3(1.5, 1.35, 1.15);

/*
The height above which there is snow, in meters. `sin_latitude` is negative in the southern hemisphere, which
turns the seasons around there.

A simple model of the climate, with numbers chosen to match real mountains:

	Pyrenees   (43 N):  1600 m in February, and only the highest summits in August
	Alps       (47 N):  1000 m in February, 3200 m in August
	Svalbard   (78 N):  down to the sea in February, 700 m in August
	Kilimanjaro (3 S):  4600 m, all year
*/
float snow_line(float season, float sin_latitude) {
	// At sea level, in degrees Celsius. Snow takes long to pile up and melt, so this swings less than the air does.
	float temperature = 30 - 36 * pow(abs(sin_latitude), 2.5) - 9 * sin_latitude * season;

	// Snow also has to fall. Around 25 degrees from the equator it's dry: that's where most deserts are. In
	// summer this belt is closer to the pole, and reaches the Mediterranean.
	float latitude = degrees(asin(abs(sin_latitude)));
	float winter   = sin_latitude > 0 ? season : -season;
	float from_dry_belt = (latitude - (25 - 5 * winter)) / 9;
	float dry = exp(-from_dry_belt * from_dry_belt);

	// Air gets 6.5 degrees colder per kilometer.
	return temperature / 0.0065 + dry * 1500;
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

// What is on the ground around a pixel. See terrain/cover.odin.
public struct Ground_Cover {
	public uint4  types;   // the 4 closest points
	public float4 amounts; // of each of them, 1 together
	public float  detail;  // 0 where we only know what the satellite sees, 1 where we know the types
};

// How each type looks.
struct Look {
	float3 color;
	float  satellite; // how much the color from the satellite changes it, 0 to 1
	float  patches;   // how much darker and brighter patches of about 1 km are
	float  spots;     // the same for spots of about 60 m and smaller: trees, houses...
	float  rock;      // how much rock shows where it's steep
	float  snow;      // how white it gets in winter
};

public static const uint CROPS = 4, TOWN = 5, WATER = 8;

// In the order of Cover in terrain/cover.odin.
static const Look LOOKS[12] = {
	{ float3(0.09,  0.08,  0.04),  1.0,  0.3,  0.2,  1.0,  1.0  }, // unknown
	{ float3(0.022, 0.036, 0.013), 0.35, 0.25, 0.35, 0.35, 0.55 }, // trees
	{ float3(0.065, 0.062, 0.027), 0.5,  0.25, 0.35, 0.6,  0.85 }, // shrubs
	{ float3(0.085, 0.095, 0.034), 0.45, 0.25, 0.15, 0.8,  1.0  }, // grass
	{ float3(0,     0,     0),     0.5,  0.1,  0.06, 0.8,  1.0  }, // crops: see `field_color`
	{ float3(0,     0,     0),     0.25, 0.05, 0.15, 0.5,  0.7  }, // town: see `town_color`
	{ float3(0.21,  0.185, 0.15),  0.6,  0.15, 0.2,  1.0,  1.0  }, // bare
	{ SNOW,                        0.0,  0.03, 0.03, 0.8,  1.0  }, // snow
	{ float3(0.03,  0.04,  0.03),  0.0,  0.0,  0.0,  0.3,  0.0  }, // water: see `water_light`
	{ float3(0.05,  0.062, 0.026), 0.35, 0.3,  0.25, 0.5,  1.0  }, // wetland
	{ float3(0.02,  0.036, 0.016), 0.3,  0.2,  0.3,  0.4,  1.0  }, // mangroves
	{ float3(0.1,   0.095, 0.055), 0.6,  0.2,  0.15, 0.9,  1.0  }, // moss
};

// Every field has something else on it. In summer most are ripe or harvested, in winter many are green or plowed.
float3 field_color(Frame_Constants *f, float3 relative, float summer) {
	const float3 RIPE = float3(0.21, 0.165, 0.07), GREEN = float3(0.055, 0.082, 0.024), SOIL = float3(0.12, 0.09, 0.055);

	// Bend the lines between them, and give every square kilometer its own size of fields.
	relative += float3(150, -110, 130) * ground_waves(f, relative, 1024);
	int   size  = ground_blocks(f, relative + 333, 1024) < 0.5 ? 256 : 128;
	float field = ground_blocks(f, relative, size);

	float green = lerp(0.6, 0.35, summer); // how many of the fields
	float ripe  = 1 - lerp(0.1, 0.45, summer);
	float3 color = lerp(GREEN, SOIL, smoothstep(green - 0.1, green + 0.1, field));
	color = lerp(color, RIPE, smoothstep(ripe - 0.15, ripe + 0.15, field));
	return color * (0.75 + 0.5 * ground_blocks(f, relative + 77, 128)); // no two are exactly the same
}

// Roofs, streets and gardens, until we have real buildings.
float3 town_color(Frame_Constants *f, float3 relative, float patches) {
	const float3 TILES = float3(0.135, 0.095, 0.07), CONCRETE = float3(0.17, 0.16, 0.145), STREET = float3(0.075, 0.075, 0.075), GARDEN = float3(0.04, 0.055, 0.022);
	float quarter = patches; // some parts have more tiles, others more concrete
	float roof    = ground_blocks(f, relative, 16);
	float block   = ground_blocks(f, relative + 41, 32);
	float3 color  = lerp(CONCRETE, TILES, saturate(block + quarter * 0.4));
	color = lerp(color, STREET, smoothstep(0.6, 0.8, roof));
	color = lerp(color, GARDEN, smoothstep(0.35, 0.1, roof) * smoothstep(-0.2, 0.4, quarter + 0.2));
	return color;
}

/*
The color of the ground, for every pixel of terrain.

	relative:  position relative to the camera, for `ground_noise`
	satellite: what `satellite_color` returns
	cover:     what is on it
	height:    in meters above the sea
	slope:     how steep it is, in radians. 0 is flat, 0.8 is about 45 degrees, and 1.57 a vertical wall.
	shade:     from -1, facing the equator and the sun, to 1, facing the pole
	sin_latitude: 0 at the equator, 1 at the north pole, -1 at the south pole
	water:     becomes how much of it is water, which is not a color but a mirror: see `water_light`
*/
public float3 ground_color(
	Frame_Constants *f, float3 relative, float3 satellite, Ground_Cover cover,
	float height, float slope, float shade, float sin_latitude, out float water
) {
	float patches = ground_noise(f, relative, 1024);
	water = 0;

	/* no snow line is perfectly level: it's lower in the shade, and a bit random */
	/* at the equator the sun is overhead, so no side is in the shade */
	float snow_height = height + shade * 450 * abs(sin_latitude) + patches * 120;
	float line = snow_line(f->season, sin_latitude);
	float t_height = smoothstep(line - 100, line + 100, snow_height);
	float t_slope = smoothstep(0.4, 0.9, slope + patches * 0.06);

	/* the satellite knows the real color, but not the details, so we make those up */
	/* deserts are redder than other land (1.6 times as much red as green in the Sahara, 1.25 in Montserrat), or */
	/* brighter. Nothing grows there, so patches are only a bit darker or brighter. */
	float  redness = satellite.r / max(satellite.g, 0.001);
	float  lush    = (1 - smoothstep(1.3, 1.55, redness)) * (1 - smoothstep(0.12, 0.3, satellite.g));
	float3 forest = lerp(0.8, FOREST, lush);
	float3 dry    = lerp(1.15, DRY, lush);
	float3 plants = satellite * lerp(1, patches > 0 ? dry : forest, saturate(abs(patches)));

	/* where we know what is there, use that instead. One pixel is a mix of up to 4 types. */
	float rock_amount = 1, snow_amount = 1;
	float known = cover.detail * (1 - dot(cover.amounts, float4(cover.types == 0)));
	if (known > 0) {
		float spots  = ground_noise(f, relative, 64);
		float summer = 0.5 - 0.5 * f->season * sign(sin_latitude);
		float3 color = 0;
		float rock = 0, snow = 0;

		/* outside of the loop, as these are slow */
		float3 field = any(cover.types == CROPS) ? field_color(f, relative, summer) : 0;
		float3 town  = any(cover.types == TOWN)  ? town_color(f, relative, patches) : 0;
		for (int i = 0; i < 4; i++) {
			if (cover.types[i] == WATER) { water += cover.amounts[i]; }
			Look   look = LOOKS[min(cover.types[i], 11)];
			float3 own  = look.color;
			if (cover.types[i] == CROPS) { own = field; }
			if (cover.types[i] == TOWN)  { own = town; }
			own    = lerp(own, satellite, look.satellite * 0.6);
			own   *= max(1 + patches * look.patches + spots * look.spots, 0.2);
			color += own * cover.amounts[i];
			rock  += look.rock * cover.amounts[i];
			snow  += look.snow * cover.amounts[i];
		}
		plants      = lerp(plants, color, known);
		rock_amount = lerp(1, rock, known);
		snow_amount = lerp(1, snow, known);
		/* the source sometimes mistakes a dark shadow on a mountain for water, but that is never on a slope */
		water       = smoothstep(0.35, 0.65, water) * cover.detail * (1 - smoothstep(0.15, 0.3, slope));
	}

	/* rock looks a bit like what is around it: that's what it's made of, and plants grow on it */
	float3 rock_color = lerp(ROCK, satellite, 0.5);

	/* first base color, as the steepness wins */
	float3 base_color = lerp(plants, SNOW, t_height * snow_amount);
	float3 final_color = lerp(base_color, rock_color, t_slope * rock_amount);

	return final_color;
}
