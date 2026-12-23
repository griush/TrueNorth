/*
The whole sky as seen from the water below the camera, for its reflections. Following the light through the air for every pixel of
water would be slow, and the sky changes little from one direction to the next. So a small image is enough.

Left to right it goes from north through east, south and west back to north, and down in the image from the horizon to straight up. There are more rows
close to the horizon, as most changes there.
*/
import frame;
import atmosphere;

struct Mirror_Constants {
	Frame_Constants *frame; // of a camera just above the water
};
[[vk::push_constant]] ConstantBuffer<Mirror_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 uv       : UV;
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = float2(index == 1 ? 3 : -1, index == 2 ? 3 : -1);
	Varyings output;
	output.position = float4(corner, 0, 1);
	output.uv       = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float angle  = input.uv.x * 2 * PI;
	float height = input.uv.y * input.uv.y; // see `mirrored_sky` in sea.slang
	float3 direction = (f->east * sin(angle) + f->north * cos(angle)) * sqrt(1 - height * height) + f->local_up * height;
	return float4(look_through(f, direction, 1e12, 16, false).light + NIGHT_SKY / PI, 1);
}
