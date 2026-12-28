/*
Ambient occlusion in screen space (GTAO by Jorge Jimenez et al.): estimates the visible fraction of the sky from the depth buffer. For a few slices
through each point, the horizon angles on both sides are determined, and the visibility in between is integrated analytically.

	1. corners_fragment evaluates it at half resolution, with a few random slices per pixel and temporal accumulation. The alpha channel of the
	   scene contains the ambient fraction of the radiance, as direct sunlight is not affected.
	2. show_fragment applies a depth-aware blur, and darkens the image. Remaining noise is removed by TAA.
*/
import frame;
import bindless;
import screen;
import trees;
import numbers;

// Must match corners.odin.
struct Corners_Constants {
	float4x4 last_camera;
	Frame_Constants *frame;
	uint   image, depth;
	uint   corners, last; // output of the first pass, for this frame and the previous one
	float  strength;      // 1 is physical
	float  keep;          // history weight
	float2 size;          // of these textures, in px
	float3 camera_moved;
};
[[vk::push_constant]] ConstantBuffer<Corners_Constants> constants;

static const int   SLICES = 2;
static const int   STEPS  = 3;    // per side of each slice
static const float WIDTH  = 0.12; // sampling radius relative to distance, which is constant in screen space
static const float NEAREST = 0.5, FURTHEST = 200; // m, limits of the radius
static const float FADE = 4000, END = 10000;     // m, fade-out range, where aerial perspective dominates

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

// Linear view depth in m, or 0 for the sky.
float distance_at(float2 uv) {
	float depth = sample_texture_mipmap(constants.depth, Sampler.Nearest_Clamp, uv, 0).x;
	return depth > 0 ? constants.frame->near / depth : 0;
}

// View space: right, up and backward.
float3 place_at(float2 uv, float distance, float2 extent) {
	return float3((uv.x * 2 - 1) * extent.x, (1 - uv.y * 2) * extent.y, -1) * distance;
}

// Position derivatives. At depth discontinuities the smaller of both one-sided differences is used, which is on the same surface.
float3 toward(float3 place, float2 uv, float2 pixel, float2 extent) {
	float before = distance_at(uv - pixel), after = distance_at(uv + pixel);
	if (before <= 0) before = 1e9;
	if (after  <= 0) after  = 1e9;
	return abs(after + place.z) < abs(before + place.z) ? place_at(uv + pixel, after, extent) - place : place - place_at(uv - pixel, before, extent);
}

// Temporal accumulation, if the history is valid.
float with_last(float missing, float2 uv, float2 own_uv, float distance) {
	Frame_Constants *f = constants.frame;
	float2 at     = uv * float2(2, -2) + float2(-1, 1);
	float4 last   = mul(constants.last_camera, float4((f->forward + f->right * at.x + f->up * at.y) * distance + constants.camera_moved, 1));
	float2 before = own_uv + last.xy / last.w * float2(0.5, -0.5) + 0.5 - (uv - f->shift); // motion vector, without the TAA jitter
	if (constants.keep <= 0 || last.w <= 0 || any(before < 0) || any(before > 1)) return missing;
	float2 old = sample_texture_mipmap(constants.last, Sampler.Linear_Clamp, before, 0).xy;
	if (!all(isfinite(old))) return missing;
	return lerp(missing, old.x, constants.keep * smoothstep(0.15, 0.05, abs(old.y - last.w) / last.w));
}

// x is the occlusion, and y the depth.
[shader("fragment")]
float2 corners_fragment(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 screen   = f->screen_size;
	float2 uv       = (floor(input.uv * screen) + 0.5) / screen; // center of a full-resolution pixel
	float  distance = distance_at(uv);
	if (distance <= 0 || distance > END) return float2(0, distance);

	float  share    = sample_texture_mipmap(constants.image, Sampler.Nearest_Clamp, uv, 0).a;
	if (!isfinite(share)) share = 0; // a NaN would propagate through the history
	if (share < 0) share += 2; // aircraft, see atmosphere.slang
	share *= smoothstep(END, FADE, distance) * constants.strength;
	if (share < 0.02) return float2(0, distance);

	float2 extent = float2(length(f->right), length(f->up));
	float3 place  = place_at(uv, distance, extent);
	float3 to_us  = -normalize(place);
	float3 normal = normalize(cross(toward(place, uv, float2(1 / screen.x, 0), extent), toward(place, uv, float2(0, -1 / screen.y), extent)));

	float radius = clamp(distance * WIDTH, NEAREST, FURTHEST);
	float pixels = min(radius / distance * screen.y / (2 * extent.y), screen.y * 0.15);
	float turn   = moving_noise(f, input.position.xy), start = moving_noise(f, input.position.yx + 37);

	float seen = 0;
	for (int i = 0; i < SLICES; i++) {
		float  angle = (i + turn) * PI / SLICES;
		float2 way   = float2(cos(angle), sin(angle));
		// Angle of the projected normal in this slice.
		float3 along = float3(way, 0);
		float3 axis  = normalize(cross(along, to_us));
		float3 flat  = normal - axis * dot(normal, axis);
		float  size  = max(length(flat), 1e-4);
		float  lean  = sign(dot(along - to_us * dot(along, to_us), flat)) * acos(clamp(dot(flat, to_us) / size, -1, 1));

		float2 horizon;
		for (int side = 0; side < 2; side++) {
			float s       = side == 0 ? -1 : 1;
			float lowest  = cos(lean + s * PI / 2); // horizon of the surface itself
			float highest = lowest;
			for (int j = 0; j < STEPS; j++) {
				float  part = (j + start) / STEPS;
				float2 at   = (floor(uv * screen + way * float2(1, -1) * s * (part * part * pixels + 1.5)) + 0.5) / screen; // samples are concentrated near the center
				float  d    = distance_at(at);
				if (d <= 0 || any(at < 0) || any(at > 1)) continue;
				float3 from = place_at(at, d, extent) - place;
				float  away = length(from);
				// Falloff with depth difference, so that the aircraft doesn't occlude distant terrain.
				highest = max(highest, lerp(lowest, dot(from, to_us) / away, smoothstep(radius, radius * 0.4, away)));
			}
			horizon[side] = lean + clamp(s * acos(clamp(highest, -1, 1)) - lean, -PI / 2, PI / 2);
		}
		float2 arc = cos(lean) + 2 * horizon * sin(lean) - cos(2 * horizon - lean);
		seen += size * (arc.x + arc.y) / 4;
	}
	if (!isfinite(seen)) seen = SLICES; // undefined normal
	return float2(with_last((1 - saturate(seen / SLICES)) * share, uv, input.uv, distance), distance);
}

[shader("fragment")]
float4 show_fragment(Screen_Varyings input) : SV_Target {
	float distance = distance_at(input.uv);
	if (distance <= 0 || distance > END) discard;

	float2 at     = input.uv * constants.size - 0.5;
	float2 middle = floor(at + 0.5), part = at - middle;
	float  sum = 0, weights = 0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			float2 pixel  = sample_texture_mipmap(constants.corners, Sampler.Nearest_Clamp, (middle + float2(x, y) + 0.5) / constants.size, 0).xy;
			float2 from   = abs(float2(x, y) - part);
			float  weight = (1.5 - from.x) * (1.5 - from.y) * max(1 - abs(pixel.y - distance) / (distance * 0.04), 1e-3);
			sum     += pixel.x * weight;
			weights += weight;
		}
	}
	return float4(float3(1 - sum / weights), 1);
}
