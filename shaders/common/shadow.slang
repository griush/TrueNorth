module shadow;

import frame;
import bindless;
import cloud_field;

/*
Visible fraction of the solar disk: 0 in the umbra, 1 in full light, and intermediate in the penumbra. The width of the penumbra is proportional to the
distance of the occluder: 90 m at 10 km.
*/
public float sun_visible(Frame_Constants *f, float3 relative) {
	float light = near_shadows(f, relative);
	return light > 0 ? light * far_shadows(f, relative) : 0;
}

// Terrain and cloud shadows, which vary slowly in space.
public float far_shadows(Frame_Constants *f, float3 relative) {
	float light = f->shadows->show_terrain != 0 ? terrain_shadow(f->shadows, relative) : 1;
	return light > 0 ? light * cloud_shadow(f, relative) : 0;
}

// Shadows of the aircraft, trees and buildings. `normal` is used for a bias on flat surfaces, to prevent self-shadowing.
public float near_shadows(Frame_Constants *f, float3 relative, float3 normal = 0) {
	float light = f->shadows->show_plane != 0 ? plane_shadow(f->shadows, f->sun_direction, relative) : 1;
	if (light > 0 && f->near_shadows->show != 0) light *= map_shadow(f->near_shadows, f->sun_direction, relative, normal);
	return light;
}

// Trees are rendered as planes through their center, so the side facing the Sun is lit.
float map_shadow(Near_Shadows *s, float3 sun, float3 relative, float3 normal) {
	float light = 1, left = 1;
	for (int i = 0; i < 3; i++) {
		Near_Shadow map = s->maps[i];
		const float PIXELS = 2048; // as in near_shadows.odin
		float3 from   = relative - map.center + normal * map.half_size / PIXELS * 5 / 2;
		float2 at     = float2(dot(from, s->right), dot(from, s->up)) / map.half_size;
		float  counts = left * smoothstep(1, 0.85, max(abs(at.x), abs(at.y)));
		float  toward = dot(from, sun);
		if (counts == 0 || abs(toward) > NEAR_SHADOW_DEPTH) continue;

		float  depth = 0.5 + (toward + (any(normal != 0) ? 0.02 : 0.3)) / (2 * NEAR_SHADOW_DEPTH);
		float2 uv    = level_uv(at / 2);
		float  sum   = 0;
		for (int j = 0; j < 4; j++) {
			const float2 AROUND[4] = { float2(-1.2, -0.4), float2(0.4, -1.2), float2(1.2, 0.4), float2(-0.4, 1.2) };
			sum += sample_shadow(map.map, uv + AROUND[j] / PIXELS, depth);
		}
		light -= counts * (1 - sum / 4);
		left  -= counts;
		if (left < 0.001) break;
	}
	return light;
}

// Projection into a shadow cascade.
public float4 near_shadow_position(Frame_Constants *f, uint index, float3 relative) {
	Near_Shadows *s = f->near_shadows;
	float3 from = relative - s->maps[index].center;
	return float4(float2(dot(from, s->right), dot(from, s->up)) / s->maps[index].half_size, 0.5 + dot(from, f->sun_direction) / (2 * NEAR_SHADOW_DEPTH), 1);
}

// Position relative to a cascade.
public struct Level_Point {
	public float2 uv;
	public float  height; // m, relative to the reference plane of the textures
	public float  counts; // weight: 1 in the center, with a fade to the next cascade at the edge
};

public Level_Point level_point(Shadows *s, Shadow_Level level, float3 relative) {
	float3 from = relative - level.center;
	float2 at   = float2(dot(from, s->east), dot(from, s->north)) / level.size;
	return { level_uv(at), dot(from, s->up), smoothstep(0.49, 0.42, max(abs(at.x), abs(at.y))) };
}

/*
Terrain shadows. The textures from shaders/shadow.slang contain the heights at which the upper and the lower limb of the Sun become visible, so they are
valid for the ground and for any point above it.
*/
public float terrain_shadow(Shadows *s, float3 relative) {
	float light = 1, left = 1; // weight not yet covered by finer cascades
	for (int i = 0; i < SHADOW_LEVELS; i++) {
		Shadow_Level level = s->levels[i];
		Level_Point  point = level_point(s, level, relative);
		if (point.counts == 0) { continue; }

		float2 heights = sample_texture_mipmap(level.shadow, Sampler.Linear_Clamp, point.uv, 0).xy;
		float  pixel   = level.size / SHADOW_PIXELS;
		// Bias against self-shadowing, as these heights are less precise than the rendered terrain.
		float  height  = point.height + pixel * 0.1;
		float  visible = smoothstep(0, 1, (height - heights.x) / max(heights.y - heights.x, pixel * 0.1));

		float  amount  = left * point.counts; // no shadows beyond the last cascade
		light -= amount * (1 - visible);
		left  -= amount;
		if (left < 0.001) { break; }
	}
	return light;
}

// For the atmosphere: height above the shadow boundary in meters, negative below it, and the width of the penumbra.
public float2 shadow_edge(Shadows *s, float3 relative) {
	float2 edge_at = 0;
	float  left = 1;
	for (int i = 0; i < SHADOW_LEVELS; i++) {
		Shadow_Level level = s->levels[i];
		Level_Point  point = level_point(s, level, relative);
		if (point.counts == 0) { continue; }

		float2 heights = sample_texture_mipmap(level.shadow, Sampler.Linear_Clamp, point.uv, 0).xy;
		float  blur    = max(heights.y - heights.x, level.size / SHADOW_PIXELS) / 2;
		float  amount  = left * point.counts;
		// Without occluders the boundary is at -10,000 km, which is clamped for averaging.
		edge_at += amount * float2(clamp(point.height - (heights.x + heights.y) / 2, -5000, 5000), min(blur, 1000));
		left    -= amount;
		if (left < 0.001) { break; }
	}
	return edge_at + left * float2(5000, 0);
}

// Fraction of the segment between two points that is above the boundary.
public float part_above(float2 a, float2 b) {
	float blur = max((a.y + b.y) / 2, 1);
	float low  = min(a.x, b.x) - blur, high = max(a.x, b.x) + blur;
	return saturate(high / (high - low));
}

// Aircraft shadow map: orthographic depth from the direction of the Sun.
float plane_shadow(Shadows *s, float3 sun, float3 relative) {
	float3 from   = relative - s->plane_center;
	float2 at     = float2(dot(from, s->plane_right), dot(from, s->plane_up));
	float  toward = dot(from, sun);
	float  blur   = max(max(-toward, 0) * SUN_SIZE, 0.015); // at least 2 texels
	float  reach  = s->plane_radius + blur;
	if (toward > s->plane_radius || dot(at, at) > reach * reach) { return 1; }

	float depth = saturate(0.5 + (toward + 0.04) / (2 * s->plane_radius)); // bias of 4 cm against self-shadowing
	// Percentage-closer filtering with a Vogel disk of the size of the penumbra.
	int   count = blur < 0.05 ? 32 : 64;
	float sum   = 0;
	for (int i = 0; i < count; i++) {
		float  r     = sqrt((i + 0.5) / count) * blur;
		float  angle = i * 2.39996323;
		float2 p     = (at + r * float2(cos(angle), sin(angle))) / (2 * s->plane_radius);
		sum += any(abs(p) > 0.5) ? 1 : sample_shadow(s->plane_map, float2(0.5 + p.x, 0.5 - p.y), depth);
	}
	return sum / count;
}
