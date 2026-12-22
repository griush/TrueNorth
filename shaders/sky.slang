/*
The sky, the Sun and the Moon: everything behind the terrain. Terrain includes the sea, but until its tiles are
loaded, this fills in for them with water. There is no geometry: for every pixel we
follow the line of sight, and calculate what it hits.
*/
import frame;
import atmosphere;
import sea;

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

	float3    relative = input.direction * max(distance, 1e-3);
	Sea_Point point    = sea_point(f, relative);

	float3 light = 0;
	if (distance > f->near) {
		light = sea_light(f, relative, point);
	} else {
		distance = -1;

		// These directions are so close together that dot products lose all precision. The sine doesn't.
		float sun_offset = length(cross(direction, f->sun_direction));
		if (dot(direction, f->sun_direction) > 0 && sun_offset < 0.00465) {
			light += 40;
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
	float3 color = tonemap(light * air.transmitted + air.light);

	// Screens have only 256 steps of brightness, which is visible as bands in a smooth sky. A bit of noise,
	// smaller than one step, hides them.
	float noise = frac(52.9829189 * frac(dot(input.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
	return float4(color + noise * max(sqrt(color), 0.03) / 255, 1);
}
