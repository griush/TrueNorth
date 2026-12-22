import frame;
import atmosphere;

struct Box_Vertex {
	float3 position;
	float3 normal;
};

struct Box_Constants {
	Frame_Constants *frame;
	Box_Vertex      *vertices;
	float4           rotation; // quaternion
	float3           position; // relative to the camera
	float3           size;
	float3           color;
};
[[vk::push_constant]] ConstantBuffer<Box_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // position relative to the camera
	float3 normal   : NORMAL;
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Box_Vertex vertex = constants.vertices[index];

	Varyings output;
	output.relative = constants.position + rotate(constants.rotation, vertex.position * constants.size);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = rotate(constants.rotation, vertex.normal);
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float3 up     = normalize(stretch(input.relative) + f->stretched_up * f->stretched_radius);
	float  height = f->stretched_height + dot(input.relative, f->stretched_up);
	float  slope  = dot(up, f->sun_direction);

	// Surfaces facing up get light from the whole sky, those facing down only what the ground reflects.
	float3 sunlight = sunlight_at(height, slope) * max(dot(input.normal, f->sun_direction), 0) / 3.14159;
	float3 skylight = skylight_at(height, slope, f->moon_light) * (0.65 + 0.35 * dot(input.normal, up)) / 3.14159 * 1.5;
	float3 light    = constants.color * (sunlight + skylight);

	float distance = length(input.relative);
	Air   air      = look_through(f, input.relative / distance, distance);
	return float4(tonemap(light * air.transmitted + air.light), 1);
}
