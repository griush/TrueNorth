module reflections;

import frame;
import bindless;
import exposure;

/*
Screen-space reflections: marches a ray through the depth image of the previous frame, and returns the radiance where it meets a surface. Anything outside of
the screen or hidden behind other surfaces is missing, so `a` is the confidence, from 0 to 1.
*/
public float4 screen_reflection(Frame_Constants *f, float3 relative, float3 direction, float noise) {
	Reflections *r = f->reflections;
	if (r->valid == 0) return 0;
	const int   STEPS = 14, REFINE = 4;
	const float REACH = 500, LEAST = 1.5; // m
	float3 from = relative + r->moved;
	float  before = LEAST;
	for (int i = 0; i < STEPS; i++) {
		float part = (i + noise) / STEPS;
		float t    = LEAST + REACH * part * part; // denser at the start
		float2 uv; float behind;
		if (!behind_at(r, from + direction * t, uv, behind)) return 0;
		float thick = max((t - before) * 1.5, 1.5);
		if (behind > 0 && behind < thick) {
			float low = before, high = t;
			for (int j = 0; j < REFINE; j++) {
				float middle = (low + high) / 2;
				float2 at; float away;
				if (!behind_at(r, from + direction * middle, at, away)) break;
				if (away > 0) { high = middle; uv = at; } else low = middle;
			}
			float2 edge  = saturate(min(uv, 1 - uv) * 12);
			float3 light = sample_texture_mipmap(r->image, Sampler.Linear_Clamp, uv, 0).rgb / light_scale(r->adapted);
			return all(isfinite(light)) ? float4(light, edge.x * edge.y * smoothstep(1, 0.8, part)) : 0;
		}
		before = t;
	}
	return 0;
}

// Distance of a point behind the surface in that frame, in m along the view axis. False if it is outside of the screen.
bool behind_at(Reflections *r, float3 at, out float2 uv, out float behind) {
	float4 clip = mul(r->last_camera, float4(at, 1));
	uv     = clip.xy / clip.w * float2(0.5, -0.5) + 0.5;
	behind = -1;
	if (clip.w <= r->near || any(uv <= 0) || any(uv >= 1)) return false;
	float depth = sample_texture_mipmap(r->depth, Sampler.Nearest_Clamp, uv, 0).x;
	if (depth > 0) behind = clip.w - r->near / depth;
	return true;
}
