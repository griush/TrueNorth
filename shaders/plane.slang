import frame;
import exposure;
import atmosphere;
import numbers;
import screen;
import shadow;

struct Plane_Vertex {
	float3 position; // in the plane's axes
	float3 normal;
	float4 color;    // alpha is only used for the propeller
	float  gloss;    // how much it reflects when looking straight at it: paint 0.04, glass a bit more
};

struct Plane_Constants {
	Frame_Constants *frame;
	Plane_Vertex    *vertices;
	float4           rotation; // quaternion
	float3           position; // relative to the camera
};
[[vk::push_constant]] ConstantBuffer<Plane_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // position relative to the camera
	float3 normal   : NORMAL;
	float4 color    : COLOR;
	float  gloss    : GLOSS;
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Plane_Vertex vertex = constants.vertices[index];

	Varyings output;
	output.relative = constants.position + rotate(constants.rotation, vertex.position);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = rotate(constants.rotation, vertex.normal);
	output.color    = vertex.color;
	output.gloss    = vertex.gloss;
	return output;
}

// For shadows, only the depth counts.
struct Depth_Varyings {
	float4 position : SV_Position;
	float  opacity  : OPACITY;
};

[shader("vertex")]
Depth_Varyings depth_vertex(uint index : SV_VulkanVertexID) {
	Varyings v = vertex_main(index);
	Depth_Varyings output;
	output.position = v.position;
	output.opacity  = v.color.a;
	return output;
}

// The turning propeller only stops a part of the light, but depth can't be half there. So we leave out random pixels. The shadow
// is a mix of many of them, which makes it even again.
[shader("fragment")]
void depth_fragment(Depth_Varyings input) {
	if (input.opacity <= pixel_noise(input.position.xy)) discard;
}

static const float SHININESS = 300; // the higher, the smaller the reflection of the Sun

float4 plane_light(Varyings input) {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.relative);
	float3 normal    = normalize(input.normal);
	float4 light     = surface_light(f, input.color.rgb, input.relative, normal);

	// "Fresnel": everything smooth is like a mirror when seen from the side. Schlick's approximation of it.
	float3 mirrored = reflect(direction, normal);
	float  mirror   = input.gloss * (1 + 24 * pow(1 - saturate(abs(dot(direction, normal))), 5));
	float  upward   = dot(mirrored, f->local_up);
	// The sky, or the ground, which is a lot darker.
	float3 seen = skylight_at(f, f->height, f->local_up) / PI * lerp(0.2, 1, smoothstep(-0.1, 0.1, upward));
	seen += sunlight_at(f, f->height, f->local_up) * pow(saturate(dot(mirrored, f->sun_direction)), SHININESS) * 10 * sun_visible(f, input.relative);
	light = lerp(light, float4(seen, 0), saturate(mirror));

	return stored(f, through_air(air_until(f, input.relative), light));
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target { return float4(plane_light(input).rgb, input.color.a); }

// Everything that isn't the propeller. 2 less says that this is the plane, see `surface_light`.
[shader("fragment")]
float4 solid_fragment(Varyings input) : SV_Target { return plane_light(input) - float4(0, 0, 0, 2); }
