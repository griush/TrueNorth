/*
Sky, Sun and Moon: the background behind the terrain. Also renders water where terrain tiles, which include the sea, are not loaded yet. Evaluated per
pixel by ray casting, without geometry.
*/
import frame;
import exposure;
import bindless;
import atmosphere;
import numbers;
import screen;
import sea;
import waves;

// Radiance of the solar disk: an irradiance of 20 over its solid angle. Reduced, to remain within the range of the image at low exposure.
static const float TRUE_SUN = 300000;
static const float SUN      = 60000;

[[vk::push_constant]] ConstantBuffer<Only_Frame> constants;

struct Varyings {
	float4 position  : SV_Position;
	float3 direction : DIRECTION; // view ray with a depth of 1 m along `forward`, not normalized
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = screen_corner(index);

	Varyings output;
	output.position  = float4(corner, 0, 1);
	output.direction = constants.frame->forward + constants.frame->right * corner.x + constants.frame->up * corner.y;
	return output;
}

// Lunar eclipse: sunlight at a point of the Moon. See `shadow_table` in atmosphere.odin.
float3 earth_shadow(Frame_Constants *f, float3 normal) {
	if (f->shadow_penumbra == 0) return 1;
	const int   PARTS = 64;
	const float MOON_RADIUS = 1737400;
	float3 place = f->shadow_moon + normal * MOON_RADIUS;
	float  away  = length(place - f->sun_direction * dot(place, f->sun_direction));
	float  part  = away < f->shadow_umbra ? away / f->shadow_umbra : 1 + (away - f->shadow_umbra) / (f->shadow_penumbra - f->shadow_umbra);
	float  x     = max(part * PARTS / 2 - 0.5, 0); // values are at cell centers
	if (x >= PARTS - 1) return 1;
	return lerp(f->shadow_light[int(x)], f->shadow_light[int(x) + 1], frac(x));
}

// `pixel` is the pixel size in radians.
float3 moon_light(Frame_Constants *f, float3 direction, float pixel) {
	float3 moon     = f->moon_direction;
	float3 sideways = (direction - moon * dot(direction, moon)) / f->moon_size;
	float  facing   = sqrt(max(1 - dot(sideways, sideways), 0)); // cosine of the emission angle
	float3 normal   = normalize(sideways - moon * facing);

	const float MAP_WIDTH = 1280;
	float3 place  = rotate(f->moon_rotation, normal);
	float2 uv     = float2(atan2(place.y, place.x) / (2 * PI) + 0.5, 0.5 - asin(clamp(place.z, -1, 1)) / PI);
	float  mipmap = log2(max(MAP_WIDTH / (2 * PI) * pixel / f->moon_size, 1));
	float3 color  = sample_texture_mipmap(f->moon_map, Sampler.Linear_Repeat, uv, mipmap).rgb;

	// Lunar regolith is not Lambertian: the full Moon has a nearly uniform brightness without limb darkening. The opposition effect causes a peak at zero
	// phase angle.
	float sunny = max(dot(normal, f->sun_direction), 0);
	float phase = acos(clamp(-dot(moon, f->sun_direction), -1, 1)); // phase angle: 0 is full, PI is new
	float light = 2 * sunny / (sunny + facing + 1e-4) * exp(-0.8 * phase);

	// Earthshine, strongest at new Moon.
	light += 0.01 * (1 - cos(phase)) / 2;
	return color * light * earth_shadow(f, normal) * f->moon_brightness;
}

/*
Solar eclipse. The Moon exceeds the solar disk by less than a pixel, and the last visible part is still very bright ("diamond ring"), so the pixel is
supersampled. `x` and `y` are the screen-space derivatives of the direction.
*/
float3 eclipsed_sun(Frame_Constants *f, float3 direction, float3 x, float3 y) {
	const int PLACES = 8;
	float3 light = 0;
	for (int i = 0; i < PLACES * PLACES; i++) {
		float2 at     = (float2(i % PLACES, i / PLACES) + 0.5) / PLACES - 0.5;
		float3 place  = normalize(direction + x * at.x + y * at.y);
		float  radius = length(cross(place, f->sun_direction)) / f->sun_size;
		if (length(cross(place, f->moon_direction)) < f->moon_size) continue;
		if (radius < 1) { light += SUN; continue; }
		// Solar corona, with about 1e-6 of the radiance of the photosphere. Profile by Baumbach, 1937.
		light += TRUE_SUN * 1e-6 * (0.0532 * pow(radius, -2.5) + 1.425 * pow(radius, -7) + 2.565 * pow(radius, -17));
	}
	return light / (PLACES * PLACES);
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float3 direction = normalize(input.direction);
	float  distance  = hit_sea(f, input.direction);
	float  pixel     = max(length(fwidth(direction)) / sqrt(2), 1e-7); // radians, pixel size

	float3    relative = input.direction * max(distance, 1e-3);
	Sea_Point point    = sea_point(f, relative);
	float2    place    = water_place(f, relative);
	float2    place_x  = ddx(place), place_y = ddy(place);
	float3    next_x   = ddx(direction), next_y = ddy(direction);

	float3 light = 0;
	if (distance > f->near) {
		light = light_below(f, relative, 20, 0, true, point);
		if (length(place) > f->sea->reach) light = water_light(f, relative, light, place, place_x, place_y, 1, 0, min(length(place_x), length(place_y)));
	} else {
		distance = -1;

		// For small angles the dot product loses precision, so the cross product is used.
		float sun_offset = length(cross(direction, f->sun_direction));
		if (dot(direction, f->sun_direction) > 0) {
			if (f->eclipse != 0 && sun_offset < f->sun_size * 20) {
				light += eclipsed_sun(f, direction, next_x, next_y);
			} else {
				// Antialiased edge, which prevents flickering during motion.
				light += SUN * saturate((f->sun_size - sun_offset) / pixel + 0.5);
			}
		}

		float3 moon     = f->moon_direction;
		float  from     = length(cross(direction, moon));
		float  coverage = dot(direction, moon) > 0 ? saturate((f->moon_size - from) / pixel + 0.5) : 0;
		if (coverage > 0) light += coverage * moon_light(f, direction, pixel);
	}

	if (distance > 0) return float4(stored(f, through_air(f, light, relative)), 1);

	light += night_sky(f);
	if (f->air_reach <= 0) {
		Air air = look_through(f, direction, 1e12);
		return float4(stored(f, light * air.transmitted + air.light), 1);
	}
	float3 sky = empty_sky(f, direction);
	if (any(light > night_sky(f))) sky += (light - night_sky(f)) * look_through(f, direction, 1e12, 12, false).transmitted;
	return float4(stored(f, sky), 1);
}
