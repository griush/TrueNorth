/*
Lamps that are too small to see their shape. See lights.odin.
*/
import frame;
import tile;
import exposure;
import atmosphere;
import screen;
import lamps;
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
float lamp_height(Light_Point p) { return p.kind >> 31 != 0 ? 11 : 7; } // m, over the ground

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Light_Point point  = constants.points[index / 6];
	Tile_Place  place  = tile_place(constants.tile, point.at);
	bool   street      = (point.kind & 0x3F) == 1;
	float3 relative    = constants.center + place.position + place.up * (point.height + (street ? lamp_height(point) : 0));
	float  distance    = length(relative);
	float  random      = (point.kind >> 8 & 0xFF) / 255.0;

	Varyings output;
	output.corner   = float2(square_corner(index)) * 2 - 1;
	output.position = asfloat(0x7FC00000); // then the GPU skips it
	output.color    = 0;
	float on = lamps_on(f, place.up, random);
	if (street) on *= lamp_part(f, distance, point.kind >> 6 & 3);
	if (on == 0) return output;

	// The spot is always a few pixels, so the further away, the less light in each of them.
	const float LAMP = 0.2; // m
	float pixel = 2 * length(f->up) / f->screen_height; // m, at a distance of 1 m
	float size  = max(1.5 * max(f->screen_height / 1440, 0.7), LAMP / distance / pixel); // half of a side, in pixels
	float part  = distance * pixel * size;
	float area  = PI / 4 * part * part; // m², of the curve in the fragment shader
	float3 light = tower_light(f, random) * CANDELA;
	if (street) {
		// Most of the light goes down, but from above we still see some of the lamp, and the bright spot below it.
		float down = dot(relative, place.up) / distance; // 1 if it's straight above us
		light = (is_orange(point) ? ORANGE_LAMP : WHITE_LAMP) * candela(point) * lerp(0.08, 0.6, smoothstep(-0.05, 0.3, down)) * CANDELA;
	}

	output.color        = light / area * on * air_until(f, relative).transmitted;
	output.position     = mul(f->camera, float4(relative, 1));
	output.position.xy += output.corner * size * 2 / f->screen_size * output.position.w;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * exp(-4 * dot(input.corner, input.corner))), 0);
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
	if ((point.kind & 0x3F) != 1 || on == 0) return output;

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
