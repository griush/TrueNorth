module atmosphere;

import frame;
import numbers;
import shadow;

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

// From all stars together, and from the air itself, which glows a little. About 1 / 150 of the light of a full Moon.
public static const float3 NIGHT_SKY = float3(3.0e-7, 3.3e-7, 3.6e-7);

// By day, moonlight is too weak to matter.
public bool is_dark(float sun_slope) { return sun_slope < 0.05; }

// Light from the whole sky, by day and by night, on a surface facing up. `up` is where that is.
public float3 skylight_at(Frame_Constants *f, float height, float3 up) {
	float  slope = dot(up, f->sun_direction);
	float3 light = sky_at(f, height, slope) + NIGHT_SKY;
	// Real air has more dust than ours. It scatters some sunlight in all colors, so shadows are lighter and not that blue. With
	// this, the sky gives about 11% of all light on a clear day. Measurements say 10 to 15%.
	light += sunlight_at(f, height, slope) * (max(slope, 0) * 0.05 * exp(-max(height, 0) / 2000));
	if (is_dark(slope)) { light += f->moon_light * sky_at(f, height, dot(up, f->moon_direction)); }
	return light;
}

public struct Air {
	public float3 light;       // that it adds
	public float3 transmitted; // part of what is behind it that still reaches us
};

/*
Looking from the camera in this direction (length 1), up to this distance. More steps are more precise, but slower.
With `shadows`, air behind a mountain stays dark. Together with the lit air next to it, that makes beams of light.
*/
public Air look_through(Frame_Constants *frame, float3 direction, float distance, int steps = 12, bool shadows = true) {
	Air result;
	result.light       = 0;
	result.transmitted = 1;

	float3 stretched = stretch(direction);
	float  scale     = length(stretched);
	stretched       /= scale;
	distance        *= scale;

	float  height    = frame->stretched_height;
	float  r         = frame->stretched_radius;
	float  slope     = dot(stretched, frame->stretched_up);
	float3 sun       = normalize(stretch(frame->sun_direction));
	float  sun_slope = dot(sun, frame->stretched_up);
	float  sun_angle = dot(stretched, sun);
	float3 moon       = normalize(stretch(frame->moon_direction));
	float  moon_slope = dot(moon, frame->stretched_up);
	float  moon_angle = dot(stretched, moon);

	// From space, continue from the point where we enter the atmosphere. Otherwise distances would be so
	// large that heights are off by a kilometer.
	if (height > TOP) {
		shadows = false;
		float3 closest = (frame->stretched_up - stretched * slope) * r; // to the center, on our line
		float  c       = length(closest);
		if (slope >= 0 || c >= RADIUS + TOP) { return result; }
		float half_way = sqrt((RADIUS + TOP - c) * (RADIUS + TOP + c));
		distance -= -r * slope - half_way;
		height    = TOP;
		r         = RADIUS + TOP;
		slope     = -half_way / r;
		sun_slope = dot(sun, closest - stretched * half_way) / r;
		moon_slope = dot(moon, closest - stretched * half_way) / r;
	}

	// Until we leave it again, or hit something.
	float b   = r * slope;
	float end = min(-b + sqrt(max(b * b + (TOP - height) * (r + RADIUS + TOP), 0)), distance);
	if (end <= 0) { return result; }

	const float G = 0.76; // how much Mie scattering prefers going forward
	float rayleigh_phase = 3 / (16 * PI) * (1 + sun_angle * sun_angle);
	float mie_phase      = 3 / (8 * PI) * (1 - G * G) * (1 + sun_angle * sun_angle)
	                     / ((2 + G * G) * pow(1 + G * G - 2 * G * sun_angle, 1.5));

	// Beams only show when the Sun is low. Otherwise looking up shadows is a waste of time.
	shadows = shadows && frame->shadows->show_terrain != 0 && sun_slope > -0.05 && sun_slope < 0.4;
	bool dark = is_dark(sun_slope);

	// Short steps where it matters most: close to us, or at the end if we look down from high up, as most air is
	// near the ground.
	float at_end = smoothstep(3000, 20000, height - height_after(height, slope, end));

	float3 air   = 0;
	float2 above_shadow = shadows ? shadow_edge(frame->shadows, 0) : 0;
	for (int i = 0; i < steps; i++) {
		float from = float(i) / steps, to = float(i + 1) / steps;
		from = lerp(from * from, from * (2 - from), at_end) * end;
		to   = lerp(to * to, to * (2 - to), at_end) * end;
		float t = (from + to) / 2;

		float  h     = max(height_after(height, slope, t), 0);
		float3 here  = density(h) * (to - from);
		float3 above = transmitted(air + here / 2);

		// The Sun's slope also changes along the way, as the Earth curves.
		float s = (r * sun_slope + t * sun_angle) / (RADIUS + h);
		s = clamp(s, -1, 1);
		float3 sunlight = sunlight_at(frame, h, s);
		float3 around   = sky_at(frame, h, s);
		around += (around + sunlight * max(s, 0)) * GROUND_REFLECTS;
		if (shadows) {
			// Not just "is the middle in the shadow?", as then the edge of a shadow in the air is a hard line. Between two points,
			// the height above the shadow changes about evenly, so we know which part of the way is in the light.
			const int PIECES = 3;
			float lit = 0;
			for (int j = 1; j <= PIECES; j++) {
				float2 next = shadow_edge(frame->shadows, direction * (lerp(from, to, float(j) / PIECES) / scale));
				lit += part_above(above_shadow, next);
				above_shadow = next;
			}
			sunlight *= lit / PIECES;
		}
		result.light += above * sunlight * (RAYLEIGH * here.x * rayleigh_phase + MIE * here.y * mie_phase);

		if (dark) {
			float  m         = clamp((r * moon_slope + t * moon_angle) / (RADIUS + h), -1, 1);
			float3 moonlight = sunlight_at(frame, h, m) * (3 / (16 * PI) * (1 + moon_angle * moon_angle)) + sky_at(frame, h, m) / (2 * PI);
			result.light += above * moonlight * frame->moon_light * (RAYLEIGH * here.x + MIE * here.y);
		}
		result.light += above * (around + NIGHT_SKY) * (RAYLEIGH * here.x + MIE * here.y) / (2 * PI);
		air += here;
	}
	result.transmitted = transmitted(air);
	return result;
}

// What is left of light from this place, relative to the camera, and what the air on the way adds.
public float3 through_air(Frame_Constants *f, float3 light, float3 relative, int steps = 12) {
	float distance = length(relative);
	Air   air      = look_through(f, relative / distance, distance, steps);
	return light * air.transmitted + air.light;
}

/*
Light from a solid surface, lit by the Sun and the sky. The air in front of it comes later, with `through_air`.
`relative` is its position relative to the camera, and `normal` which way it faces.
*/
public float3 surface_light(Frame_Constants *f, float3 color, float3 relative, float3 normal) {
	float3 up     = up_at(f, relative);
	float  height = f->stretched_height + dot(relative, f->stretched_up);
	float  slope  = dot(up, f->sun_direction);

	float3 sunlight = sunlight_at(f, height, slope);
	float  facing   = max(dot(normal, f->sun_direction), 0);
	float3 direct   = any(sunlight > 0) && facing > 0 ? sunlight * facing * sun_visible(f, relative) : 0;
	if (is_dark(slope)) {
		direct += f->moon_light * sunlight_at(f, height, dot(up, f->moon_direction)) * max(dot(normal, f->moon_direction), 0);
	}

	// Surfaces facing up get light from the whole sky, those facing down only what the ground reflects, and walls half of both.
	float3 skylight  = skylight_at(f, height, up);
	float3 reflected = (skylight + sunlight * max(slope, 0)) * GROUND_REFLECTS;
	return color * (direct + lerp(reflected, skylight, 0.5 + 0.5 * dot(normal, up))) / PI;
}
