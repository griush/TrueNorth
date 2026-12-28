/*
Exposure and tone mapping: converts scene radiance to display values.

	1. meter:  measures luminance in a downsampled image, including bloom, as glare affects adaptation.
	   blur:   low-pass filter, for regional luminance.
	2. adapt:  updates the adaptation state exponentially over time, stored in a 1 x 1 texture.
	3. show:   adds bloom, and applies exposure and the tone mapping curve.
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
	float   strength;  // scattered fraction of the light
	uint   image;
	uint   meter;
	uint   regions;    // blurred meter image
	uint   adapted;    // adaptation state: the previous one in pass 2, and the current one in pass 3
	uint   scaled_by;  // pre-exposure state of the image, see exposure.slang
	uint   curve;
	uint   automatic;
	float  exposure;   // factor
	float  adaptation; // 0 disables adaptation, 1 is full adaptation
	float  brighter;   // adaptation rate for this frame
	float  darker;
	float  contrast;
	float  saturation;
	float  warmth;
	float  local;      // strength of local adaptation
	float  night;      // strength of the Purkinje effect
	float  vignette;
	float  limit;      // stops, maximum adaptation to darkness
};
[[vk::push_constant]] ConstantBuffer<Picture_Constants> constants;

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

// log2 of the adaptation luminance.
float used_to() { return sample_texture_mipmap(constants.adapted, Sampler.Nearest_Clamp, 0.5, 0).x; }

float luminance(float3 color) { return dot(color, float3(0.2126, 0.7152, 0.0722)); }

// Bilinear interpolation of a buffer.
float4 bloom_at(float2 uv) {
	float2 p    = clamp(uv * constants.bloom_size - 0.5, 0, constants.bloom_size - 1);
	uint2  a    = uint2(p), b = min(a + 1, uint2(constants.bloom_size) - 1);
	float2 part = p - a;
	return lerp(
		lerp(unpack_cell(constants.bloom[cell_at(a.x, a.y)]), unpack_cell(constants.bloom[cell_at(b.x, a.y)]), part.x),
		lerp(unpack_cell(constants.bloom[cell_at(a.x, b.y)]), unpack_cell(constants.bloom[cell_at(b.x, b.y)]), part.x), part.y);
}

/*
Scattered light, multiplied by `light_scale`, with the remaining fraction of the image in w. Near the screen edges, light from outside is missing, so
the attenuation is reduced accordingly to prevent darkening.
*/
float4 glare_at(float2 uv) {
	if (constants.strength == 0) return float4(0, 0, 0, 1);
	float4 bloom = bloom_at(uv);
	return float4(bloom.rgb * constants.strength, 1 - constants.strength * bloom.a);
}

static const float DAY = -0.9; // log2 of the typical daylight luminance

// ---- 1

static const int2 METER_SIZE = int2(64, 36);

/*
Averages log luminance, according to the logarithmic response of the eye. This also limits the influence of small, very bright areas such as the Sun.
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
	// In space the Sun covers too few pixels to affect the average, which would cause overexposure.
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
	float before = used_to();
	float sum = 0, weights = 0;
	for (int y = 0; y < METER_SIZE.y; y++) {
		for (int x = 0; x < METER_SIZE.x; x++) {
			float2 uv     = (float2(x, y) + 0.5) / METER_SIZE;
			float2 from   = uv * 2 - 1;
			float  weight = exp(-1.5 * dot(from, from)); // center-weighted
			float  cell   = sample_texture_mipmap(constants.meter, Sampler.Nearest_Clamp, uv, 0).x;
			// Also weighted by luminance, as the eye adapts to the lit areas in view. Dark surroundings of a town at night or of the Earth in space must
			// not dominate. No effect on uniform scenes.
			weight  *= exp2(cell);
			sum     += weight * cell;
			weights += weight;
		}
	}
	float now = sum / weights;
	if (!isfinite(now)) return before; // a NaN would persist in the history
	return lerp(before, now, now > before ? constants.brighter : constants.darker);
}

// ---- 3

static const uint CURVE_ACES = 1, CURVE_NEUTRAL = 2; // 0 is AgX

/*
AgX by Troy Sobotka, in the approximation by Benjamin Wrensch. Similar to film, bright colors desaturate towards white, which avoids the hue shifts of
per-channel curves.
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
	const float DARKEST = -12.47393, BRIGHTEST = 4.026069; // log2 of the input range

	float3 x = mul(INSET, color);
	x = saturate((log2(max(x, 1e-10)) - DARKEST) / (BRIGHTEST - DARKEST));
	float3 x2 = x * x, x4 = x2 * x2;
	x = 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232;
	return pow(saturate(mul(OUTSET, x)), 2.2); // linearized, as the sRGB transfer function is applied by the swapchain
}

/*
ACES, in the approximation by Stephen Hill. High contrast, with hue shifts of bright colors, such as blue towards purple.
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

	float3 x = mul(INPUT, color / 0.6); // exposure normalization relative to the other curves
	x = (x * (x + 0.0245786) - 0.000090537) / (x * (0.983729 * x + 0.4329510) + 0.238081);
	return saturate(mul(OUTPUT, x));
}

/*
Khronos PBR Neutral. Preserves base colors, and only compresses highlights.
*/
float3 neutral(float3 color) {
	const float START = 0.8 - 0.04; // start of the compression
	const float FADE  = 0.15;       // rate of desaturation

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
		// Adaptation under a full Moon is about 13 stops.
		exposure *= exp2(min((DAY - used) * constants.adaptation, constants.limit));

		// Local adaptation, which increases the visible dynamic range. The regions are strongly blurred to prevent halos.
		float region = sample_texture_mipmap(constants.regions, Sampler.Linear_Clamp, input.uv, 0).x;
		// Not applied to glare, which originates in the eye.
		float local = exp2(clamp((used - region) * constants.local, -1, 2));
		color = color * local + glare.rgb * min(local, 1);

		// Scotopic vision: rods have no color perception, and their sensitivity is shifted towards blue (Purkinje effect).
		float dark  = (1 - smoothstep(-17, -7, used)) * constants.night;
		// Fades out in bright areas, such as lit windows, where cones are active.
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

	const float GRAY = 0.18; // middle gray
	color = max(lerp(luminance(color), color, constants.saturation), 0);
	color = GRAY * pow(color / GRAY, constants.contrast);

	color = to_screen(color);

	// Dithering, to prevent banding by the 8-bit quantization in smooth gradients.
	float noise = pixel_noise(input.position.xy) - 0.5;
	return float4(color + noise * max(2 * sqrt(color), 0.08) / 255, 1);
}

// See picture_draw_depth.
[shader("fragment")]
float depth_fragment(Screen_Varyings input) : SV_Depth {
	return sample_texture_mipmap(constants.image, Sampler.Nearest_Clamp, input.uv, 0).x;
}
