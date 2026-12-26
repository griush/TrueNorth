module atmosphere;

import frame;
import bindless;
import numbers;
import shadow;
import cloud_field;
import lamps;
import map;

/*
Why the sky is blue: air scatters blue light more than red. We follow every line of sight, and add up the
sunlight that air along the way scatters towards us. The same calculation gives red sunsets, where light
went through so much air that all blue is gone, haze over distant mountains, and black space higher up.

	Rayleigh scattering: air itself. Mostly blue, in all directions.
	Mie scattering:      dust and droplets. All colors, mostly forwards, as the glow around the Sun.
	Ozone:               absorbs some orange, which keeps the sky blue after sunset.

Light can scatter many times before it reaches us, but following all of that is too slow. We follow it once, and pretend that
the rest comes evenly from the whole sky. How much that is, is in a table that atmosphere.odin makes (`sky_at`).

The Moon does the same as the Sun, with a lot less light.

The Earth is not a perfect sphere, which would make this harder. So we stretch space along its axis by
0.3% until it is one. "Stretched" values have been through that, and `stretch` does it to directions.

Heights need care. An f32 is only precise to half a meter at the Earth's radius, so we never subtract two
distances from the center, but rearrange formulas to start from the height, calculated on the CPU in f64.
*/

// These numbers must match atmosphere.odin.
public static const float RADIUS = 6378137; // of the stretched Earth
public static const float TOP    = 100000;  // height where we stop looking for air

static const float3 RAYLEIGH = float3(5.8, 13.5, 33.1) * 1e-6; // scattered per meter, at sea level
static const float  MIE      = 4e-6;
// Absorbed per meter, at 25 km. Red is for 610 nm, like the red of a screen. Deeper reds pass more easily, but with those, dusk is purple.
static const float3 OZONE    = float3(2.5, 1.88, 0.085) * 1e-6;

static const float3 SUNLIGHT = float3(20); // above the atmosphere. In our own unit: everything else is relative to this.

public float3 stretch(float3 direction) {
	return direction * float3(1, 1, 1.00336409); // equator radius / pole radius
}

// Which way is up at this place, relative to the camera.
public float3 up_at(Frame_Constants *f, float3 relative) {
	return normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
}

// How much of each ingredient is in the air at this height, relative to where it's most.
float3 density(float height) {
	return float3(exp(-height / 8000), exp(-height / 1200), max(0, 1 - abs(height - 25000) / 15000));
}

// The part of light that gets through this much air.
float3 transmitted(float3 air) {
	return exp(-(RAYLEIGH * air.x + MIE * 1.1 * air.y + OZONE * air.z));
}

// After moving `t` meters in a direction with this `slope` (1 is straight up, -1 is down).
float height_after(float height, float slope, float t) {
	float r = RADIUS + height;
	float x = t * (2 * r * slope + t);
	return height + x / (sqrt(max(r * r + x, 0)) + r);
}

// A mix of the 4 closest values in a table.
float3 table_at(float3 *table, int columns, int rows, float x, float y) {
	int column = min(int(x), columns - 2);
	int row    = min(int(y), rows - 2);
	float3 *at = table + row * columns + column;
	float3 low  = lerp(at[0],       at[1],           x - column);
	float3 high = lerp(at[columns], at[columns + 1], x - column);
	return lerp(low, high, y - row);
}

// The tables that atmosphere.odin makes.
static const int   SUNLIGHT_HEIGHTS = 64;
static const int   SUNLIGHT_SLOPES  = 256;
static const float SUNLIGHT_BELOW   = 0.05;
static const float SUNLIGHT_RANGE   = 1.3;

// How much sunlight arrives at this height, when the Sun is at this slope.
public float3 sunlight_at(Frame_Constants *f, float height, float slope) {
	height = clamp(height, 0, TOP);
	float horizon = -sqrt(height * (2 * RADIUS + height)) / (RADIUS + height);
	float x = sqrt(saturate((slope - horizon + SUNLIGHT_BELOW) / SUNLIGHT_RANGE)) * (SUNLIGHT_SLOPES - 1);
	float y = sqrt(height / TOP) * (SUNLIGHT_HEIGHTS - 1);
	return SUNLIGHT * table_at(f->sunlight, SUNLIGHT_SLOPES, SUNLIGHT_HEIGHTS, x, y);
}

static const int   SKYLIGHT_HEIGHTS = 8;
static const int   SKYLIGHT_SLOPES  = 96;
static const float SKYLIGHT_LOWEST  = -0.35;
static const float GROUND_REFLECTS  = 0.2;

// Light from the whole sky on a surface facing up, when the Sun is at this slope.
float3 sky_at(Frame_Constants *f, float height, float slope) {
	float x = saturate((slope - SKYLIGHT_LOWEST) / (1 - SKYLIGHT_LOWEST)) * (SKYLIGHT_SLOPES - 1);
	float y = sqrt(saturate(height / TOP)) * (SKYLIGHT_HEIGHTS - 1);
	return SUNLIGHT * table_at(f->skylight, SKYLIGHT_SLOPES, SKYLIGHT_HEIGHTS, x, y);
}

/*
A solar eclipse: which part of the light of the Sun and of the sky is left at this place, relative to the camera.

The Moon's shadow is only about 100 to 300 km wide. So this is different for each place, also in the air. From inside of it you see lit air all
around at the horizon, and from space it's a dark spot on the Earth.
*/
public float2 sun_left(Frame_Constants *f, float3 relative) {
	if (f->eclipse == 0) return 1;
	float3 moon = f->moon_place - relative;
	float  away = length(moon);
	float  size = 1737400 / away / f->sun_size;                                  // of the Moon, if the Sun is 1
	float  d    = length(cross(moon / away, f->sun_direction)) / f->sun_size;    // between their centers
	float  left = 1;
	if (d <= abs(1 - size)) {
		left = 1 - min(size * size, 1);
	} else if (d < 1 + size) {
		// The area that two circles share.
		float a = acos(clamp((d * d + 1 - size * size) / (2 * d), -1, 1));
		float b = acos(clamp((d * d + size * size - 1) / (2 * d * size), -1, 1));
		float c = sqrt(max((-d + 1 + size) * (d + 1 - size) * (d - 1 + size) * (d + 1 + size), 0)) / 2;
		left = saturate(1 - (a + size * size * b - c) / PI);
	}
	// In the shadow, the sky still gets some light from the air outside of it. About as much as half an hour after sunset.
	return float2(left, lerp(4e-4, 1, left));
}

// The same for a place at this height with this direction as up.
public float2 sun_left(Frame_Constants *f, float height, float3 up) {
	if (f->eclipse == 0) return 1;
	return sun_left(f, (up - f->stretched_up) * RADIUS + up * height - f->stretched_up * f->stretched_height);
}

// Sunlight that arrives there, without shadows of clouds and mountains.
public float3 sunlight_at(Frame_Constants *f, float height, float3 up) {
	return sunlight_at(f, height, dot(up, f->sun_direction)) * sun_left(f, height, up).x;
}

// From all stars together, and from the air itself, which glows a little. About 1 / 150 of the light of a full Moon.
public static const float3 NIGHT_SKY = float3(3.0e-7, 3.3e-7, 3.6e-7);

// How bright that is from the camera, without what the air does to it. It's in the air itself, so in space there is less.
public float3 night_sky(Frame_Constants *f) { return NIGHT_SKY / PI * exp(-max(f->height - 80000, 0) / 10000); }

// By day, moonlight is too weak to matter.
public bool is_dark(float sun_slope) { return sun_slope < 0.05; }

// Light from the whole sky, by day and by night, on a surface facing up. `up` is where that is.
public float3 skylight_at(Frame_Constants *f, float height, float3 up) {
	float  slope = dot(up, f->sun_direction);
	float2 left  = sun_left(f, height, up);
	float3 sun   = sunlight_at(f, height, slope) * left.x;
	float3 light = sky_at(f, height, slope) * left.y + NIGHT_SKY;
	// Real air has more dust than ours. It scatters some sunlight in all colors, so shadows are lighter and not that blue. With
	// this, the sky gives about 11% of all light on a clear day. Measurements say 10 to 15%.
	light += sun * (max(slope, 0) * 0.05 * exp(-max(height, 0) / 2000));
	if (is_dark(slope)) { light += f->moon_light * sky_at(f, height, dot(up, f->moon_direction)); }
	if (f->clouds->overcast > 0) {
		float2 under = under_clouds(f, height);
		light = light * under.x + sun * (max(slope, 0) * under.y);
	}
	return light;
}

/*
Light pollution. Cities send light up, from their streets and walls, and air and clouds scatter it back. This is how much light gets there from
below, in all colors together (times CITY_COLOR), at a place `relative` to the camera and at this height. The Sun is at `slope` there.

It comes from a photo of the whole Earth at night. The higher we are, the more of the surroundings we get light from, so the blurrier it is.
*/
public static const float CITY_LIGHT = 1.9 * CANDELA; // lux, straight above the middle of a large city

public float city_light(Frame_Constants *f, float3 relative, float height, float slope) {
	float on = smoothstep(0.02, -0.035, slope); // as `lamps_on`
	if (on == 0) return 0;
	float2 place = f->place + map_offset(f, relative);
	float2 uv    = float2((place.x + 180) / 360, clamp((90 - place.y) / 180, 0.001, 0.999));
	float  blur  = log2(1 + max(height, 0) / 1500);
	float  near  = sample_texture_mipmap(f->city_lights, Sampler.Linear_Repeat, uv, 1 + blur).g;
	float  far   = sample_texture_mipmap(f->city_lights, Sampler.Linear_Repeat, uv, 3.5 + blur).g;
	return CITY_LIGHT * on * (near * 0.75 + far * 0.25);
}

public struct Air {
	public float3 light;       // that it adds
	public float3 transmitted; // part of what is behind it that still reaches us
};

// A line of sight that starts at the camera. `go` follows it, and adds up what the air does on the way.
public struct Line_Of_Sight {
	Frame_Constants *frame = nullptr;
	float3 direction = 0;
	float  height = 0, radius = 0, slope = 0; // where it starts, and how much it goes up there
	float  sun_slope = 0, sun_angle = 0, moon_slope = 0, moon_angle = 0;
	float  rayleigh_phase = 0, mie_phase = 0, beam_phase = 0;
	bool   dark = false;
	bool   cities = false;   // could there be light from them?
	float2 above_shadow = 0; // where we are now
	float3 air = 0;          // that is behind us

	public bool   shadows = false;
	public float  scale = 1; // from meters to stretched meters
	public float  start = 0; // where the atmosphere starts and ends. In stretched meters, like all distances here.
	public float  end   = 0;
	public float3 light = 0; // that reaches the camera from the way until now

	public float2 lit = -1; // what clouds and mountains leave of the sunlight in the next piece, if you know it already

	public float3 passed() { return transmitted(air); }

	[mutating] public void go(float from, float to) {
		float t = (from + to) / 2;

		float  h     = max(height_after(height, slope, t), 0);
		float3 here  = density(h) * float3(1, frame->haze, 1) * (to - from);
		float3 above = transmitted(air + here / 2);

		// The Sun's slope also changes along the way, as the Earth curves.
		float  s        = clamp((radius * sun_slope + t * sun_angle) / (RADIUS + h), -1, 1);
		float2 left     = sun_left(frame, direction * ((start + t) / scale));
		float3 sunlight = sunlight_at(frame, h, s) * left.x;
		float3 around   = sky_at(frame, h, s) * left.y;
		float  drops    = 0;
		if (frame->clouds->cover > 0 && start == 0) {
			// Without this, air below a gray sky would shine as if the Sun was there. And it gives beams between clouds.
			float2 under = under_clouds(frame, h);
			around    = around * under.x + sunlight * (max(s, 0) * under.y);
			if (lit.x >= 0) {
				sunlight *= lit.x;
			} else {
				const int PLACES = 3;
				float sum = 0;
				for (int j = 0; j < PLACES; j++) { sum += cloud_shadow(frame, direction * (lerp(from, to, (j + 0.5) / PLACES) / scale)); }
				sunlight *= sum / PLACES;
			}
			// Below clouds the air is humid, and dust grows to tiny drops in it. Those send the light more evenly in all directions
			// than dust does, and that is what makes beams visible.
			float humid = frame->beams * min(frame->clouds->cover * 3, 1) * (1 - smoothstep(frame->clouds->base, frame->clouds->base + 500, h));
			drops = MIE * here.y * humid * beam_phase;
		}
		around += (around + sunlight * max(s, 0)) * GROUND_REFLECTS;
		if (lit.y >= 0) {
			sunlight *= lit.y;
		} else if (shadows) {
			// Not just "is the middle in the shadow?", as then the edge of a shadow in the air is a hard line. Between two points,
			// the height above the shadow changes about evenly, so we know which part of the way is in the light.
			const int PIECES = 3;
			float sum = 0;
			for (int j = 1; j <= PIECES; j++) {
				float2 next = shadow_edge(frame->shadows, direction * (lerp(from, to, float(j) / PIECES) / scale));
				sum += part_above(above_shadow, next);
				above_shadow = next;
			}
			sunlight *= sum / PIECES;
		}
		light += above * sunlight * (RAYLEIGH * here.x * rayleigh_phase + MIE * here.y * mie_phase + drops);

		if (dark) {
			float  m         = clamp((radius * moon_slope + t * moon_angle) / (RADIUS + h), -1, 1);
			float3 moonlight = sunlight_at(frame, h, m) * (3 / (16 * PI) * (1 + moon_angle * moon_angle)) + sky_at(frame, h, m) / (2 * PI);
			light += above * moonlight * frame->moon_light * (RAYLEIGH * here.x + MIE * here.y);
		}
		if (cities) {
			// Straight up it's twice as much as on a surface, as it comes from all sides.
			float city = city_light(frame, direction * ((start + t) / scale), h, s) * 2;
			light += above * CITY_COLOR * city * (RAYLEIGH * here.x + MIE * here.y) / (4 * PI);
		}
		light += above * (around + NIGHT_SKY) * (RAYLEIGH * here.x + MIE * here.y) / (2 * PI);
		air += here;
	}
};

/*
In this direction (length 1). With `shadows`, air behind a mountain stays dark. Together with the lit air next to it, that makes
beams of light.
*/
public Line_Of_Sight line_of_sight(Frame_Constants *frame, float3 direction, bool shadows) {
	Line_Of_Sight line = {};
	line.frame     = frame;
	line.direction = direction;

	float3 stretched = stretch(direction);
	line.scale       = length(stretched);
	stretched       /= line.scale;

	float3 sun  = normalize(stretch(frame->sun_direction));
	float3 moon = normalize(stretch(frame->moon_direction));
	line.height     = frame->stretched_height;
	line.radius     = frame->stretched_radius;
	line.slope      = dot(stretched, frame->stretched_up);
	line.sun_slope  = dot(sun, frame->stretched_up);
	line.sun_angle  = dot(stretched, sun);
	line.moon_slope = dot(moon, frame->stretched_up);
	line.moon_angle = dot(stretched, moon);

	// From space, continue from the point where we enter the atmosphere. Otherwise distances would be so
	// large that heights are off by a kilometer.
	if (line.height > TOP) {
		shadows = false;
		float3 closest = (frame->stretched_up - stretched * line.slope) * line.radius; // to the center, on our line
		float  c       = length(closest);
		if (line.slope >= 0 || c >= RADIUS + TOP) { return line; }
		float half_way  = sqrt((RADIUS + TOP - c) * (RADIUS + TOP + c));
		line.start      = -line.radius * line.slope - half_way;
		line.height     = TOP;
		line.radius     = RADIUS + TOP;
		line.slope      = -half_way / line.radius;
		line.sun_slope  = dot(sun,  closest - stretched * half_way) / line.radius;
		line.moon_slope = dot(moon, closest - stretched * half_way) / line.radius;
	}
	float b  = line.radius * line.slope;
	line.end = -b + sqrt(max(b * b + (TOP - line.height) * (line.radius + RADIUS + TOP), 0)); // from `start`

	const float G = 0.76; // how much Mie scattering prefers going forward
	float angle = line.sun_angle;
	line.rayleigh_phase = 3 / (16 * PI) * (1 + angle * angle);
	line.mie_phase      = 3 / (8 * PI) * (1 - G * G) * (1 + angle * angle) / ((2 + G * G) * pow(1 + G * G - 2 * G * angle, 1.5));

	const float B = 0.55;
	line.beam_phase     = (1 - B * B) / (4 * PI * pow(1 + B * B - 2 * B * angle, 1.5));

	// Beams only show when the Sun is low. Otherwise looking up shadows is a waste of time.
	line.shadows = shadows && frame->shadows->show_terrain != 0 && line.sun_slope > -0.05 && line.sun_slope < 0.4;
	line.dark    = is_dark(line.sun_slope);
	line.cities  = line.sun_slope < 0.1 || line.height > 15000; // from high up, we see places where it's already night
	if (line.shadows) line.above_shadow = shadow_edge(frame->shadows, 0);
	return line;
}

// All air in this direction, up to this distance. More steps are more precise, but slower.
public Air look_through(Frame_Constants *frame, float3 direction, float distance, int steps = 12, bool shadows = true) {
	Line_Of_Sight line = line_of_sight(frame, direction, shadows);
	float end = min(distance * line.scale - line.start, line.end);
	if (end <= 0) return { 0, 1 };

	// Short steps where it matters most: close to us, or at the end if we look down from high up, as most air is
	// near the ground.
	float at_end = smoothstep(3000, 20000, line.height - height_after(line.height, line.slope, end));
	for (int i = 0; i < steps; i++) {
		float from = float(i) / steps, to = float(i + 1) / steps;
		line.go(lerp(from * from, from * (2 - from), at_end) * end, lerp(to * to, to * (2 - to), at_end) * end);
	}
	return { line.light, line.passed() };
}

/*
Following the light for every pixel would take most of the frame. But air changes slowly from one place to the next, so
shaders/air.slang does it once per frame for a coarse grid: AIR_GRID columns over the screen, with places further and further
away in each. For a pixel we mix the closest ones. This is called a "froxel" volume, from "frustum" and "voxel".

`air_length` is where a column ends: always further than the ground. Mixing only works if neighbors have about the same length, so
it can't just stop at the ground. Next to the horizon that would jump from a few kilometers to hundreds, and show as a line.
*/
public float air_length(Frame_Constants *f, float3 direction) {
	return 1 / (1 / f->air_reach + max(-dot(direction, f->local_up), 0) / (4 * (max(f->height, 0) + 8000)));
}

// From 0 to 1 along a column, for a place from 0 to AIR_GRID.z. Most of them are close to us.
public float air_place(float slice) {
	float s = slice / AIR_GRID.z;
	return s * s * s;
}

Air air_in_slice(Frame_Constants *f, float2 at, int slice) {
	if (slice == 0) return { 0, 1 }; // right at the camera
	int2   tile = int2((slice - 1) % AIR_TILES.x, (slice - 1) / AIR_TILES.x);
	float2 uv   = (tile * AIR_GRID.xy + at) / (AIR_TILES * AIR_GRID.xy);
	return { sample_texture_mipmap(f->air_light, Sampler.Linear_Clamp, uv, 0).rgb / f->air_scale, sample_texture_mipmap(f->air_passed, Sampler.Linear_Clamp, uv, 0).rgb };
}

// Between the camera and a place on the screen, `relative` to it.
public Air air_until(Frame_Constants *f, float3 relative) {
	float  distance  = length(relative);
	float3 direction = relative / distance;
	if (f->air_reach <= 0) return look_through(f, direction, distance, 6); // from space

	float2 screen = float2(dot(relative, f->right) / dot(f->right, f->right), dot(relative, f->up) / dot(f->up, f->up)) / dot(relative, f->forward);
	float2 at     = saturate(screen * float2(0.5, -0.5) + 0.5) * (AIR_GRID.xy - 1) + 0.5; // the outer columns are exactly at the edges
	float  part   = saturate(distance / air_length(f, direction));
	int    slice  = min(int(pow(part, 1.0 / 3) * AIR_GRID.z), AIR_GRID.z - 1);
	float  near   = air_place(slice), far = air_place(slice + 1);
	float  mix    = saturate((part - near) / (far - near));
	Air a = air_in_slice(f, at, slice), b = air_in_slice(f, at, slice + 1);
	return { lerp(a.light, b.light, mix), lerp(a.transmitted, b.transmitted, mix) };
}

// The same for what `surface_light` returns.
public float4 through_air(Air air, float4 light) {
	float3 left = light.rgb * air.transmitted, all = left + air.light;
	return float4(all, light.a * dot(left, 1) / max(dot(all, 1), 1e-20));
}

// What is left of light from this place, relative to the camera, and what the air on the way adds.
public float3 through_air(Frame_Constants *f, float3 light, float3 relative) {
	Air air = air_until(f, relative);
	return light * air.transmitted + air.light;
}

/*
The sky is an image with all directions on the screen: left to right around us, and top to bottom from straight up to the horizon.
Most rows are close to the horizon, as most changes there.
*/
float horizon_angle(Frame_Constants *f) { return -acos(min(RADIUS / f->stretched_radius, 1)); }

public float3 sky_direction(Frame_Constants *f, float2 at) {
	float angle   = f->view_middle + (at.x * 2 - 1) * f->view_width;
	float horizon = horizon_angle(f);
	float height  = lerp(horizon, PI / 2, (1 - at.y) * (1 - at.y));
	float3 up = f->stretched_up, north = cross(up, f->east);
	float3 stretched = (f->east * sin(angle) + north * cos(angle)) * cos(height) + up * sin(height);
	return normalize(stretched / stretch(1));
}

float2 sky_place(Frame_Constants *f, float3 direction) {
	float3 d = normalize(stretch(direction));
	float3 up = f->stretched_up, north = cross(up, f->east);
	float angle   = atan2(dot(d, f->east), dot(d, north)) - f->view_middle;
	angle -= 2 * PI * round(angle / (2 * PI));
	float horizon = horizon_angle(f);
	float height  = (asin(clamp(dot(d, up), -1, 1)) - horizon) / (PI / 2 - horizon);
	return float2(saturate(angle / f->view_width * 0.5 + 0.5), 1 - sqrt(saturate(height)));
}

// Light of the air in a direction where nothing is behind it but space, and of the faintest stars.
public float3 empty_sky(Frame_Constants *f, float3 direction) {
	float2 at = (sky_place(f, direction) * (SKY_SIZE - 1) + 0.5) / SKY_SIZE;
	return sample_texture_mipmap(f->air_sky, Sampler.Linear_Clamp, at, 0).rgb / f->air_scale;
}

/*
Light from a solid surface, lit by the Sun and the sky. The air in front of it comes later, with `through_air`.
`relative` is its position relative to the camera, and `normal` which way it faces.

Alpha is how much of the light comes from the sky and the ground, instead of straight from the Sun: from 0 to 1. The image of the world keeps
that for corners.slang. Only the plane is different there, 2 less, so that antialias.slang knows what moves along with the camera.
*/
public float4 surface_light(Frame_Constants *f, float3 color, float3 relative, float3 normal) {
	return surface_light(f, color, relative, normal, 0);
}

// What a surface is like, before there is any light on it. This is where rain will make roads darker and as smooth as water.
public struct Surface {
	public float3 color;
	public float3 normal;
	public float  roughness; // from 0, a mirror, to 1
	public float  shine;     // how much of it reflects like this at all, from 0 to 1
};

/*
Which part of the sky's light a surface reflects, seen from this angle (its sine). Water does so like a mirror at a shallow angle, but on a rough
surface the stones hide each other there. The numbers are a fit by Brian Karis ("Physically Based Shading on Mobile") to the real integral.
*/
float sky_mirrored(float roughness, float view) {
	float4 r = roughness * float4(-1, -0.0275, -0.572, 0.022) + float4(1, 0.0425, 1.04, -0.04);
	float  a = min(r.x * r.x, exp2(-9.28 * view)) * r.x + r.y;
	return 0.04 * (r.z - 1.04 * a) + 1.04 * a + r.w;
}

/*
The same with a shine, like the one of asphalt towards a low Sun. Its stones are tiny mirrors that face all directions, but mostly up. How
many of them reflect the Sun to us is the "GGX" curve, and how much light each reflects depends on the angle: at a shallow one nearly all.
*/
public float4 surface_light(Frame_Constants *f, Surface surface, float3 relative) {
	Light light = light_at(f, relative);
	if (any(light.sun > 0) && dot(surface.normal, f->sun_direction) > 0) light.sun *= sun_visible(f, relative);
	return surface_light(f, light, surface, relative);
}

// The same if the light is known, with shadows.
public float4 surface_light(Frame_Constants *f, Light light, Surface surface, float3 relative) {
	float3 up     = up_at(f, relative);
	float4 result = surface_light(f, light, surface.color, up, surface.normal, 0);
	if (surface.shine == 0) return result;

	float3 to_us  = -normalize(relative);
	float  view   = max(dot(surface.normal, to_us), 0.02);
	float  a      = surface.roughness * surface.roughness;
	float3 mirror = 0;
	for (int i = 0; i < 2; i++) {
		float3 from   = i == 0 ? f->sun_direction : f->moon_direction;
		float3 bright = i == 0 ? light.sun : light.moon;
		float  side   = dot(surface.normal, from);
		if (side <= 0 || all(bright <= 0)) continue;
		float3 middle = normalize(from + to_us);
		float  up_    = saturate(dot(surface.normal, middle));
		float  curve  = up_ * up_ * (a * a - 1) + 1;
		float  facing = a * a / (PI * curve * curve);
		float  hidden = 0.5 / max(side * sqrt(view * view * (1 - a * a) + a * a) + view * sqrt(side * side * (1 - a * a) + a * a), 1e-4); // by other stones
		mirror += bright * side * facing * hidden * (0.04 + 0.96 * pow(1 - saturate(dot(from, middle)), 5));
	}
	// And the sky, which is all around.
	float3 sky = light.sky / PI * sky_mirrored(surface.roughness, view);
	float3 all_ = result.rgb + (mirror + sky) * surface.shine;
	return float4(all_, (result.a * dot(result.rgb, 1) + dot(sky, 1) * surface.shine) / max(dot(all_, 1), 1e-20));
}

// The light that gets to a place, before we know what is there.
public struct Light {
	public float3 sun, moon;      // on a surface that faces them, without shadows
	public float3 sky, reflected; // from above, and from the ground
	public Lamp_Light lamps;
};

public Light light_at(Frame_Constants *f, float3 relative) {
	float3 up     = up_at(f, relative);
	float  height = f->stretched_height + dot(relative, f->stretched_up);
	float  slope  = dot(up, f->sun_direction);
	Light light;
	light.sun       = sunlight_at(f, height, up);
	light.moon      = is_dark(slope) ? f->moon_light * sunlight_at(f, height, dot(up, f->moon_direction)) : 0;
	light.sky       = skylight_at(f, height, up);
	light.reflected = (light.sky + light.sun * max(slope, 0)) * GROUND_REFLECTS;
	light.lamps     = lamp_light(f, relative);
	// The sky above a city gives back a bit of its light, and clouds a lot more.
	if (slope < 0.02) light.sky += CITY_COLOR * city_light(f, relative, 0, slope) * lerp(0.03, 0.25, saturate(f->clouds->cover)) * exp(-max(height, 0) / 3000);
	return light;
}

// `through` is the color of the light that gets through it, such as in leaves. Then a tree in front of the Sun glows a bit.
public float4 surface_light(Frame_Constants *f, float3 color, float3 relative, float3 normal, float3 through) {
	Light light = light_at(f, relative);
	if (any(light.sun > 0) && (dot(normal, f->sun_direction) > 0 || any(through > 0))) light.sun *= sun_visible(f, relative);
	return surface_light(f, light, color, up_at(f, relative), normal, through);
}

// The same if the light is known, with shadows.
public float4 surface_light(Frame_Constants *f, Light light, float3 color, float3 up, float3 normal, float3 through) {
	float  side   = dot(normal, f->sun_direction);
	float3 direct = light.sun * (side > 0 ? color * side : through * -side) + light.moon * color * max(dot(normal, f->moon_direction), 0);
	// Surfaces facing up get light from the whole sky, those facing down only what the ground reflects, and walls half of both.
	float  facing = dot(normal, up);
	float3 around = color * lerp(light.reflected, light.sky, 0.5 + 0.5 * facing);
	// Lamps shine from the side on walls, from many directions.
	direct += color * light.lamps.direct * saturate(0.4 + 0.6 * facing);
	around += color * light.lamps.reflected * (0.5 - 0.5 * facing);
	float3 all    = direct + around;
	return float4(all / PI, dot(around, 1) / max(dot(all, 1), 1e-20));
}
