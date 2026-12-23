/*
The sky, the Sun and the Moon: everything behind the terrain. Terrain includes the sea, but until its tiles are
loaded, this fills in for them with water. There is no geometry: for every pixel we
follow the line of sight, and calculate what it hits.
*/
import frame;
import bindless;
import atmosphere;
import sea;
import waves;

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

// `pixel` is how large one is, in radians.
float3 moon_light(Frame_Constants *f, float3 direction, float pixel) {
	float3 moon     = f->moon_direction;
	float3 sideways = (direction - moon * dot(direction, moon)) / f->moon_size;
	float  facing   = sqrt(max(1 - dot(sideways, sideways), 0)); // 1 in the center, 0 at the edge
	float3 normal   = normalize(sideways - moon * facing);

	const float MAP_WIDTH = 1280;
	float3 place  = rotate(f->moon_rotation, normal);
	float2 uv     = float2(atan2(place.y, place.x) / (2 * PI) + 0.5, 0.5 - asin(clamp(place.z, -1, 1)) / PI);
	float  mipmap = log2(max(MAP_WIDTH / (2 * PI) * pixel / f->moon_size, 1));
	float3 color  = sample_texture_mipmap(f->moon_map, Sampler.Linear_Repeat, uv, mipmap).rgb;

	// Moon dust doesn't shine like paper or paint: a full Moon is as bright at its edge as in the middle, as if it were flat.
	// And its grains hide their own shadows when the Sun is right behind us, so it's much darker as soon as it isn't full.
	float sunny = max(dot(normal, f->sun_direction), 0);
	float phase = acos(clamp(-dot(moon, f->sun_direction), -1, 1)); // 0 is full, PI is new
	float light = 2 * sunny / (sunny + facing + 1e-4) * exp(-0.8 * phase);

	// The dark part gets light from the Earth, which is full when the Moon is new.
	light += 0.01 * (1 - cos(phase)) / 2;
	return color * light * f->moon_brightness;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.direction);
	float  distance  = hit_sea(f, input.direction);
	float  pixel     = max(length(fwidth(direction)) / sqrt(2), 1e-7); // how large one is, in radians

	float3    relative = input.direction * max(distance, 1e-3);
	Sea_Point point    = sea_point(f, relative);
	float2    place    = water_place(f, relative);
	float2    place_x  = ddx(place), place_y = ddy(place);

	float3 light = 0;
	if (distance > f->near) {
		light = light_below(f, relative, 20, 0, true, point);
		if (length(place) > f->sea->reach) light = water_light(f, relative, light, place, place_x, place_y, 1, 0, min(length(place_x), length(place_y)));
	} else {
		distance = -1;

		// These directions are so close together that dot products lose all precision. The sine doesn't.
		float sun_offset = length(cross(direction, f->sun_direction));
		if (dot(direction, f->sun_direction) > 0) {
			// A smooth edge of one pixel, or its light would flicker while it moves.
			light += SUN * saturate((SUN_SIZE - sun_offset) / pixel + 0.5);
		}

		float3 moon     = f->moon_direction;
		float  from     = length(cross(direction, moon));
		float  coverage = dot(direction, moon) > 0 ? saturate((f->moon_size - from) / pixel + 0.5) : 0;
		if (coverage > 0) light += coverage * moon_light(f, direction, pixel);
	}

	// The faintest stars are too many to see apart, and the air up there glows.
	if (distance < 0) light += NIGHT_SKY / PI * exp(-max(f->height - 80000, 0) / 10000);

	float reach = distance > 0 ? distance * length(input.direction) : 1e12;
	Air air = look_through(f, direction, reach);
	return float4(light * air.transmitted + air.light, 1);
}
