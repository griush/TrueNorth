module shadow;

import frame;
import bindless;

/*
Which part of the Sun is visible from a point: 0 in the shadow, 1 in the light, and in between where only a part of the
Sun is covered. That is why real shadows are sharp near what makes them, and blurry far away from it: a mountain at 10 km
has an edge that is 90 m wide.
*/
public float sun_visible(Frame_Constants *f, float3 relative) {
	float light = f->shadows->show_terrain != 0 ? terrain_shadow(f->shadows, relative) : 1;
	return light > 0 && f->shadows->show_plane != 0 ? light * plane_shadow(f->shadows, f->sun_direction, relative) : light;
}

/*
The mountains. See shaders/shadow.slang, which makes the textures: they say how high you have to be to see the first bit of
the Sun, and to see all of it. That works for the ground, and also for a plane above it.
*/
public float terrain_shadow(Shadows *s, float3 relative) {
	float light = 1, left = 1; // how much the levels until now don't decide
	for (int i = 0; i < SHADOW_LEVELS; i++) {
		Shadow_Level level = s->levels[i];
		float3 from = relative - level.center;
		float2 at   = float2(dot(from, s->east), dot(from, s->north)) / level.size; // from -0.5 to 0.5
		float  edge = max(abs(at.x), abs(at.y));
		if (edge >= 0.49) { continue; }

		float2 heights = sample_texture_mipmap(level.shadow, Sampler.Linear_Clamp, float2(0.5 + at.x, 0.5 - at.y), 0).xy;
		float  pixel   = level.size / SHADOW_PIXELS;
		// The ground must not cover itself, just because these heights are a bit less exact than what we draw.
		float  height  = dot(from, s->up) + pixel * 0.1;
		float  visible = smoothstep(0, 1, (height - heights.x) / max(heights.y - heights.x, pixel * 0.1));

		// Close to the edge, this changes gradually into the next level. After the last one, there are no shadows.
		float  amount  = left * smoothstep(0.49, 0.42, edge);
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
		float3 from = relative - level.center;
		float2 at   = float2(dot(from, s->east), dot(from, s->north)) / level.size;
		float  edge = max(abs(at.x), abs(at.y));
		if (edge >= 0.49) { continue; }

		float2 heights = sample_texture_mipmap(level.shadow, Sampler.Linear_Clamp, float2(0.5 + at.x, 0.5 - at.y), 0).xy;
		float  blur    = max(heights.y - heights.x, level.size / SHADOW_PIXELS) / 2;
		float  amount  = left * smoothstep(0.49, 0.42, edge);
		// Where nothing makes a shadow, the edge is 10,000 km down. That would spoil the averages.
		edge_at += amount * float2(clamp(dot(from, s->up) - (heights.x + heights.y) / 2, -5000, 5000), min(blur, 1000));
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
	const float SUN_RADIUS = 0.00465; // as an angle: this many meters for every meter to the plane

	float3 from   = relative - s->plane_center;
	float2 at     = float2(dot(from, s->plane_right), dot(from, s->plane_up));
	float  toward = dot(from, sun);
	float  blur   = max(max(-toward, 0) * SUN_RADIUS, 0.015); // at least 2 pixels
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
