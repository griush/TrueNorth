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

// Stars are rendered with the size of a pixel, so their brightness is adjusted empirically.
static const float STARLIGHT = 1e-4;

static const float NIGHT_REAL = 0.33; // compensates for the raised luminance of the rendered night sky
static const float DAZZLED    = 2;    // magnitudes, reduction of the limiting magnitude by glare

// One quad per star.
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Star   star   = constants.stars[index / 6];
	float2 corner = float2(square_corner(index)) * 2 - 1;

	// Bright stars exceed the display range, so they are rendered with an increased size, as with glare in the eye.
	float brightness = pow(10, -0.4 * star.magnitude) * 6; // magnitude to relative flux
	float size       = clamp(1.3 * pow(brightness, 0.22), 1.3, 4) * max(f->screen_height / 1080, 1);

	// Atmospheric extinction, strongest at the horizon, and the background luminance determine visibility.
	float3 direction = rotate(f->stars_rotation, star.direction);
	Air    air       = look_through(f, direction, 1e12, 12, false);
	float3 visible   = air.transmitted;

	/*
	Limiting magnitude for a given sky luminance, by Bradley Schaefer. Lower in cities, where artificial light prevents dark adaptation.
	*/
	float3 eyes    = float3(0.2, 0.7, 0.1);
	float  sky     = max(dot(air.light + air.transmitted * night_sky(f), eyes) / CANDELA * NIGHT_REAL, 1e-6); // cd/m²
	float  darkness = 12.58 - 2.5 * log10(sky); // sky brightness in magnitudes per square arcsecond, with an offset
	float  limit   = 7.93 - 5 * log10(pow(10, 4.316 - darkness / 5) + 1);
	limit         -= DAZZLED * city_light(f, 0, 0, dot(f->local_up, f->sun_direction)) / CITY_LIGHT * exp(-max(f->height, 0) / 4000);
	float  seen    = star.magnitude - 2.5 * log10(max(dot(air.transmitted, eyes), 1e-6));
	visible       *= smoothstep(limit + 0.1, limit - 0.6, seen);

	// Occlusion by the Moon and by the Earth, including areas without loaded terrain.
	float3 moon = f->moon_direction;
	if ((dot(direction, moon) > 0 && length(cross(direction, moon)) < f->moon_size) || hit_sea(f, direction) > 0) {
		visible = 0;
	}

	Varyings output;
	// w = 0 is a point at infinity, with a depth of 0.
	output.position     = mul(f->camera, float4(direction, 0));
	output.position.xy += corner * size * 2 / f->screen_size * output.position.w;
	output.corner       = corner;
	output.color        = star.color * min(brightness * 1.2, 1) * visible * STARLIGHT;
	if (any(f->shift != 0)) output.color *= 2.4; // compensates for the filter of TAA
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * exp(-4 * dot(input.corner, input.corner))), 0);
}
