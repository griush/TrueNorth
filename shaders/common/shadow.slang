module shadow;

import frame;
import bindless;
import cloud_field;

/*
Which part of the Sun is visible from a point: 0 in the shadow, 1 in the light, and in between where only a part of the
Sun is covered. That is why real shadows are sharp near what makes them, and blurry far away from it: a mountain at 10 km
has an edge that is 90 m wide.
*/
public float sun_visible(Frame_Constants *f, float3 relative) {
	float light = near_shadows(f, relative);
	return light > 0 ? light * far_shadows(f, relative) : 0;
}

// Of mountains and clouds, which are so large and soft that they hardly change over a few meters.
public float far_shadows(Frame_Constants *f, float3 relative) {
	float light = f->shadows->show_terrain != 0 ? terrain_shadow(f->shadows, relative) : 1;
	return light > 0 ? light * cloud_shadow(f, relative) : 0;
}

// Of the plane, trees and buildings. With the `normal` of a flat surface, it doesn't get a shadow from its own edges.
public float near_shadows(Frame_Constants *f, float3 relative, float3 normal = 0) {
	float light = f->shadows->show_plane != 0 ? plane_shadow(f->shadows, f->sun_direction, relative) : 1;
	if (light > 0 && f->near_shadows->show != 0) light *= map_shadow(f->near_shadows, f->sun_direction, relative, normal);
	return light;
}

// Trees are flat in these maps, through the middle of each. So the side that faces the Sun is in the light, and the other one isn't.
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

// Where to draw something in one of those maps.
public float4 near_shadow_position(Frame_Constants *f, uint index, float3 relative) {
	Near_Shadows *s = f->near_shadows;
	float3 from = relative - s->maps[index].center;
	return float4(float2(dot(from, s->right), dot(from, s->up)) / s->maps[index].half_size, 0.5 + dot(from, f->sun_direction) / (2 * NEAR_SHADOW_DEPTH), 1);
}

// Where a point is in one of the levels.
public struct Level_Point {
	public float2 uv;
	public float  height; // meters, as in its textures
	public float  counts; // 1 in the middle, and close to the edge it gradually becomes 0: there the next level takes over
};

public Level_Point level_point(Shadows *s, Shadow_Level level, float3 relative) {
	float3 from = relative - level.center;
	float2 at   = float2(dot(from, s->east), dot(from, s->north)) / level.size;
	return { level_uv(at), dot(from, s->up), smoothstep(0.49, 0.42, max(abs(at.x), abs(at.y))) };
}

/*
The mountains. See shaders/shadow.slang, which makes the textures: they say how high you have to be to see the first bit of
the Sun, and to see all of it. That works for the ground, and also for a plane above it.
*/
public float terrain_shadow(Shadows *s, float3 relative) {
	float light = 1, left = 1; // how much the levels until now don't decide
	for (int i = 0; i < SHADOW_LEVELS; i++) {
		Shadow_Level level = s->levels[i];
		Level_Point  point = level_point(s, level, relative);
		if (point.counts == 0) { continue; }

		float2 heights = sample_texture_mipmap(level.shadow, Sampler.Linear_Clamp, point.uv, 0).xy;
		float  pixel   = level.size / SHADOW_PIXELS;
		// The ground must not cover itself, just because these heights are a bit less exact than what we draw.
		float  height  = point.height + pixel * 0.1;
		float  visible = smoothstep(0, 1, (height - heights.x) / max(heights.y - heights.x, pixel * 0.1));

		float  amount  = left * point.counts; // after the last level, there are no shadows
		light -= amount * (1 - visible);
		left  -= amount;
		if (left < 0.001) { break; }
	}
	return light;
}

// For the air: how many meters a point is above the edge of the shadow (below is negative), and how blurry that edge is.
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
		// Where nothing makes a shadow, the edge is 10,000 km down. That would spoil the averages.
		edge_at += amount * float2(clamp(point.height - (heights.x + heights.y) / 2, -5000, 5000), min(blur, 1000));
		left    -= amount;
		if (left < 0.001) { break; }
	}
	return edge_at + left * float2(5000, 0);
}

// Which part of the way between two points is above the edge.
public float part_above(float2 a, float2 b) {
	float blur = max((a.y + b.y) / 2, 1);
	float low  = min(a.x, b.x) - blur, high = max(a.x, b.x) + blur;
	return saturate(high / (high - low));
}

// The plane: an image of how far its parts are from the Sun, as seen from there. What is behind them is in the shadow.
float plane_shadow(Shadows *s, float3 sun, float3 relative) {
	float3 from   = relative - s->plane_center;
	float2 at     = float2(dot(from, s->plane_right), dot(from, s->plane_up));
	float  toward = dot(from, sun);
	float  blur   = max(max(-toward, 0) * SUN_SIZE, 0.015); // at least 2 pixels
	float  reach  = s->plane_radius + blur;
	if (toward > s->plane_radius || dot(at, at) > reach * reach) { return 1; }

	float depth = saturate(0.5 + (toward + 0.04) / (2 * s->plane_radius)); // 4 cm, so that it doesn't cover itself
	// Look at many points inside a circle as large as the blur, in a spiral like the seeds of a sunflower.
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
