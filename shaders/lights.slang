/*
Lamps that are too small to see their shape. See lights.odin.
*/
import frame;
import tile;
import exposure;
import atmosphere;
import screen;
import lamps;
import spot;
import numbers;

// These must match lights.odin.
struct Light_Point {
	float2 at;     // in quads of the tile
	float  height; // m above the sea
	uint   kind;   // 0 is on a tower and 1 a street lamp. The rest is explained in lights.odin.
};

struct Light_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	Light_Point     *points;
	float3           center; // of the tile, relative to the camera
	uint             map;
};
[[vk::push_constant]] ConstantBuffer<Light_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 corner   : CORNER; // -1 to 1
	nointerpolation float3 color : COLOR;
};

// As Light_Kind in lights.odin.
static const uint TOWER = 0, LAMP = 1, TAXI_EDGE = 2, TAXI_CENTER = 3, GUARD = 4, BEACON = 5, FLOOD = 6, APPROACH = 7, APPROACH_RED = 8, FLASH = 9;

// Red lights on towers: some always on, and others slowly go on and off, 30 times per minute.
float3 tower_light(Frame_Constants *f, float random) {
	float blink = 1;
	if (random > 0.5) {
		float moment = frac(f->seconds / 2 + random * 17);
		blink = smoothstep(0, 0.15, moment) * smoothstep(0.65, 0.45, moment) * 2;
	}
	return float3(1, 0.045, 0.02) * 900 * blink; // candela
}

float candela(Light_Point p)   { return (p.kind >> 16 & 0x3FFF) * 100.0; } // straight down
bool  is_orange(Light_Point p) { return (p.kind >> 30 & 1) != 0; }
float lamp_height(Light_Point p) { return (p.kind & 0x3F) == FLOOD ? 22 : p.kind >> 31 != 0 ? 11 : 7; } // m, over the ground

/*
What we see of the lights of an airport from here, in candela. `to_us` is the direction from the light.
The colors are those of the glass in front of a white lamp, as in runway_lights.slang.
*/
float3 airport_light(Frame_Constants *f, Light_Point p, float3 up, float3 to_us) {
	uint   kind    = p.kind & 0x3F;
	float  phase   = (p.kind >> 8 & 0xFF) / 255.0;
	float  heading = (p.kind >> 16 & 0x3FFF) * (2 * PI / 16384);
	float3 east    = normalize(cross(float3(0, 0, 1), up)), north = cross(up, east);
	float  high    = dot(to_us, up);
	// 1 if we look straight at it: we come from where planes with this heading come from.
	float  front   = -dot(to_us, east * sin(heading) + north * cos(heading)) / sqrt(max(1 - high * high, 1e-6));
	switch (kind) {
	case TAXI_EDGE:   return float3(0.03, 0.1, 1) * 25 * lerp(1, 0.4, saturate(high * 2));
	case TAXI_CENTER: return float3(0.03, 0.8, 0.3) * 40 * lerp(0.1, 1, smoothstep(0.6, 0.97, abs(front))) * lerp(1, 0.3, saturate(high * 3));
	case GUARD: {
		float moment = frac(f->seconds * 0.8 + phase);
		return float3(1, 0.5, 0.05) * 300 * smoothstep(0, 0.08, moment) * smoothstep(0.5, 0.42, moment) * lerp(0.05, 1, smoothstep(0.3, 0.9, front));
	}
	case BEACON: {
		// It turns 12 times per minute, and has a white light on one side and a green one on the other.
		float turn   = frac(f->seconds / 5 + phase + atan2(dot(to_us, east), dot(to_us, north)) / (2 * PI));
		float beam   = (turn < 0.5 ? turn : turn - 0.5) - 0.25;
		float3 color = turn < 0.5 ? float3(1, 0.88, 0.7) : float3(0.03, 0.8, 0.3);
		return color * (60000 * exp(-beam * beam / (0.012 * 0.012)) + 30) * lerp(1, 0.1, smoothstep(0.2, 0.6, high));
	}
	case APPROACH:     return float3(1, 0.88, 0.7) * 700 * lerp(0.01, 1, smoothstep(0.85, 0.98, front)) * lerp(1, 0.1, smoothstep(0.2, 0.5, high));
	case APPROACH_RED: return float3(1, 0.03, 0.015) * 350 * lerp(0.01, 1, smoothstep(0.85, 0.98, front)) * lerp(1, 0.1, smoothstep(0.2, 0.5, high));
	case FLASH: {
		// Twice per second, the furthest one first, like a ball that rolls to the runway.
		float moment = frac(f->seconds * 2 - phase);
		return float3(0.9, 0.95, 1.1) * 12000 * smoothstep(0.09, 0.0, moment) * lerp(0.01, 1, smoothstep(0.7, 0.95, front));
	}
	}
	return 0;
}

// m, over the ground
float airport_light_height(uint kind) {
	switch (kind) {
	case TAXI_EDGE:   return 0.35;
	case TAXI_CENTER: return 0.05;
	case GUARD:       return 0.8;
	case BEACON:      return 26;
	default:          return 0.1;
	}
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Light_Point point  = constants.points[index / 6];
	Tile_Place  place  = tile_place(constants.tile, point.at);
	uint   kind        = point.kind & 0x3F;
	bool   street      = kind == LAMP || kind == FLOOD;
	bool   airport     = !street && kind != TOWER;
	float3 relative    = constants.center + place.position + place.up * (point.height + (street ? lamp_height(point) : airport ? airport_light_height(kind) : 0));
	float  distance    = length(relative);
	float  random      = (point.kind >> 8 & 0xFF) / 255.0;

	Varyings output;
	output.corner   = float2(square_corner(index)) * 2 - 1;
	output.position = asfloat(0x7FC00000); // then the GPU skips it
	output.color    = 0;
	float on = lamps_on(f, place.up, random);
	if (kind >= GUARD && kind != FLOOD) on = lamps_on(f, place.up, 0.3); // their random number is something else
	if (street || kind == TAXI_EDGE || kind == TAXI_CENTER) on *= lamp_part(f, distance, point.kind >> 6 & 3);
	if (on == 0) return output;

	Spot spot = spot_at(f, distance, airport ? 0.1 : 0.2);
	float3 light = tower_light(f, random) * CANDELA;
	if (street) {
		// Most of the light goes down, but from above we still see some of the lamp, and the bright spot below it.
		float down = dot(relative, place.up) / distance; // 1 if it's straight above us
		light = (is_orange(point) ? ORANGE_LAMP : WHITE_LAMP) * candela(point) * lerp(0.08, 0.6, smoothstep(-0.05, 0.3, down)) * CANDELA;
	}

	if (airport) {
		light  = airport_light(f, point, place.up, -relative / distance);
		light *= close_light(light, distance) * CANDELA;
		if (all(light == 0)) return output;
		relative *= 0.998; // a bit closer to us, as far away the terrain isn't exact
	}

	output.color        = light / spot.area * on * air_until(f, relative).transmitted;
	output.position     = mul(f->camera, float4(relative, 1));
	output.position.xy += output.corner * spot.size * 2 / f->screen_size * output.position.w;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * spot_shape(input.corner)), 0);
}

// The maps of the light on the ground, see lamps.slang.
struct Map_Varyings {
	float4 position : SV_Position;
	float2 from     : FROM; // m from the lamp
	nointerpolation float3 color  : COLOR;
	nointerpolation float  height : HEIGHT; // m
};
static const float MAP_REACH = 5; // times its height

[shader("vertex")]
Map_Varyings map_vertex(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Lamp_Map    m      = f->lamps->maps[constants.map];
	Light_Point point  = constants.points[index / 6];
	Tile_Place  place  = tile_place(constants.tile, point.at);
	float3 from        = constants.center + place.position + place.up * point.height - m.center;

	Map_Varyings output;
	output.position = asfloat(0x7FC00000);
	output.from = 0; output.color = 0; output.height = 0;
	float on = lamps_on(f, place.up, (point.kind >> 8 & 0xFF) / 255.0);
	on *= lamp_part(f, length(from + m.center), point.kind >> 6 & 3);
	uint kind = point.kind & 0x3F;
	if (kind != LAMP && kind != FLOOD || on == 0) return output;

	// Glass sends the light to the sides, as if the lamp was higher. In the large maps it's as wide as a pixel, with the same light in total.
	output.height   = max(lamp_height(point) * 1.3, 1.4 * m.half_size / LAMP_MAP_PIXELS * 2);
	output.from     = (float2(square_corner(index)) * 2 - 1) * output.height * MAP_REACH;
	float2 at       = (float2(dot(from, m.east), dot(from, m.north)) + output.from) / m.half_size;
	output.position = float4(at, 0.5, 1);
	float light     = candela(point) * on;
	output.color    = float3(is_orange(point) ? 0 : light, is_orange(point) ? light : 0, light * dot(from, m.up) * LAMP_HEIGHTS);
	return output;
}

[shader("fragment")]
float4 map_fragment(Map_Varyings input) : SV_Target {
	// The further away, the weaker, and the more it comes from the side.
	float h = input.height, square = dot(input.from, input.from);
	float end = saturate(1 - square / (h * h * MAP_REACH * MAP_REACH));
	return float4(input.color * h / pow(h * h + square, 1.5) * end * end, 0);
}
