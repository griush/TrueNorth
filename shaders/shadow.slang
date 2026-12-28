/*
Terrain shadows for one cascade. The input is a top-view height map. From each texel a ray is marched towards the Sun, one texel per step. Each terrain
sample along it requires a minimum height at the origin for a line of sight to the Sun: the sample height minus the descent of the light over that
distance. The result is the maximum over all samples.

This is computed for the upper and the lower limb of the Sun, which define the penumbra.

Marching 100 km in steps of 8 m would be too expensive, so each cascade only covers a short distance, and continues with the result of the next coarser
cascade.
*/
import frame;
import bindless;
import screen;

struct Shadow_Constants {
	Shadows *shadows;
	int      level;
};
[[vk::push_constant]] ConstantBuffer<Shadow_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 at       : AT; // m, east and north of the center
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = screen_corner(index);
	Varyings output;
	output.position = float4(corner, 0, 1);
	output.at       = corner * constants.shadows->levels[constants.level].size / 2;
	return output;
}

// Initial value below any terrain.
static const float NOTHING = -1e7;

[shader("fragment")]
float2 fragment_main(Varyings input) : SV_Target {
	Shadows     *s     = constants.shadows;
	Shadow_Level level = s->levels[constants.level];
	bool   last  = constants.level == SHADOW_LEVELS - 1;
	float  pixel = level.size / SHADOW_PIXELS;

	const int STEPS = last ? 110 : 64;
	float2 highest = NOTHING;
	float  t       = 1.5 * pixel; // offset against self-shadowing
	for (int i = 0; i < STEPS; i++) {
		float2 at = input.at + s->sun_across * t;
		if (max(abs(at.x), abs(at.y)) > level.size / 2) { break; }
		float height = sample_texture_mipmap(level.heights, Sampler.Linear_Clamp, level_uv(at / level.size), 0).x;
		highest = max(highest, height - t * s->sun_slopes);
		t += last ? pixel * (1 + i / 64.0) : pixel; // the last cascade covers a longer distance
	}
	if (!last) {
		// The next cascade starts at an offset of 1.5 of its own texels, so the ranges overlap.
		Shadow_Level next = s->levels[constants.level + 1];
		float  further = 54 * pixel;
		float3 from    = level.center - next.center;
		float2 at      = input.at + float2(dot(from, s->east), dot(from, s->north)) + s->sun_across * further;
		highest = max(highest, sample_texture_mipmap(next.shadow, Sampler.Linear_Clamp, level_uv(at / next.size), 0).xy - further * s->sun_slopes);
	}
	return highest;
}
