module ground_color;

import frame;
import noise;

// Linear colors: half as much light is 0.5, which looks quite bright.
static const float3 GRASS  = float3(0.05, 0.09, 0.03);
static const float3 FOREST = float3(0.025, 0.05, 0.02);
static const float3 DRY    = float3(0.13, 0.12, 0.055);
static const float3 ROCK   = float3(0.2, 0.19, 0.17);
static const float3 SNOW   = float3(0.8, 0.8, 0.85);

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

/*
The color of the ground, for every pixel of terrain.

	relative: position relative to the camera, for `ground_noise`
	height:   in meters above the sea
	slope:    how steep it is, in radians. 0 is flat, 0.8 is about 45 degrees, and 1.57 a vertical wall.
	shade:    from -1, facing the equator and the sun, to 1, facing the pole
	sin_latitude: 0 at the equator, 1 at the north pole, -1 at the south pole
*/
public float3 ground_color(Frame_Constants *f, float3 relative, float height, float slope, float shade, float sin_latitude) {
	float patches = ground_noise(f, relative, 1024);

	/* no snow line is perfectly level: it's lower in the shade, and a bit random */
	/* at the equator the sun is overhead, so no side is in the shade */
	float snow_height = height + shade * 450 * abs(sin_latitude) + patches * 120;
	float line = snow_line(f->season, sin_latitude);
	float t_height = smoothstep(line - 100, line + 100, snow_height);
	float t_slope = smoothstep(0.4, 0.9, slope + patches * 0.06);

	float3 plants = patches > 0 ? lerp(GRASS, DRY, saturate(patches * 0.7)) : lerp(GRASS, FOREST, saturate(-patches * 1.5));

	/* first base color, as the steepness wins */
	float3 base_color = lerp(plants, SNOW, t_height);
	float3 final_color = lerp(base_color, ROCK, t_slope);

	return final_color;
}
