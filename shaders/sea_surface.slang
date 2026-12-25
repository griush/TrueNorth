/*
The surface of the sea around the camera, with real waves. It's a round net: rings around the point below the camera, closer together
near it. The net moves along with the camera, but waves stay where they are, as every point looks up its place on the water.
*/
import frame;
import exposure;
import atmosphere;
import sea;
import waves;
import bindless;
import noise;
import numbers;
import shadow;

// Must match sea.odin.
static const int RINGS  = 640;
static const int SPOKES = 448;

[[vk::push_constant]] ConstantBuffer<Only_Frame> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE;
	float2 place    : PLACE;    // on the water, before it moved with the waves
	float  coast    : COAST;    // meters, as in the shadow maps
	float  exposed  : EXPOSED;  // from 0 in a harbor to 1 at an open coast
	float  cliff    : CLIFF;    // from 0 near a beach to 1 near a coast of steep rock
	float  crest    : CREST;    // height of the wave, compared to the others
};

// How high the land is there above `relative`, and how far the coast is, in meters: negative at sea. From the images of the land from above, see shadows.odin.
float2 land_at(Frame_Constants *f, float3 relative) {
	Shadows *s = f->shadows;
	for (int i = 0; i < SHADOW_LEVELS; i++) {
		Level_Point point = level_point(s, s->levels[i], relative);
		if (point.counts > 0) return sample_texture_mipmap(s->levels[i].heights, Sampler.Linear_Clamp, point.uv, 0).xy - float2(point.height, 0);
	}
	return float2(0, -1000);
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Sea *sea = f->sea;
	float ring  = float(index / (SPOKES + 1)) / RINGS;
	float spoke = float(index % (SPOKES + 1)) / SPOKES;

	// Evenly spaced below the camera, and further away each ring is a bit larger than the one before.
	float height  = max(f->height, 0.5);
	float steps   = asinh(sea->reach / height);
	float radius  = height * sinh(ring * steps);
	float angle   = f->view_middle + (spoke * 2 - 1) * f->view_width;
	float spacing = max(sqrt(radius * radius + height * height) * steps / RINGS, radius * 2 * f->view_width / SPOKES);

	// The Earth is round. Aim a bit lower for that, and then look exactly where we hit the sea.
	float3 direction = (f->east * sin(angle) + f->north * cos(angle)) * radius - f->local_up * (height + radius * radius / (2 * EARTH_RADIUS));
	float  hit = hit_sea(f, direction);
	float3 relative = direction * (hit > 0 ? hit : 1);
	float2 place    = water_place(f, relative);

	Varyings output;
	output.place = place;
	output.coast = land_at(f, relative).y;

	// In how many of 8 directions is there only water? In a harbor there are few, and then there is no space for waves. We know how far
	// the closest coast is, so every step can be that long without missing even a narrow breakwater. This is "sphere tracing".
	float open = 0, cliff = 0;
	for (int i = 0; i < 8; i++) {
		float  turn = i * 2 * PI / 8 + 0.2;
		float3 way  = f->east * sin(turn) + f->north * cos(turn);
		float  free = 1, distance = 30 + max(output.coast, 0);
		for (int j = 0; j < 10 && distance < 1600 && free > 0; j++) {
			float water = max(-land_at(f, relative + way * distance).y, 0);
			free = min(free, water * 6 / distance); // a coast that we only just miss also stops some of the waves
			distance += max(water, 20);
		}
		open += free / 8;
		// And what does the closest land look like, a bit further than its edge?
		if (free == 0 && distance < 150) cliff = max(cliff, smoothstep(4, 14, land_at(f, relative + way * (distance + 15)).x) * smoothstep(150, 80, distance));
	}
	output.cliff   = cliff;
	output.exposed = smoothstep(0.12, 0.4, open);

	// Waves are lower in shallow water, and end at the beach. There the water only goes slowly up and down.
	float offshore = max(-output.coast, 0);
	float amount = saturate(offshore / ((12 + 14 * sea->wave_height) * (1 - 0.6 * cliff))) * lerp(0.2, 1, output.exposed);
	amount *= smoothstep(1, 0.75, radius / sea->reach);
	float3 offset = amount > 0 ? wave_offset(sea, place, spacing) * amount : 0;
	offset.z += (1 - amount) * exp(-offshore / 40) * min(sea->wave_height, 1.5) * 0.22 * output.exposed
	          * (0.6 + sin(sea->time * 0.9 + ground_waves(f, relative, 128) * 4));

	offset.z += surf_height(f, relative, offshore) * output.exposed * (1 - cliff) * saturate(2 - spacing / 2); // if there are enough points for it

	float3 up = up_at(f, relative);
	output.relative = relative + f->east * offset.x + f->north * offset.y + up * offset.z;
	output.position = mul(f->camera, float4(output.relative, 1));
	output.crest    = offset.z / max(sea->wave_height, 0.1);
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 dx = ddx(input.place), dy = ddy(input.place);
	float  pixel = min(length(dx), length(dy));
	// Land that is lower than the sea stays dry, but waves may go up the beach.
	float beach = input.coast > 0 ? surf_reach(f, input.relative) : 1;
	float thin  = smoothstep(beach, beach * 0.4, input.coast); // the film of water that runs up the sand
	if (thin <= 0) return 0; // `discard` would be slower: then the GPU can't skip what is behind a mountain

	float offshore = max(-input.coast, 0);
	float calm     = saturate(offshore / 60) * 0.65 + 0.35;
	Wave_Surface waves = wave_surface(f->sea, input.place, dx, dy, calm * lerp(0.45, 1, input.exposed));
	waves.foam *= saturate(offshore / 40) * input.exposed;
	// The wind doesn't blow evenly, which you can see on the water.
	waves.roughness *= 1 + 0.35 * ground_waves(f, input.relative, 1024) + 0.25 * ground_waves(f, input.relative, 256);

	Water_Surface surface = water_surface(f, input.relative, input.place, waves, surf(f, input.relative, -input.coast, input.exposed, input.cliff, pixel), pixel);

	// Light goes through the thin top of a wave, which makes it green.
	float3 up = up_at(f, input.relative);
	float3 glow = float3(0.01, 0.05, 0.04) * saturate(input.crest) * skylight_at(f, 0, up) * (1 - surface.opacity);

	// Harbors are too dirty to see the bottom.
	float  slope = dot(up, f->sun_direction);
	float  dirt  = (1 - input.exposed) * 0.85 * (1 - surface.opacity);
	float3 dirty = float3(0.018, 0.045, 0.045) * (sunlight_at(f, 0, up) * max(slope, 0) * sun_visible(f, input.relative) + skylight_at(f, 0, up)) / PI;
	surface.light    = (surface.light * surface.opacity + dirty * dirt) / (surface.opacity + dirt);
	surface.opacity += dirt;

	// Air is already in front of what is below, and `opacity` only adds it for our part.
	return float4(stored(f, through_air(f, surface.light + glow, input.relative)), surface.opacity * thin);
}
