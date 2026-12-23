/*
The sky, the Sun and the Moon: everything behind the terrain. Terrain includes the sea, but until its tiles are
loaded, this fills in for them with water. There is no geometry: for every pixel we
follow the line of sight, and calculate what it hits.
*/
import frame;
import atmosphere;
import sea;

// The surface of the Sun. It should be 300000: 20 of sunlight, from such a small circle. But this is the most our image can
// hold, with some space left for the rest.
static const float SUN      = 60000;
static const float SUN_SIZE = 0.00465; // radians, from the center to the edge

struct Sky_Constants {
	Frame_Constants *frame;
};
[[vk::push_constant]] ConstantBuffer<Sky_Constants> constants;

struct Varyings {
	float4 position  : SV_Position;
	float3 direction : DIRECTION; // line of sight. Advances 1 meter along `forward`, so it is not of length 1.
};

// One triangle, large enough to cover the whole screen: corners at (-1, -1), (3, -1) and (-1, 3).
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = float2(index == 1 ? 3 : -1, index == 2 ? 3 : -1);

	Varyings output;
	output.position  = float4(corner, 0, 1);
	output.direction = constants.frame->forward + constants.frame->right * corner.x + constants.frame->up * corner.y;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.direction);
	float  distance  = hit_sea(f, input.direction);
	float  pixel     = max(length(fwidth(direction)) / sqrt(2), 1e-7); // how large one is, in radians

	float3    relative = input.direction * max(distance, 1e-3);
	Sea_Point point    = sea_point(f, relative);

	float3 light = 0;
	if (distance > f->near) {
		light = sea_light(f, relative, point);
	} else {
		distance = -1;

		// These directions are so close together that dot products lose all precision. The sine doesn't.
		float sun_offset = length(cross(direction, f->sun_direction));
		if (dot(direction, f->sun_direction) > 0) {
			// A smooth edge of one pixel, or its light would flicker while it moves.
			light += SUN * saturate((SUN_SIZE - sun_offset) / pixel + 0.5);
		}

		float3 moon = f->moon_direction;
		float  edge = length(cross(direction, moon)) / f->moon_size; // 0 in the center, 1 at the edge
		if (dot(direction, moon) > 0 && edge < 1) {
			float3 sideways = (direction - moon * dot(direction, moon)) / f->moon_size;
			float3 normal   = normalize(sideways - moon * sqrt(1 - edge * edge));
			// The Sun is so far away that it shines on the Moon from the same direction as on us.
			light += 2.4 * max(dot(normal, f->sun_direction), 0) + 0.008;
		}
	}

	float reach = distance > 0 ? distance * length(input.direction) : 1e12;
	Air air = look_through(f, direction, reach);
	return float4(light * air.transmitted + air.light, 1);
}
