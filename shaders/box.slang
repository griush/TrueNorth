struct Box_Vertex {
	float3 position;
	float3 normal;
};

struct Box_Constants {
	float4x4    camera;
	Box_Vertex *vertices; // a pointer in GPU memory
	float4      rotation; // quaternion
	float3      position; // relative to the camera
	float3      size;
	float3      color;
};

[[vk::push_constant]] ConstantBuffer<Box_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 normal   : NORMAL;
};

// Rotates `v` by quaternion `q`: the usual q * v * conjugate(q), simplified.
float3 rotate(float4 q, float3 v) {
	float3 t = 2 * cross(q.xyz, v);
	return v + q.w * t + cross(q.xyz, t);
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Box_Vertex vertex = constants.vertices[index];

	Varyings output;
	float3 position = constants.position + rotate(constants.rotation, vertex.position * constants.size);
	output.position = mul(constants.camera, float4(position, 1));
	output.normal   = rotate(constants.rotation, vertex.normal);
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	const float3 to_sun = normalize(float3(-0.5, -0.7, 0.8));

	// A surface gets less light the more it faces away from the sun. The sky lights all sides a bit.
	float light = 0.25 + 0.75 * max(dot(input.normal, to_sun), 0);
	return float4(constants.color * light, 1);
}
