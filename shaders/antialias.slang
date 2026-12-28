/*
Temporal anti-aliasing: the projection is jittered by a subpixel offset each frame, and approximately ten frames are accumulated, which is equivalent
to supersampling at a fraction of the cost.

History is reprojected to its previous screen position. Ghosting is limited in two ways:

	1. The aircraft and the world have separate motion vectors.
	2. History that deviates from the neighborhood of the current pixel is clipped to its color distribution.
*/
import frame;
import bindless;
import exposure;
import screen;

// Must match antialias.odin.
struct Antialias_Data {
	float4x4 last_camera;
	Frame_Constants *frame;
	float4 rotation, last_rotation; // of the aircraft
	float3 position, last_position; // of the aircraft, relative to the camera of the respective frame
	float3 camera_moved;
	float2 shift;           // jitter of this frame, in pixels
	uint   image, depth, last;
	uint   clouds;          // texture with the cloud distance
	uint   has_clouds;
	uint   last_adapted;    // previous value of `adapted` in frame.slang
	float  keep;            // history weight
};
struct Antialias_Constants { Antialias_Data *data; };
[[vk::push_constant]] ConstantBuffer<Antialias_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 uv       : UV;
	nointerpolation float2 scales : SCALES; // pre-exposure of the current and the previous frame
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Screen_Varyings s = screen_vertex(index);
	return { s.position, s.uv, float2(light_scale(constants.data->frame->adapted), light_scale(constants.data->last_adapted)) };
}

// Reversible tone mapping, as averaging in linear space gives very bright samples too much weight, which leaves aliased edges. In YCoCg, to separate
// luminance from chroma.
float3 squeeze(float3 c) {
	float3 y = float3(dot(c, float3(0.25, 0.5, 0.25)), dot(c, float3(0.5, 0, -0.5)), dot(c, float3(-0.25, 0.5, -0.25)));
	return y / (1 + y.x);
}

float3 unsqueeze(float3 y) {
	y /= max(1 - y.x, 1e-6);
	return max(float3(y.x + y.y - y.z, y.x + y.z, y.x - y.y - y.z), 0);
}

// Catmull-Rom sampling of the history, as repeated bilinear filtering would cause blur.
float3 last_at(Antialias_Data *d, float2 uv) {
	float2 size   = d->frame->screen_size;
	float2 p      = uv * size;
	float2 middle = floor(p - 0.5) + 0.5;
	float2 f      = p - middle;
	float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f);
	float2 w2 = f * (0.5 + f * (2 - 1.5 * f)),  w3 = f * f * (-0.5 + 0.5 * f);
	float2 w12 = w1 + w2;
	float2 at0 = (middle - 1) / size, at12 = (middle + w2 / w12) / size, at3 = (middle + 2) / size;

	// The 4 corner samples have negligible weight and are omitted.
	float4 sum = float4(sample_texture_mipmap(d->last, Sampler.Linear_Clamp, at12, 0).rgb, 1) * (w12.x * w12.y);
	sum += float4(sample_texture_mipmap(d->last, Sampler.Linear_Clamp, float2(at12.x, at0.y), 0).rgb, 1) * (w12.x * w0.y);
	sum += float4(sample_texture_mipmap(d->last, Sampler.Linear_Clamp, float2(at0.x, at12.y), 0).rgb, 1) * (w0.x * w12.y);
	sum += float4(sample_texture_mipmap(d->last, Sampler.Linear_Clamp, float2(at3.x, at12.y), 0).rgb, 1) * (w3.x * w12.y);
	sum += float4(sample_texture_mipmap(d->last, Sampler.Linear_Clamp, float2(at12.x, at3.y), 0).rgb, 1) * (w12.x * w3.y);
	return max(sum.rgb / sum.a, 0);
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Antialias_Data  *d = constants.data;
	Frame_Constants *f = d->frame;

	float3 now = 0, mean = 0, square = 0;
	float  weights = 0, nearest = -1, plane = 1;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			float2 uv     = input.uv + float2(x, y) / f->screen_size;
			float4 pixel  = sample_texture_mipmap(d->image, Sampler.Nearest_Clamp, uv, 0);
			float3 color  = squeeze(all(isfinite(pixel.rgb)) ? pixel.rgb : 0);
			// Compensates the jitter.
			float2 from   = float2(x, y) - d->shift;
			float  weight = exp(-2.3 * dot(from, from));
			now     += color * weight;
			weights += weight;
			mean    += color / 9;
			square  += color * color / 9;
			// Uses the motion vector of the nearest surface in the neighborhood.
			float depth = sample_texture_mipmap(d->depth, Sampler.Nearest_Clamp, uv, 0).x;
			if (depth > nearest) { nearest = depth; plane = pixel.a; }
		}
	}
	now /= weights;

	// Reprojection to the previous frame.
	float2 at   = input.uv * float2(2, -2) + float2(-1, 1);
	float3 view = f->forward + f->right * at.x + f->up * at.y;
	float4 last = float4(view, 0); // sky
	if (nearest > 0) {
		last = float4(view * f->near / nearest, 1);
		if (plane < 0) { // aircraft, see `surface_light` in atmosphere.slang
			float3 place = rotate(float4(-d->rotation.xyz, d->rotation.w), last.xyz - d->position);
			last.xyz = d->last_position + rotate(d->last_rotation, place);
		} else {
			last.xyz += d->camera_moved;
		}
	} else if (d->has_clouds != 0) {
		float distance = sample_texture_mipmap(d->clouds, Sampler.Nearest_Clamp, input.uv, 0).x;
		last = float4(normalize(view) * distance + d->camera_moved, 1);
	}
	last = mul(d->last_camera, last);
	float2 before_at = last.xy / last.w - (at - d->shift * float2(2, -2) / f->screen_size); // motion vector
	before_at = input.uv + before_at * float2(0.5, -0.5);

	float3 result = now;
	if (d->keep > 0 && last.w > 0 && all(before_at > 0) && all(before_at < 1)) {
		float3 before = squeeze(last_at(d, before_at) * (input.scales.x / input.scales.y));
		// Clips the history to the bounding box of the neighborhood, towards its mean.
		float3 spread = sqrt(max(square - mean * mean, 0)) * 1.25 + 1e-5;
		float3 away   = before - mean;
		float3 part   = abs(away) / spread;
		before = mean + away / max(max(part.x, max(part.y, part.z)), 1);
		result = lerp(now, before, d->keep);
	}
	return float4(min(unsqueeze(result), 65000), 1); // half-float limit, see exposure.slang
}
