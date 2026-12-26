import frame;
import exposure;
import atmosphere;
import screen;
import sea;
import lamps;

// Must match Star in scene.odin.
struct Star {
	float3 direction;
	float  magnitude;
	float3 color;
};

struct Stars_Constants {
	Frame_Constants *frame;
	Star            *stars;
};
[[vk::push_constant]] ConstantBuffer<Stars_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 corner   : CORNER; // -1 to 1
	float3 color    : COLOR;
};

// Real stars are points, and ours are whole pixels. So this is not their real brightness, but what looks right in a dark night.
static const float STARLIGHT = 1e-4;

static const float NIGHT_REAL = 0.33; // our night sky is brighter than the real one, or a screen would show nothing
static const float DAZZLED    = 2;    // magnitudes

// A small square for every star.
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Star   star   = constants.stars[index / 6];
	float2 corner = float2(square_corner(index)) * 2 - 1;

	// A real star is a point, but a screen can't make a pixel brighter than white. So bright stars also
	// become larger, which is what they look like in our eyes and on photos.
	float brightness = pow(10, -0.4 * star.magnitude) * 6; // magnitudes to amount of light
	float size       = clamp(1.3 * pow(brightness, 0.22), 1.3, 4) * max(f->screen_height / 1080, 1);

	// Air dims the stars, most at the horizon, and a bright sky outshines them. That is why they disappear by
	// day, but not in space.
	float3 direction = rotate(f->stars_rotation, star.direction);
	Air    air       = look_through(f, direction, 1e12, 12, false);
	float3 visible   = air.transmitted;

	/*
	The faintest star that eyes still see in front of a sky with this much light, as a magnitude. By Bradley Schaefer, and astronomers use it to
	tell how good a place is. In a city it's worse, as there are lamps everywhere, and eyes never get used to the dark.
	*/
	float3 eyes    = float3(0.2, 0.7, 0.1);
	float  sky     = max(dot(air.light + air.transmitted * night_sky(f), eyes) / CANDELA * NIGHT_REAL, 1e-6); // candela per m²
	float  darkness = 12.58 - 2.5 * log10(sky); // of a small piece of the sky, also as a magnitude
	float  limit   = 7.93 - 5 * log10(pow(10, 4.316 - darkness / 5) + 1);
	limit         -= DAZZLED * city_light(f, 0, 0, dot(f->local_up, f->sun_direction)) / CITY_LIGHT * exp(-max(f->height, 0) / 4000);
	float  seen    = star.magnitude - 2.5 * log10(max(dot(air.transmitted, eyes), 1e-6));
	visible       *= smoothstep(limit + 0.1, limit - 0.6, seen);

	// The Moon hides stars, and so does the Earth, also where its terrain is not loaded yet.
	float3 moon = f->moon_direction;
	if ((dot(direction, moon) > 0 && length(cross(direction, moon)) < f->moon_size) || hit_sea(f, direction) > 0) {
		visible = 0;
	}

	Varyings output;
	// With w = 0 it's a direction instead of a position, so it's infinitely far and has depth 0.
	output.position     = mul(f->camera, float4(direction, 0));
	output.position.xy += corner * size * 2 / f->screen_size * output.position.w;
	output.corner       = corner;
	output.color        = star.color * min(brightness * 1.2, 1) * visible * STARLIGHT;
	if (any(f->shift != 0)) output.color *= 2.4; // smooth edges also spread the light of a star over more pixels
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * exp(-4 * dot(input.corner, input.corner))), 0);
}
