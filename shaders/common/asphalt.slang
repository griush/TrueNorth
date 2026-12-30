/*
Asphalt material, shared by roads, taxiways, aprons and runways for a consistent appearance.

Two scales are combined. The high-frequency aggregate comes from textures of 2 to 5 m, for new, worn and old asphalt. The low-frequency detail, such as
stains, cracks and tire marks, comes from an aerial texture.
*/
module asphalt;

import frame;
import ground_material;

// Mean roughness for distant views, including the unresolved normal variance.
public static const float ASPHALT_ROUGHNESS = 0.88;

public struct Asphalt {
	public float3 color;     // relative to the mean
	public float2 slope;
	public float  roughness;
	public float  occlusion; // relative to the mean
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
	Ground_Sample grain = no_sample();
	if (next < 1) add_sample(grain, sample_material(f, ASPHALT_NEW + low,     origin, at, dx, dy), 1 - next);
	if (next > 0) add_sample(grain, sample_material(f, ASPHALT_NEW + low + 1, origin, at, dx, dy), next);
	here.color *= grain.color;
	here.slope += grain.slope;
	// At a distance, the variance of the normals is included in the mipmaps of the roughness, see pack/import.odin.
	here.roughness = saturate(grain.orm.y * large.orm.y / max(mean_orm(f, ASPHALTS).y, 0.05));
	here.occlusion = grain.orm.x * large.orm.x;
	return here;
}
