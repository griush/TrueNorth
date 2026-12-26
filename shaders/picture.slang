/*
From light to a picture. The world is drawn with real amounts of light, where the Sun can be thousands of times as bright
as a shadow. A screen can't show that, and neither can an eye or a camera see it all at once. So:

	1. meter:  measure how bright the image is, in a small version of it. With the bloom, as the glare of the Sun is what blinds us.
	   blur:   make that blurry, so that it says how bright each region is.
	2. adapt:  move the eye towards that, a bit every frame. The result is a texture of a single pixel.
	3. show:   add the bloom, multiply everything by the exposure that belongs to it, and squeeze the rest between black and white.
*/
import frame;
import bindless;
import bloom_cells;
import exposure;
import screen;

// Must match picture.odin.
struct Picture_Constants {
	uint2  *bloom;     // see bloom.slang
	float2  bloom_size;
	float   strength;  // the part of the light that goes astray
	uint   image;
	uint   meter;
	uint   regions;    // the meter, but blurry
	uint   adapted;    // for step 2 the one of the last frame, for step 3 that of this one
	uint   scaled_by;  // what the light of the image was multiplied with, see exposure.slang
	uint   curve;
	uint   automatic;
	float  exposure;   // factor
	float  adaptation; // 0 doesn't adapt, 1 makes everything equally bright
	float  brighter;   // how much of the difference to adapt in this frame
	float  darker;
	float  contrast;
	float  saturation;
	float  warmth;
	float  local;      // how much each part of the image adapts by itself
	float  night;      // how much color disappears in the dark
	float  vignette;
};
[[vk::push_constant]] ConstantBuffer<Picture_Constants> constants;

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

// log2 of what the eye is used to.
float used_to() { return sample_texture_mipmap(constants.adapted, Sampler.Nearest_Clamp, 0.5, 0).x; }

float luminance(float3 color) { return dot(color, float3(0.2126, 0.7152, 0.0722)); }

// A mix of the 4 closest cells, as a sampler does with textures.
float4 bloom_at(float2 uv) {
	float2 p    = clamp(uv * constants.bloom_size - 0.5, 0, constants.bloom_size - 1);
	uint2  a    = uint2(p), b = min(a + 1, uint2(constants.bloom_size) - 1);
	float2 part = p - a;
	return lerp(
		lerp(unpack_cell(constants.bloom[cell_at(a.x, a.y)]), unpack_cell(constants.bloom[cell_at(b.x, a.y)]), part.x),
		lerp(unpack_cell(constants.bloom[cell_at(a.x, b.y)]), unpack_cell(constants.bloom[cell_at(b.x, b.y)]), part.x), part.y);
}

/*
The light that goes astray, still multiplied by `light_scale`, and in w which part of the image is left. Near the edge of the screen, less comes
in from outside, as we don't know what is there. So take away less too, or the edges would be darker.
*/
float4 glare_at(float2 uv) {
	if (constants.strength == 0) return float4(0, 0, 0, 1);
	float4 bloom = bloom_at(uv);
	return float4(bloom.rgb * constants.strength, 1 - constants.strength * bloom.a);
}

static const float DAY = -0.9; // log2 of how bright a landscape is on a normal day

// ---- 1

static const int2 METER_SIZE = int2(64, 36);

/*
Eyes work with ratios: from 1 to 2 looks like as much as from 100 to 200. So we take averages of the logarithm, and that also
keeps a tiny but extremely bright Sun from deciding everything.
*/
[shader("fragment")]
float meter_fragment(Screen_Varyings input) : SV_Target {
	float sum = 0, light = 0, scale = light_scale(constants.scaled_by);
	for (int y = 0; y < 4; y++) {
		for (int x = 0; x < 4; x++) {
			float2 uv     = input.uv + (float2(x, y) - 1.5) / 4 / METER_SIZE;
			float4 glare  = glare_at(uv);
			float3 color  = sample_texture_mipmap(constants.image, Sampler.Linear_Clamp, uv, 0).rgb * glare.w + glare.rgb;
			float  bright = clamp(luminance(color) / scale, 1e-9, 64);
			sum   += log2(bright);
			light += bright;
		}
	}
	// The Sun in space is so small that the black around it would win, and then it would blind us.
	return max(sum / 16, log2(light / 16) - 3);
}

[shader("fragment")]
float blur_fragment(Screen_Varyings input) : SV_Target {
	const int REACH = 9;
	float sum = 0, weights = 0;
	for (int y = -REACH; y <= REACH; y++) {
		for (int x = -REACH; x <= REACH; x++) {
			float weight = exp(-dot(float2(x, y), float2(x, y)) / 32);
			sum     += weight * sample_texture_mipmap(constants.meter, Sampler.Nearest_Clamp, input.uv + float2(x, y) / METER_SIZE, 0).x;
			weights += weight;
		}
	}
	return sum / weights;
}

// ---- 2

[shader("fragment")]
float adapt_fragment(Screen_Varyings input) : SV_Target {
	float sum = 0, weights = 0;
	for (int y = 0; y < METER_SIZE.y; y++) {
		for (int x = 0; x < METER_SIZE.x; x++) {
			float2 uv     = (float2(x, y) + 0.5) / METER_SIZE;
			float2 from   = uv * 2 - 1;
			float  weight = exp(-1.5 * dot(from, from)); // what you look at counts for more
			float  cell   = sample_texture_mipmap(constants.meter, Sampler.Nearest_Clamp, uv, 0).x;
			// So does what is bright. Or the black space around the Earth would make us think that it's night.
			weight  *= exp2(0.5 * cell);
			sum     += weight * cell;
			weights += weight;
		}
	}
	float now    = sum / weights;
	float before = used_to();
	if (!isfinite(now)) return before; // one broken pixel must not blind us forever
	return lerp(before, now, now > before ? constants.brighter : constants.darker);
}

// ---- 3

static const uint CURVE_ACES = 1, CURVE_NEUTRAL = 2; // and 0 is AgX

/*
AgX, by Troy Sobotka, in the short version of Benjamin Wrensch. Works like film: what gets brighter also loses color on its
way to white. With a curve for red, green and blue apart, a bright orange becomes yellow instead.
*/
float3 agx(float3 color) {
	const float3x3 INSET = float3x3(
		0.842479062253094,  0.0784335999999992, 0.0792237451477643,
		0.0423282422610123, 0.878468636469772,  0.0791661274605434,
		0.0423756549057051, 0.0784336,          0.879142973793104);
	const float3x3 OUTSET = float3x3(
		 1.19687900512017,   -0.0980208811401368, -0.0990297440797205,
		-0.0528968517574562,  1.15190312990417,   -0.0989611768448433,
		-0.0529716355144438, -0.0980434501171241,  1.15107367264116);
	const float DARKEST = -12.47393, BRIGHTEST = 4.026069; // log2

	float3 x = mul(INSET, color);
	x = saturate((log2(max(x, 1e-10)) - DARKEST) / (BRIGHTEST - DARKEST));
	float3 x2 = x * x, x4 = x2 * x2;
	x = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
	return pow(saturate(mul(OUTSET, x)), 2.2); // the screen's own curve comes after this
}

/*
ACES, the standard of the film industry, in the short version of Stephen Hill. Has strong contrast, but very bright
colors change: blue goes to purple.
*/
float3 aces(float3 color) {
	const float3x3 INPUT = float3x3(
		0.59719, 0.35458, 0.04823,
		0.07600, 0.90834, 0.01566,
		0.02840, 0.13383, 0.83777);
	const float3x3 OUTPUT = float3x3(
		 1.60475, -0.53108, -0.07367,
		-0.10208,  1.10813, -0.00605,
		-0.00327, -0.07276,  1.07602);

	float3 x = mul(INPUT, color / 0.6); // it's made for more light than the others
	x = (x * (x + 0.0245786) - 0.000090537) / (x * (0.983729 * x + 0.4329510) + 0.238081);
	return saturate(mul(OUTPUT, x));
}

/*
PBR Neutral, by Khronos. Made for photos of products, so it leaves all colors as they are, and only squeezes the
brightest ones together.
*/
float3 neutral(float3 color) {
	const float START = 0.8 - 0.04; // of the squeezing
	const float FADE  = 0.15;       // how fast colors go to white

	float darkest = min(color.r, min(color.g, color.b));
	color -= darkest < 0.08 ? darkest - 6.25 * darkest * darkest : 0.04;

	float peak = max(color.r, max(color.g, color.b));
	if (peak < START) return color;

	float room     = 1 - START;
	float new_peak = 1 - room * room / (peak + room - START);
	color *= new_peak / peak;
	return lerp(color, new_peak, 1 - 1 / (FADE * (peak - new_peak) + 1));
}

float3 to_screen(float3 color) {
	switch (constants.curve) {
	case CURVE_ACES:    return aces(color);
	case CURVE_NEUTRAL: return neutral(color);
	default:            return agx(color);
	}
}

[shader("fragment")]
float4 show_fragment(Screen_Varyings input) : SV_Target {
	float  scale = light_scale(constants.scaled_by);
	float4 glare = glare_at(input.uv);
	float3 color = sample_texture_mipmap(constants.image, Sampler.Linear_Clamp, input.uv, 0).rgb * glare.w / scale;
	glare.rgb /= scale;
	float exposure = constants.exposure;
	if (constants.automatic != 0) {
		float used = used_to();
		// With a full Moon we get to about 13 stops. Without one there's a limit to what eyes can do, so the ground stays black.
		const float LIMIT = 18.5;
		exposure *= exp2(min((DAY - used) * constants.adaptation, LIMIT));

		// Each part of an eye also adapts a bit by itself, so we can see what is in a shadow while the sky is bright. The
		// regions are very blurry, or there would be a bright line around every mountain.
		float region = sample_texture_mipmap(constants.regions, Sampler.Linear_Clamp, input.uv, 0).x;
		// That doesn't help against glare, as it's not in the world but in the eye itself.
		float local = exp2(clamp((used - region) * constants.local, -1, 2));
		color = color * local + glare.rgb * min(local, 1);

		// In the dark, only the cells in our eyes that don't see color still work. They prefer blue: a red
		// flower turns black at night before its leaves do.
		float dark  = (1 - smoothstep(-17, -7, used)) * constants.night;
		// Where there is enough light, like in a lit window, the others work too.
		dark *= 1 - smoothstep(-21, -16, log2(max(dot(color, float3(0.2, 0.7, 0.1)), 1e-9)));
		float seen  = dot(color, float3(0.06, 0.5, 0.44));
		color       = lerp(color, seen * float3(0.93, 0.99, 1.14), dark);
	} else {
		color += glare.rgb;
	}
	color *= exposure;

	color *= float3(1 + constants.warmth * 0.3, 1, 1 - constants.warmth * 0.3);
	float2 from = input.uv * 2 - 1;
	color *= 1 - constants.vignette * smoothstep(0.3, 2, dot(from, from));

	const float GRAY = 0.18; // what we see as halfway between black and white
	color = max(lerp(luminance(color), color, constants.saturation), 0);
	color = GRAY * pow(color / GRAY, constants.contrast);

	color = to_screen(color);

	// Screens have only 256 steps of brightness, which is visible as bands in a smooth sky. A bit of noise,
	// smaller than one step, hides them.
	float noise = pixel_noise(input.position.xy) - 0.5;
	return float4(color + noise * max(2 * sqrt(color), 0.08) / 255, 1);
}

// See picture_draw_depth.
[shader("fragment")]
float depth_fragment(Screen_Varyings input) : SV_Depth {
	return sample_texture_mipmap(constants.image, Sampler.Nearest_Clamp, input.uv, 0).x;
}
