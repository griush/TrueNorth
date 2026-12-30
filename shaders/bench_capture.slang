// Copies a texture to a buffer, for bench.odin.
import bindless;

struct Capture_Constants {
	uint  *pixels;
	uint   image;
	uint   width;
};
[[vk::push_constant]] ConstantBuffer<Capture_Constants> constants;

[shader("compute")] [numthreads(8, 8, 1)]
void capture_main(uint3 thread : SV_DispatchThreadID) {
	uint2 size;
	texture_size(constants.image, size);
	if (any(thread.xy >= size)) return;
	float3 c = saturate(sample_texture_mipmap(constants.image, Sampler.Nearest_Clamp, (float2(thread.xy) + 0.5) / float2(size), 0).rgb);
	c = select(c <= 0.0031308, c * 12.92, 1.055 * pow(c, 1 / 2.4) - 0.055);
	uint3 b = uint3(c * 255 + 0.5);
	constants.pixels[thread.y * constants.width + thread.x] = b.r | b.g << 8 | b.b << 16;
}
