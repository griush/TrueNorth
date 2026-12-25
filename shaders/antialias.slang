/*
Smooth edges. A pixel is one color, so where the wing ends, a line of pixels becomes stairs. It should be a mix of what is inside of
the pixel, but drawing everything many times would be far too slow.

So we do that over time, "temporal anti-aliasing": in each frame the camera moves by a part of a pixel, and we mix about the last ten.
For that we have to know where in the last frame each point was. Two things keep old colors from leaving trails:

	1. The plane moves with the camera and the world doesn't, so they come from different places.
	2. An old color that is unlike everything around the pixel now belongs to something else, so we pull it towards the new ones.
*/
import frame;
import bindless;
import exposure;
import screen;

// Must match antialias.odin.
struct Antialias_Data {
	float4x4 last_camera;
	Frame_Constants *frame;
	float4 rotation, last_rotation; // of the plane
	float3 position, last_position; // of the plane, relative to the camera of that frame
	float3 camera_moved;
	float2 shift;           // of the camera in this frame, in pixels
	uint   image, depth, last;
	uint   clouds;          // texture with how far they are
	uint   has_clouds;
	uint   last_adapted;    // like `adapted` in frame.slang
	float  keep;            // how much of the last frame stays
};
struct Antialias_Constants { Antialias_Data *data; };
[[vk::push_constant]] ConstantBuffer<Antialias_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 uv       : UV;
	nointerpolation float2 scales : SCALES; // of the light, now and in the last frame
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Screen_Varyings s = screen_vertex(index);
	return { s.position, s.uv, float2(light_scale(constants.data->frame->adapted), light_scale(constants.data->last_adapted)) };
}

// Mixing real light would let one very bright pixel win from all others, and the edge of the Sun would still be stairs. So squeeze it
// first. Brightness is apart from color here (YCoCg), as eyes see it much better.
float3 squeeze(float3 c) {
	float3 y = float3(dot(c, float3(0.25, 0.5, 0.25)), dot(c, float3(0.5, 0, -0.5)), dot(c, float3(-0.25, 0.5, -0.25)));
	return y / (1 + y.x);
}

float3 unsqueeze(float3 y) {
	y /= max(1 - y.x, 1e-6);
	return max(float3(y.x + y.y - y.z, y.x + y.z, y.x - y.y - y.z), 0);
}

// The last image between its pixels, with "Catmull-Rom" curves. A normal mix would make it blurrier in every frame.
float3 last_at(Antialias_Data *d, float2 uv) {
	float2 size   = d->frame->screen_size;
	float2 p      = uv * size;
	float2 middle = floor(p - 0.5) + 0.5;
	float2 f      = p - middle;
	float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f);
	float2 w2 = f * (0.5 + f * (2 - 1.5 * f)),  w3 = f * f * (-0.5 + 0.5 * f);
	float2 w12 = w1 + w2;
	float2 at0 = (middle - 1) / size, at12 = (middle + w2 / w12) / size, at3 = (middle + 2) / size;

	// The 4 corners count for almost nothing, so leave them out.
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
			// The camera moved a bit, so this isn't exactly the middle of that pixel.
			float2 from   = float2(x, y) - d->shift;
			float  weight = exp(-2.3 * dot(from, from));
			now     += color * weight;
			weights += weight;
			mean    += color / 9;
			square  += color * color / 9;
			// An edge moves with what is in front.
			float depth = sample_texture_mipmap(d->depth, Sampler.Nearest_Clamp, uv, 0).x;
			if (depth > nearest) { nearest = depth; plane = pixel.a; }
		}
	}
	now /= weights;

	// Where was this in the last frame?
	float2 at   = input.uv * float2(2, -2) + float2(-1, 1);
	float3 view = f->forward + f->right * at.x + f->up * at.y;
	float4 last = float4(view, 0); // the sky
	if (nearest > 0) {
		last = float4(view * f->near / nearest, 1);
		if (plane < 0) { // see `surface_light` in atmosphere.slang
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
	float2 before_at = last.xy / last.w - (at - d->shift * float2(2, -2) / f->screen_size); // how far it moved
	before_at = input.uv + before_at * float2(0.5, -0.5);

	float3 result = now;
	if (d->keep > 0 && last.w > 0 && all(before_at > 0) && all(before_at < 1)) {
		float3 before = squeeze(last_at(d, before_at) * (input.scales.x / input.scales.y));
		// The closest place to it in a box around the new colors, on the line to their middle.
		float3 spread = sqrt(max(square - mean * mean, 0)) * 1.25 + 1e-5;
		float3 away   = before - mean;
		float3 part   = abs(away) / spread;
		before = mean + away / max(max(part.x, max(part.y, part.z)), 1);
		result = lerp(now, before, d->keep);
	}
	return float4(min(unsqueeze(result), 65000), 1); // see exposure.slang
}
