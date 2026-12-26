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
	uint   kind;   // and then 8 random bits
};

struct Light_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	Light_Point     *points;
	float3           center; // of the tile, relative to the camera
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

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Light_Point point  = constants.points[index / 6];
	Tile_Place  place  = tile_place(constants.tile, point.at);
	float3 relative    = constants.center + place.position + place.up * point.height;
	float  distance    = length(relative);
	float  random      = (point.kind >> 8 & 0xFF) / 255.0;

	Varyings output;
	output.corner   = float2(square_corner(index)) * 2 - 1;
	output.position = asfloat(0x7FC00000); // then the GPU skips it
	output.color    = 0;
	float on = lamps_on(f, place.up, random);
	if (on == 0) return output;

	// The spot is always a few pixels, so the further away, the less light in each of them.
	const float LAMP = 0.2; // m
	float pixel = 2 * length(f->up) / f->screen_height; // m, at a distance of 1 m
	float size  = max(1.5 * max(f->screen_height / 1440, 0.7), LAMP / distance / pixel); // half of a side, in pixels
	float part  = distance * pixel * size;
	float area  = PI / 4 * part * part; // m², of the curve in the fragment shader
	float3 light = tower_light(f, random) * CANDELA;

	output.color        = light / area * on * air_until(f, relative).transmitted;
	output.position     = mul(f->camera, float4(relative, 1));
	output.position.xy += output.corner * size * 2 / f->screen_size * output.position.w;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * exp(-4 * dot(input.corner, input.corner))), 0);
}
