module lamps;

import frame;
import bindless;

// cd/m² in render units: solar illuminance outside of the atmosphere is about 128,000 lux, or 20 units (SUNLIGHT in atmosphere.slang).
public static const float CANDELA = 20.0 / 128000;

// Switch-on state of lamps at dusk, 0 to 1, with random variation.
public float lamps_on(Frame_Constants *f, float3 up, float random) {
	float late = lerp(0.02, -0.035, random); // solar elevation from 1 to -2 degrees
	return smoothstep(late + 0.004, late - 0.004, dot(up, f->sun_direction));
}

/*
Distance fade of a lamp. The finest tiles contain all lamps, and each coarser level half as many. Levels switch at `lamp_reach`, 2 times that, and so
on, so lamps missing from the next level are faded out before. The remaining lamps compensate for the lost light.
*/
public float lamp_part(Frame_Constants *f, float distance, uint until) {
	float4 left = 1 - smoothstep(0.5, 0.95, distance / (f->lamp_reach * float4(1, 2, 4, 8)));
	return left[until] / max(dot(left, float4(0.5, 0.25, 0.125, 0.125)), 0.125);
}

// Transition from individual lamps to the night lights map.
public float lamps_end(Frame_Constants *f, float distance) { return smoothstep(0.5, 0.95, distance / (f->lamp_reach * 8)); }

public static const float LAMP_HEIGHTS = 0.01;

/*
Color of a black body in linear sRGB with a luminance of 1, relative to the white balance of the eye under artificial light. The ratios of red and blue
to green are power laws of the temperature in K, within a few percent from 2700 to 6500 K.
*/
public float3 black_body(float temperature) {
	const float WHITE = 3500; // K
	float  ratio = temperature / WHITE;
	float3 color = float3(1 / ratio, 1, pow(ratio, 1.63));
	return color / dot(color, float3(0.2126, 0.7152, 0.0722));
}

// The two types of street lamps: LED, as `black_body(2700)`, and high-pressure sodium, with equal luminance.
public static const float3 WHITE_LAMP  = float3(1.25, 0.96, 0.63);
public static const float3 ORANGE_LAMP = float3(2.1, 0.76, 0.06);

// Average mix, for the color of distant cities.
public static const float3 CITY_COLOR = WHITE_LAMP * 0.7 + ORANGE_LAMP * 0.3;

// Part of the intensity of a beam in the direction of `from`, which is relative to the lamp.
public float beam_part(float3 forward, float3 right, float2 spread, float3 from) {
	float along = dot(from, forward);
	if (along <= 0) return 0;
	float2 at = float2(dot(from, right), dot(from, cross(right, forward))) / (along * spread);
	return exp(-2.302585 * dot(at, at));
}

// Irradiance of surfaces that face the landing and taxi lights, and the direction towards them. They are close together, so one direction is enough. Objects
// don't cast shadows in it.
public struct Beam_Light {
	public float3 light, from;
};

public Beam_Light beams_at(Frame_Constants *f, float3 relative) {
	Beam_Light all_ = { 0, 0 };
	for (uint i = 0; i < f->lamps->beam_count; i++) {
		Beam   b      = f->lamps->beams[i];
		float3 from   = relative - b.position;
		float  square = max(dot(from, from), 0.01);
		float3 light  = b.candela * (beam_part(b.forward, b.right, b.spread, from) / square * CANDELA);
		if (light.g < 1e-12) continue; // invisible, and too small for the direction
		all_.light   += light;
		all_.from    -= from / sqrt(square) * light.g;
	}
	if (all_.light.g > 0) all_.from = normalize(all_.from);
	return all_;
}

// Street lamp irradiance: direct for upward surfaces, and reflected by the ground for downward surfaces.
public struct Lamp_Light {
	public float3 direct, reflected;
};

public Lamp_Light lamp_light(Frame_Constants *f, float3 relative) {
	Lamp_Light light = { 0, 0 };
	if (f->lamps->show == 0) return light;
	float3 sum  = 0;
	float  left = 1, up = 0;
	for (int i = 0; i < LAMP_MAPS && left > 0.001; i++) {
		Lamp_Map m    = f->lamps->maps[i];
		float3   from = relative - m.center;
		float2   at   = float2(dot(from, m.east), dot(from, m.north)) / m.half_size;
		float  counts = left * smoothstep(1, 0.85, max(abs(at.x), abs(at.y)));
		if (counts == 0) continue;
		float3 here = sample_texture_mipmap(m.texture, Sampler.Linear_Clamp, level_uv(at / 2), 0).rgb;
		sum  += here * counts;
		up   += dot(from, m.up) * (here.x + here.y) * counts;
		left -= counts;
	}
	float all = sum.x + sum.y;
	if (all < 1e-4) return light;
	float  above = (up - sum.z / LAMP_HEIGHTS) / all; // m above the lit surface
	float3 color = (WHITE_LAMP * sum.x + ORANGE_LAMP * sum.y) * CANDELA; // 1 cd at a distance of 1 m results in 1 lux
	// Lamps have a downward distribution, so above them only the reflected component remains.
	light.direct    = color * smoothstep(10, 5, above);
	light.reflected = color * 0.2 * exp(-max(above, 0) / 20);
	return light;
}
