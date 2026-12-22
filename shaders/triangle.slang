// Must match the structs with the same names in main.odin.
struct Vertex {
	float2 position;
	float3 color;
};

struct Triangle_Constants {
	Vertex *vertices; // a pointer in GPU memory
	float2  offset;
	float2  scale;
};

[[vk::push_constant]] ConstantBuffer<Triangle_Constants> constants;

// What the vertex shader hands over. The GPU blends `color` between the three corners.
struct Varyings {
	float4 position : SV_Position;
	float3 color    : COLOR;
};

// Runs once per vertex, and decides where it goes on the screen.
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Vertex vertex = constants.vertices[index];

	Varyings output;
	output.position = float4(vertex.position * constants.scale + constants.offset, 0, 1);
	output.color    = vertex.color;
	return output;
}

// Runs once per pixel covered by the triangle, and decides its color.
[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(input.color, 1);
}
