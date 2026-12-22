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

/*
The color of the ground, for every pixel of terrain.

	relative:  position relative to the camera, for `ground_noise`
	satellite: what `satellite_color` returns
	height:    in meters above the sea
	slope:     how steep it is, in radians. 0 is flat, 0.8 is about 45 degrees, and 1.57 a vertical wall.
	shade:     from -1, facing the equator and the sun, to 1, facing the pole
	sin_latitude: 0 at the equator, 1 at the north pole, -1 at the south pole
*/
public float3 ground_color(Frame_Constants *f, float3 relative, float3 satellite, float height, float slope, float shade, float sin_latitude) {
	float patches = ground_noise(f, relative, 1024);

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
	/* rock looks a bit like what is around it: that's what it's made of, and plants grow on it */
	float3 rock = lerp(ROCK, satellite, 0.5);

	/* first base color, as the steepness wins */
	float3 base_color = lerp(plants, SNOW, t_height);
	float3 final_color = lerp(base_color, rock, t_slope);

	return final_color;
}
