module lamps;

import frame;
import bindless;

// Sunlight in space is about 128,000 lux, and in our units that is 20 (SUNLIGHT in atmosphere.slang). So this is one candela per m².
public static const float CANDELA = 20.0 / 128000;

// From 0 to 1: lamps turn on when it gets dark, but not all at the same moment.
public float lamps_on(Frame_Constants *f, float3 up, float random) {
	float late = lerp(0.02, -0.035, random); // from 1 degree above the horizon to 2 below it
	return smoothstep(late + 0.004, late - 0.004, dot(up, f->sun_direction));
}

/*
How much of a lamp is left at this distance. Only detailed tiles have all of them, and each level after it has half as many. Tiles are replaced
at `lamp_reach`, 2 times that, and so on, so a lamp that the next level doesn't have must be gone before that. The others take over its light.
*/
public float lamp_part(Frame_Constants *f, float distance, uint until) {
	float4 left = 1 - smoothstep(0.5, 0.95, distance / (f->lamp_reach * float4(1, 2, 4, 8)));
	return left[until] / max(dot(left, float4(0.5, 0.25, 0.125, 0.125)), 0.125);
}

// Where there are no lamps anymore, and the photo from space takes over.
public float lamps_end(Frame_Constants *f, float distance) { return smoothstep(0.5, 0.95, distance / (f->lamp_reach * 8)); }

public static const float LAMP_HEIGHTS = 0.01;

// The two kinds of street lamps: LEDs, and the older ones with sodium. Both are as bright for our eyes.
public static const float3 WHITE_LAMP  = float3(1.35, 0.95, 0.5);
public static const float3 ORANGE_LAMP = float3(2.1, 0.76, 0.06);

// The usual mix of both, which is the color of a city from far away.
public static const float3 CITY_COLOR = WHITE_LAMP * 0.7 + ORANGE_LAMP * 0.3;

// What street lamps give to a place: straight from them, for a surface that faces up, and what the ground reflects, for one that faces down.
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
	float  above = (up - sum.z / LAMP_HEIGHTS) / all; // m, over the ground that they light up
	float3 color = (WHITE_LAMP * sum.x + ORANGE_LAMP * sum.y) * CANDELA; // a lux is what one candela gives at 1 m
	// Lamps only shine down. Above them there is only what the street reflects.
	light.direct    = color * smoothstep(10, 5, above);
	light.reflected = color * 0.2 * exp(-max(above, 0) / 20);
	return light;
}
