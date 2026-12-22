/*
The water that covers the Earth, the sky, the Sun and the Moon. There is no geometry: for every pixel we
follow the line of sight, and calculate what it hits.
*/
import frame;
import atmosphere;
import sea;

struct Earth_Constants {
	Frame_Constants *frame;
};
[[vk::push_constant]] ConstantBuffer<Earth_Constants> constants;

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

struct Pixel {
	float4 color : SV_Target;
	float  depth : SV_Depth;
};

/*
Where the line of sight hits the sea, as a multiple of `direction`, or -1. The sea can be made `lower`, in meters.

In stretched space the Earth is a sphere, and this is the usual quadratic equation a*t² + 2*b*t + c = 0.
`surface_term` is c, which is a difference of two huge numbers, so it comes from the CPU. Dividing by the root
instead of subtracting it also avoids losing precision.
*/
float hit_sea(float3 direction, float lower) {
	Frame_Constants *f = constants.frame;
	const float RADIUS = 6378137;
	float3 d = stretch(direction);

	// From space even that is not precise enough. There we use the point of the line that is closest to
	// the center of the Earth, and go back from it.
	if (f->stretched_height > 100000) {
		float  l       = length(d);
		float  slope   = dot(d / l, f->stretched_up);
		float3 closest = (f->stretched_up - d / l * slope) * f->stretched_radius;
		float  c       = length(closest);
		float  radius  = RADIUS - lower;
		if (slope >= 0 || c > radius) { return -1; }
		return (-f->stretched_radius * slope - sqrt((radius - c) * (radius + c))) / l;
	}

	float a = dot(d, d);
	float b = dot(d, f->stretched_up) * f->stretched_radius;
	float c = f->surface_term + lower * 2 * RADIUS;
	float discriminant = b * b - a * c;
	if (discriminant < 0 || b >= 0 || c < 0) { return -1; }
	return c / (-b + sqrt(discriminant));
}

[shader("fragment")]
Pixel fragment_main(Varyings input) {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.direction);
	float  distance  = hit_sea(input.direction, 0);

	float3 sea       = sea_light(f, input.direction * max(distance, 1e-3));

	float3 light = 0;
	Pixel output;
	if (distance > f->near) {
		light = sea;
		/*
		Terrain also has sea in it, and the two should not fight for the same pixels. So for the depth the sea
		is a bit lower, and terrain wins. This also keeps land dry that is lower than the sea. From far away
		numbers are less precise, and it has to be lower.
		*/
		float lower = min(10 + max(f->height, 0) * 0.001, 2000);
		output.depth = f->near / max(hit_sea(input.direction, lower), distance); // as in camera_matrix in camera.odin
	} else {
		output.depth = 0; // infinitely far
		distance     = -1;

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
			output.depth = 1e-12; // in front of the stars
		}
	}

	float reach = distance > 0 ? distance * length(input.direction) : 1e12;
	Air air = look_through(f, direction, reach);
	float3 color = tonemap(light * air.transmitted + air.light);

	// Screens have only 256 steps of brightness, which is visible as bands in a smooth sky. A bit of noise,
	// smaller than one step, hides them.
	float noise = frac(52.9829189 * frac(dot(input.position.xy, float2(0.06711056, 0.00583715)))) - 0.5;
	output.color = float4(color + noise * max(sqrt(color), 0.03) / 255, 1);
	return output;
}
