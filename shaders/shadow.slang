/*
Mountain shadows, for a square of land. We have an image of it from above, with the height of every point. From each
point we go towards the Sun, one pixel at a time. If the land there is high, you can only see the Sun over it from high
enough: from its height, minus how much the sunlight goes down on the way here. The highest of all of those counts.

We do this for the top and the bottom edge of the Sun. In between, you see a part of it.

Following the light over 100 km in steps of 8 m would be too slow. But the next level, with larger pixels, already knows
the answer from a place further on. So every level only goes a short way, and takes the rest from the next one.
*/
import frame;
import bindless;

struct Shadow_Constants {
	Shadows *shadows;
	int      level;
};
[[vk::push_constant]] ConstantBuffer<Shadow_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 at       : AT; // meters east and north from the center
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = float2(index == 1 ? 3 : -1, index == 2 ? 3 : -1);
	Varyings output;
	output.position = float4(corner, 0, 1);
	output.at       = corner * constants.shadows->levels[constants.level].size / 2;
	return output;
}

float2 to_uv(float2 at, float size) {
	return float2(0.5 + at.x / size, 0.5 - at.y / size);
}

// How far below the ground to start. Any height will do that is lower than everything.
static const float NOTHING = -1e7;

[shader("fragment")]
float2 fragment_main(Varyings input) : SV_Target {
	Shadows     *s     = constants.shadows;
	Shadow_Level level = s->levels[constants.level];
	bool   last  = constants.level == SHADOW_LEVELS - 1;
	float  pixel = level.size / SHADOW_PIXELS;

	const int STEPS = last ? 110 : 64;
	float2 highest = NOTHING;
	float  t       = 1.5 * pixel; // not at 0, as the ground would cover itself
	for (int i = 0; i < STEPS; i++) {
		float2 at = input.at + s->sun_across * t;
		if (max(abs(at.x), abs(at.y)) > level.size / 2) { break; }
		float height = sample_texture_mipmap(level.heights, Sampler.Linear_Clamp, to_uv(at, level.size), 0).x;
		highest = max(highest, height - t * s->sun_slopes);
		t += last ? pixel * (1 + i / 64.0) : pixel; // the last one has to go on for longer
	}
	if (!last) {
		// It also starts 1.5 of its own pixels further, so this overlaps a bit.
		Shadow_Level next = s->levels[constants.level + 1];
		float  further = 54 * pixel;
		float3 from    = level.center - next.center;
		float2 at      = input.at + float2(dot(from, s->east), dot(from, s->north)) + s->sun_across * further;
		highest = max(highest, sample_texture_mipmap(next.shadow, Sampler.Linear_Clamp, to_uv(at, next.size), 0).xy - further * s->sun_slopes);
	}
	return highest;
}
