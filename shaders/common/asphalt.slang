/*
Asphalt of roads, taxiways, aprons and runways, all from here so that they fit together.

What we see depends on how far away we are. Up close it's the grain: small stones in black tar. It comes from photos of 2 to 5 m, for new, worn
and old asphalt. From further away it's stains, cracks and tire marks, from a photo taken by a drone. Both are always there, on top of each other.
*/
module asphalt;

import frame;
import ground_material;

public struct Asphalt {
	public float3 color;     // compared to the average
	public float2 slope;
	public float  roughness;
};

// New asphalt is black. The Sun bleaches it, and its stones appear. `patches` is ground_noise(1024), and the age is from 0 to 1.
public float  asphalt_age(float patches) { return saturate(0.55 + 0.5 * patches); }
public float3 asphalt_color(float age)   { return lerp(float3(0.033, 0.0325, 0.032), float3(0.088, 0.086, 0.081), age); }

public Asphalt asphalt_at(Frame_Constants *f, float age, int2 origin, float2 at, float2 dx, float2 dy) {
	Asphalt here;
	Ground_Sample large = sample_material(f, ASPHALTS, origin, at, dx, dy);
	here.color = large.color;
	here.slope = large.slope * 0.15; // those of a drone are not real bumps

	// One texture, or two where the age is in between. As that changes slowly, so do they, over tens of meters.
	float kind = clamp((age - 0.3) / 0.2, 0, 2);
	uint  low  = min(uint(kind), 1);
	float next = smoothstep(0.2, 0.8, kind - low);
	Ground_Sample grain = { 0, 0, 0 };
	if (next < 1) {
		Ground_Sample s = sample_material(f, ASPHALT_NEW + low, origin, at, dx, dy);
		grain.color += s.color * (1 - next);
		grain.slope += s.slope * (1 - next);
	}
	if (next > 0) {
		Ground_Sample s = sample_material(f, ASPHALT_NEW + low + 1, origin, at, dx, dy);
		grain.color += s.color * next;
		grain.slope += s.slope * next;
	}
	here.color *= grain.color;
	here.slope += grain.slope;

	/*
	Every stone reflects the Sun in its own direction, which makes small sparks. From further away many stones share a pixel, and their
	average is flat. But together they still reflect in all those directions, so there the surface has to be rougher instead.
	*/
	const float ROUGHNESS = 0.5, BUMPS = 0.2; // the second as in tools/terrain/materials.odin
	float pixel  = min(length(dx), length(dy)) * f->materials[ASPHALT_NEW].repeats * 1024;
	float lost   = smoothstep(0.5, 6, pixel);
	float a      = ROUGHNESS * ROUGHNESS;
	here.roughness = pow(a * a + 2 * BUMPS * BUMPS * lost, 0.25);
	return here;
}
