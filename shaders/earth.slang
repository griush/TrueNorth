/*
The water that covers the Earth, the sky, the Sun and the Moon. There is no geometry: for every pixel we
follow the line of sight, and calculate what it hits.
*/
import frame;
import atmosphere;

struct Earth_Constants {
	Frame_Constants *frame;
};
[[vk::push_constant]] ConstantBuffer<Earth_Constants> constants;

static const float3 WATER = float3(0.012, 0.035, 0.06);
static const float3 LINE  = float3(0.08, 0.12, 0.14);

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
Where the line of sight hits the sea, as a multiple of `direction`, or -1. In stretched space the Earth is a
sphere, and this is the usual quadratic equation a*t² + 2*b*t + c = 0. `surface_term` is c, which is a
difference of two huge numbers, so it comes from the CPU. Dividing by the root instead of subtracting it
also avoids losing precision.
*/
float hit_sea(float3 direction) {
	float3 d = stretch(direction);

	// From space even that is not precise enough. There we use the point of the line that is closest to
	// the center of the Earth, and go back from it.
	if (constants.frame->stretched_height > 100000) {
		float  l       = length(d);
		float  slope   = dot(d / l, constants.frame->stretched_up);
		float3 closest = (constants.frame->stretched_up - d / l * slope) * constants.frame->stretched_radius;
		float  c       = length(closest);
		const float RADIUS = 6378137;
		if (slope >= 0 || c > RADIUS) { return -1; }
		return (-constants.frame->stretched_radius * slope - sqrt((RADIUS - c) * (RADIUS + c))) / l;
	}

	float a = dot(d, d);
	float b = dot(d, constants.frame->stretched_up) * constants.frame->stretched_radius;
	float c = constants.frame->surface_term;
	float discriminant = b * b - a * c;
	if (discriminant < 0 || b >= 0) { return -1; }
	return c / (-b + sqrt(discriminant));
}

// Longitude and latitude of a point on the sea, in degrees relative to the camera.
float2 map_offset(float3 relative) {
	Frame_Constants *f = constants.frame;
	float3 p     = relative + f->local_up * f->height; // from the point at sea level below the camera
	float  east  = dot(p, f->east);
	float  away  = dot(p, f->from_axis);
	float  start = f->axis_distance;

	float  now   = sqrt((start + away) * (start + away) + east * east);
	float  dx    = (2 * start * away + away * away + east * east) / (now + start); // now - start
	float  dy    = p.z * 1.00673949674;                                            // 1 / (1 - eccentricity²)
	return degrees(float2(
		atan2(east, start + away),
		atan2(f->cos_latitude * dy - f->sin_latitude * dx, f->normal_radius + f->cos_latitude * dx + f->sin_latitude * dy)));
}

// How much of this pixel is covered by lines that are `spacing` apart. `footprint` is the size of the pixel.
// Lines are at least a pixel wide, or they would flicker, and fade out before they blur together.
float grid(float2 position, float2 footprint, float spacing) {
	float2 distance = abs(frac(position / spacing + 0.5) - 0.5) * spacing; // to the nearest line
	float2 cover    = saturate(1 - distance / footprint) * saturate(spacing / (footprint * 8) - 0.5);
	return max(cover.x, cover.y);
}

[shader("fragment")]
Pixel fragment_main(Varyings input) {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.direction);
	float  distance  = hit_sea(input.direction);

	// ddx and ddy are the difference with the neighboring pixel. They must be calculated before
	// any branch, because the neighbor could take the other one.
	float3 relative  = input.direction * max(distance, 0);
	float2 map       = map_offset(relative);
	float2 footprint = max(max(abs(ddx(map)), abs(ddy(map))), 1e-7);

	float3 light = 0;
	Pixel output;
	if (distance > f->near) {
		float lines = 0;
		lines = max(lines, grid(map + f->map_fine,   footprint, 0.001) * 0.25); // 111 m
		lines = max(lines, grid(map + f->map_fine,   footprint, 0.01)  * 0.5);  // 1.1 km
		lines = max(lines, grid(map + f->map_coarse, footprint, 0.1)   * 0.7);
		lines = max(lines, grid(map + f->map_coarse, footprint, 1));
		lines = max(lines, grid(map + f->map_coarse, footprint, 10));
		float3 color = lerp(WATER, LINE, lines);

		float3 up       = normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
		float3 sun      = f->sun_direction;
		float  slope    = dot(up, sun);
		float3 sunlight = sunlight_at(0, slope);
		light = color * (sunlight * max(slope, 0) / 3.14159 * 2 + skylight_at(0, slope, f->moon_light));

		// Water mirrors the sky, more so at a shallow angle, and waves blur the Sun into a bright patch.
		float  fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, -direction)), 5);
		float3 halfway = normalize(sun - direction);
		light += skylight_at(0, slope, f->moon_light) * fresnel * 0.35;
		light += sunlight * pow(saturate(dot(up, halfway)), 400) * fresnel * 4;

		output.depth = f->near / distance; // the same as camera_matrix in camera.odin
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
