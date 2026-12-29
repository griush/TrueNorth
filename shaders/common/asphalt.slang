/*
Asphalt material, shared by roads, taxiways, aprons and runways for a consistent appearance.

Two scales are combined. The high-frequency aggregate comes from textures of 2 to 5 m, for new, worn and old asphalt. The low-frequency detail, such as
stains, cracks and tire marks, comes from an aerial texture.
*/
module asphalt;

import frame;
import ground_material;

/*
Mean of the roughness maps of the same materials, for new, worn and old. Their variance is negligible, so the maps are not included. Lower values
result in a varnished appearance.
*/
static const float ROUGHNESS[3] = { 0.83, 0.83, 0.93 };
// Scale of the normal map slopes, to prevent exaggerated cracks at low sun elevations.
static const float BUMPS_LEFT = 0.5;
// Roughness for distant views, including the unresolved normal variance, see below.
public static const float ASPHALT_ROUGHNESS = 0.88;

public struct Asphalt {
	public float3 color;     // relative to the mean
	public float2 slope;
	public float  roughness;
};

// New asphalt is dark, and brightens with age as the binder oxidizes and exposes the aggregate. `patches` is ground_noise(1024), and the age is 0 to 1.
public float  asphalt_age(float patches) { return saturate(0.55 + 0.5 * patches); }
// Albedo from 0.03 to 0.15.
public float3 asphalt_color(float age)   { return (0.03 + age * (0.01 + 0.11 * age)) * lerp(float3(1, 0.985, 0.97), float3(1, 0.975, 0.92), age); }

public Asphalt asphalt_at(Frame_Constants *f, float age, int2 origin, float2 at, float2 dx, float2 dy) {
	Asphalt here;
	Ground_Sample large = sample_material(f, ASPHALTS, origin, at, dx, dy);
	here.color = large.color;
	here.slope = large.slope * 0.15; // attenuated, as the normals of the aerial texture are not physical

	// One texture, or a blend of two for intermediate ages. The age varies over tens of meters.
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
	here.slope += grain.slope * BUMPS_LEFT;

	/*
	Specular antialiasing: up close, individual stones cause sparkles. At a distance the normals average out, so the lost variance is converted to
		roughness.
	*/
	const float BUMPS = 0.2 * BUMPS_LEFT; // as in generator/materials.odin
	float pixel  = min(length(dx), length(dy)) * f->materials[ASPHALT_NEW].repeats * 1024;
	float lost   = smoothstep(0.5, 6, pixel);
	float rough  = lerp(ROUGHNESS[low], ROUGHNESS[low + 1], next);
	float a      = rough * rough;
	here.roughness = pow(a * a + 2 * BUMPS * BUMPS * lost, 0.25);
	return here;
}
