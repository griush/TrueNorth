/*
Displaced ocean mesh around the camera: concentric rings around its nadir, with a spacing that increases with distance. The mesh follows the camera, while
the displacement is sampled in world coordinates.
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
	float2 place    : PLACE;    // undisplaced position on the water
	float  coast    : COAST;    // m, as in the shadow maps
	float  exposed  : EXPOSED;  // 0 in harbors to 1 at open coasts
	float  cliff    : CLIFF;    // 0 at beaches to 1 at steep rocky coasts
	float  crest    : CREST;    // relative height of the wave
};

// Terrain height above `relative`, and signed distance to the coastline in meters, negative in the sea. From the top-view terrain maps, see shadows.odin.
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

	// Uniform spacing below the camera, and increasing ring size beyond.
	float height  = max(f->height, 0.5);
	float steps   = asinh(sea->reach / height);
	float radius  = height * sinh(ring * steps);
	float angle   = f->view_middle + (spoke * 2 - 1) * f->view_width;
	float spacing = max(sqrt(radius * radius + height * height) * steps / RINGS, radius * 2 * f->view_width / SPOKES);

	// Approximate drop due to the curvature of the Earth, followed by the exact intersection with the sea.
	float3 direction = (f->east * sin(angle) + f->north * cos(angle)) * radius - f->local_up * (height + radius * radius / (2 * EARTH_RADIUS));
	float  hit = hit_sea(f, direction);
	float3 relative = direction * (hit > 0 ? hit : 1);
	float2 place    = water_place(f, relative);

	Varyings output;
	output.place = place;
	output.coast = land_at(f, relative).y;

	// Exposure to the open sea: fraction of 8 directions that are free of land, which is low in harbors. Uses sphere tracing with the distance to the coastline
	// as the step size, so narrow breakwaters are not missed.
	float open = 0, cliff = 0;
	for (int i = 0; i < 8; i++) {
		float  turn = i * 2 * PI / 8 + 0.2;
		float3 way  = f->east * sin(turn) + f->north * cos(turn);
		float  free = 1, distance = 30 + max(output.coast, 0);
		for (int j = 0; j < 10 && distance < 1600 && free > 0; j++) {
			float water = max(-land_at(f, relative + way * distance).y, 0);
			free = min(free, water * 6 / distance); // soft occlusion by a nearby coastline
			distance += max(water, 20);
		}
		open += free / 8;
		// Coast type at the nearest land, slightly inland of the coastline.
		if (free == 0 && distance < 150) cliff = max(cliff, smoothstep(4, 14, land_at(f, relative + way * (distance + 15)).x) * smoothstep(150, 80, distance));
	}
	output.cliff   = cliff;
	output.exposed = smoothstep(0.12, 0.4, open);

	// Wave height decreases in shallow water and vanishes at the beach, where only the swash remains.
	float offshore = max(-output.coast, 0);
	float amount = saturate(offshore / ((12 + 14 * sea->wave_height) * (1 - 0.6 * cliff))) * lerp(0.2, 1, output.exposed);
	amount *= smoothstep(1, 0.75, radius / sea->reach);
	float3 offset = amount > 0 ? wave_offset(sea, place, spacing) * amount : 0;
	offset.z += (1 - amount) * exp(-offshore / 40) * min(sea->wave_height, 1.5) * 0.22 * output.exposed
	          * (0.6 + sin(sea->time * 0.9 + ground_waves(f, relative, 128) * 4));

	offset.z += surf_height(f, relative, offshore) * output.exposed * (1 - cliff) * saturate(2 - spacing / 2); // if the mesh resolution is sufficient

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
	// Land below sea level remains dry, but waves can run up the beach.
	float beach = input.coast > 0 ? surf_reach(f, input.relative) : 1;
	float thin  = smoothstep(beach, beach * 0.4, input.coast); // swash film on the sand
	if (thin <= 0) return 0; // faster than `discard`, which disables early depth testing

	float offshore = max(-input.coast, 0);
	float calm     = saturate(offshore / 60) * 0.65 + 0.35;
	Wave_Surface waves = wave_surface(f->sea, input.place, dx, dy, calm * lerp(0.45, 1, input.exposed));
	waves.foam *= saturate(offshore / 40) * input.exposed;
	// Gusts cause visible variation of the surface roughness.
	waves.roughness *= 1 + 0.35 * ground_waves(f, input.relative, 1024) + 0.25 * ground_waves(f, input.relative, 256);

	Water_Surface surface = water_surface(f, input.relative, input.place, waves, surf(f, input.relative, -input.coast, input.exposed, input.cliff, pixel), pixel);

	// Subsurface scattering in thin wave crests, which appear green.
	float3 up = up_at(f, input.relative);
	float3 glow = float3(0.01, 0.05, 0.04) * saturate(input.crest) * skylight_at(f, 0, up) * (1 - surface.opacity);

	// High turbidity in harbors.
	float  slope = dot(up, f->sun_direction);
	float  dirt  = (1 - input.exposed) * 0.85 * (1 - surface.opacity);
	float3 dirty = float3(0.018, 0.045, 0.045) * (sunlight_at(f, 0, up) * max(slope, 0) * sun_visible(f, input.relative) + skylight_at(f, 0, up)) / PI;
	surface.light    = (surface.light * surface.opacity + dirty * dirt) / (surface.opacity + dirt);
	surface.opacity += dirt;

	// The background already includes aerial perspective, so it is weighted by `opacity`.
	return float4(stored(f, through_air(f, surface.light + glow, input.relative)), surface.opacity * thin);
}
