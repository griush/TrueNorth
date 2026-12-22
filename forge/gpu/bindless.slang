/*
Every texture created with gpu.texture_create, for all shaders. To use it, `import bindless;` and pass
the number from gpu.texture_index to the shader:

	float4 color = sample_texture(constants.texture, Sampler.Linear_Repeat, uv);

`uv` goes from (0, 0) at the top left to (1, 1) at the bottom right.
*/
module bindless;

// Must match gpu.Sampler.
public enum Sampler : uint {
	Nearest_Clamp,
	Linear_Clamp,
	Linear_Repeat,
};

[[vk::binding(0, 0)]] Texture2D<float4> textures[];
[[vk::binding(1, 0)]] SamplerState      samplers[3];

// GPUs run many pixels at once and assume they all read the same texture. NonUniformResourceIndex
// says that they may not.
public float4 sample_texture(uint texture, Sampler sampler, float2 uv) {
	return textures[NonUniformResourceIndex(texture)].Sample(samplers[uint(sampler)], uv);
}

// For when the GPU can't work out which mipmap to use. 0 is the full size, 1 half of it, and 1.5 a mix of 1 and 2.
public float4 sample_texture_mipmap(uint texture, Sampler sampler, float2 uv, float mipmap) {
	return textures[NonUniformResourceIndex(texture)].SampleLevel(samplers[uint(sampler)], uv, mipmap);
}
