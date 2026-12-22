module atmosphere;

import frame;

/*
Why the sky is blue: air scatters blue light more than red. We follow every line of sight, and add up the
sunlight that air along the way scatters towards us. The same calculation gives red sunsets, where light
went through so much air that all blue is gone, haze over distant mountains, and black space higher up.

	Rayleigh scattering: air itself. Mostly blue, in all directions.
	Mie scattering:      dust and droplets. All colors, mostly forwards, as the glow around the Sun.
	Ozone:               absorbs some orange, which keeps the sky blue after sunset.

Light can scatter many times before it reaches us, but following all of that is too slow. We follow it once,
and then pretend that the rest comes evenly from the whole sky (`skylight_at`), which is a rough guess.

The Earth is not a perfect sphere, which would make this harder. So we stretch space along its axis by
0.3% until it is one. "Stretched" values have been through that, and `stretch` does it to directions.

Heights need care. An f32 is only precise to half a meter at the Earth's radius, so we never subtract two
distances from the center, but rearrange formulas to start from the height, calculated on the CPU in f64.
*/

static const float RADIUS = 6378137; // of the stretched Earth
static const float TOP    = 100000;  // height where we stop looking for air

static const float3 RAYLEIGH = float3(5.8, 13.5, 33.1) * 1e-6; // scattered per meter, at sea level
static const float  MIE      = 4e-6;
static const float3 OZONE    = float3(0.65, 1.88, 0.085) * 1e-6; // absorbed per meter, at 25 km

static const float  PI       = 3.14159265;
static const float3 SUNLIGHT = float3(20); // above the atmosphere. Chosen with `tonemap` to look good.

public float3 stretch(float3 direction) {
	return direction * float3(1, 1, 1.00336409); // equator radius / pole radius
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

// How much sunlight arrives at this height, when the Sun is at this slope.
public float3 sunlight_at(float height, float slope) {
	height = clamp(height, 0, TOP);
	float r = RADIUS + height;

	// If the Sun is below the horizon, its light passes closest to the Earth somewhere on the way.
	float lowest = height - r * slope * slope / (1 + sqrt(saturate(1 - slope * slope)));
	float shadow = slope < 0 ? smoothstep(-3000, 1000, lowest) : 1;
	if (shadow == 0) { return 0; }

	const int STEPS = 8;
	float b      = r * slope;
	float length = -b + sqrt(max(b * b + (TOP - height) * (RADIUS + TOP + r), 0));
	float3 air   = 0;
	for (int i = 0; i < STEPS; i++) {
		// Shorter steps at the start, as that's where most of the air is when looking up.
		float a = float(i) / STEPS, c = float(i + 1) / STEPS;
		float from = a * a * length, to = c * c * length;
		air += density(max(height_after(height, slope, (from + to) / 2), 0)) * (to - from);
	}
	return SUNLIGHT * transmitted(air) * shadow;
}

// Light from the whole sky on a surface facing up.
public float3 skylight_at(float height, float slope, float moon_light) {
	float day = smoothstep(-0.2, 0.3, slope);
	return float3(0.35, 0.6, 1.0) * (1.6 * day * day * exp(-max(height, 0) / 9000))
	     + float3(0.5, 0.65, 1.0) * (0.016 + 0.1 * moon_light); // stars, and the Moon
}

public struct Air {
	public float3 light;       // that it adds
	public float3 transmitted; // part of what is behind it that still reaches us
};

// Looking from the camera in this direction (length 1), up to this distance.
public Air look_through(Frame_Constants *frame, float3 direction, float distance) {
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

	// From space, continue from the point where we enter the atmosphere. Otherwise distances would be so
	// large that heights are off by a kilometer.
	if (height > TOP) {
		float3 closest = (frame->stretched_up - stretched * slope) * r; // to the center, on our line
		float  c       = length(closest);
		if (slope >= 0 || c >= RADIUS + TOP) { return result; }
		float half_way = sqrt((RADIUS + TOP - c) * (RADIUS + TOP + c));
		distance -= -r * slope - half_way;
		height    = TOP;
		r         = RADIUS + TOP;
		slope     = -half_way / r;
		sun_slope = dot(sun, closest - stretched * half_way) / r;
	}

	// Until we leave it again, or hit something.
	float b   = r * slope;
	float end = min(-b + sqrt(max(b * b + (TOP - height) * (r + RADIUS + TOP), 0)), distance);
	if (end <= 0) { return result; }

	const float G = 0.76; // how much Mie scattering prefers going forward
	float rayleigh_phase = 3 / (16 * PI) * (1 + sun_angle * sun_angle);
	float mie_phase      = 3 / (8 * PI) * (1 - G * G) * (1 + sun_angle * sun_angle)
	                     / ((2 + G * G) * pow(1 + G * G - 2 * G * sun_angle, 1.5));

	const int STEPS = 24;
	float3 air = 0;
	for (int i = 0; i < STEPS; i++) {
		float from = float(i) / STEPS, to = float(i + 1) / STEPS;
		from = from * from * end; // shorter steps close to us
		to   = to * to * end;
		float t = (from + to) / 2;

		float  h     = max(height_after(height, slope, t), 0);
		float3 here  = density(h) * (to - from);
		float3 above = transmitted(air + here / 2);

		// The Sun's slope also changes along the way, as the Earth curves.
		float s = (r * sun_slope + t * sun_angle) / (RADIUS + h);
		s = clamp(s, -1, 1);
		result.light += above * sunlight_at(h, s) * (RAYLEIGH * here.x * rayleigh_phase + MIE * here.y * mie_phase);
		result.light += above * skylight_at(h, s, frame->moon_light) * (RAYLEIGH * here.x + MIE * here.y) / (2 * PI);
		air += here;
	}
	result.transmitted = transmitted(air);
	return result;
}

// Screens can only show a small range of light. Bright things approach white, without ever reaching it.
public float3 tonemap(float3 light) {
	return 1 - exp(-light * 0.6);
}
