module ground_material;

import frame;
import bindless;
import numbers;

/*
Close-range terrain materials. See generator/materials.odin.

A texture of 2 m has visible repetition at a distance, and converges to its mean color. The texture scale is therefore increased in steps of 4 with the
pixel footprint, which provides constant detail in screen space. This relies on the approximate self-similarity of natural materials.
*/

// As in materials.odin.
public static const uint GRASSES = 0, SHRUBS = 1, ROCKS = 2, SOIL = 3, STONES = 4, SAND = 5, SNOWY = 6, ASPHALTS = 7;
public static const uint ASPHALT_NEW = 8; // followed by worn and old, see asphalt.slang
public static const uint ROCKS_VOLCANIC = 11, SAND_DESERT = 12;
public static const uint ROOF_TILES = 13, ROOF_SLATE = 14, ROOF_BITUMEN = 15, WALL_BRICK = 16, WALL_PLASTER = 17, WALL_CONCRETE = 18, WALL_METAL = 19;

/*
Specular intensity. Vegetation shadows its own reflections at grazing angles, so it has none, like the leaves of the models. Loose ground has cavities that
the normal maps don't resolve.
*/
public static const float LOOSE_SHINE = 0.5;
public float material_shine(uint material) { return material == GRASSES || material == SHRUBS ? 0 : LOOSE_SHINE; }

public struct Ground_Sample {
	public float3 color;  // relative to the mean, 1 is neutral
	public float2 slope;  // normal map slope along both texture axes
	public float  height; // 0 to 1
	public float3 orm;    // occlusion relative to the mean, roughness and metalness
};

// Adds `s` with a weight. Start with an empty sample.
public Ground_Sample no_sample() { return { 0, 0, 0, 0 }; }
public void add_sample(inout Ground_Sample sum, Ground_Sample s, float weight) {
	sum.color  += s.color  * weight;
	sum.slope  += s.slope  * weight;
	sum.height += s.height * weight;
	sum.orm    += s.orm    * weight;
}

public Ground_Sample mix_samples(Ground_Sample a, Ground_Sample b, float part) {
	return { lerp(a.color, b.color, part), lerp(a.slope, b.slope, part), lerp(a.height, b.height, part), lerp(a.orm, b.orm, part) };
}

// Mean values of a material, with a neutral occlusion.
public float3 mean_orm(Frame_Constants *f, uint material) { return float3(1, f->materials[material].average_orm.yz); }

/*
Tiling is hidden by dividing the ground into irregular patches, each with a different offset of the texture. The patches are the contour bands of a
value noise, so only two can meet at any point, and a second sample is only required in a narrow transition.
*/
static const float PATCH_CELL  = 2;   // texture repeats per noise cell
static const float PATCH_BANDS = 6;   // contour bands over the range of the noise
static const float PATCH_BLEND = 0.2; // width of the transition, as a fraction of a band
static const int   NOISE_SIZE  = 128; // as in noise.slang
// Asphalt aggregate has no discernible features, and is not worth the cost.
static const uint  UNIFORM = 7u << ASPHALT_NEW;

Ground_Sample sample_offset(Material m, float2 uv, float2 dx, float2 dy, float2 offset, bool rough = true) {
	float4 color  = sample_texture_gradient(m.color,  Sampler.Sharp_Repeat, uv + offset, dx, dy);
	float2 normal = sample_texture_gradient(m.normal, Sampler.Sharp_Repeat, uv + offset, dx, dy).xy * 2 - 1;

	Ground_Sample s;
	s.color  = color.rgb / m.average;
	s.slope  = normal / max(sqrt(saturate(1 - dot(normal, normal))), 0.35) * float2(1, -1); // texture rows run downwards, while the normal map uses y up
	s.height = color.a;
	s.orm    = float3(1, m.average_orm.yz);
	if (rough && m.orm != 0xFFFFFFFF) {
		s.orm    = sample_texture_gradient(m.orm, Sampler.Sharp_Repeat, uv + offset, dx, dy).rgb;
		s.orm.x /= max(m.average_orm.x, 0.05);
	}
	return s;
}

// Without hiding the repetition, for materials with a regular structure. `at` is in meters.
public Ground_Sample sample_regular(Frame_Constants *f, uint material, float2 at, float2 dx, float2 dy) {
	Material m = f->materials[material];
	float scale = m.repeats / 19.1;
	return sample_offset(m, at * scale, dx * scale, dy * scale, 0);
}

// Low-discrepancy sequence, so that consecutive bands have very different offsets.
float2 band_offset(float band) { return frac(band * float2(0.7548777, 0.5698403)); }

/*
	origin: tile origin, in whole quads of 19 m
	at:     position in the tile, in the same quads
	dx, dy: its screen-space derivatives
*/
Ground_Sample sample_size(Frame_Constants *f, Material m, uint material, int2 origin, float2 at, float2 dx, float2 dy, float larger, bool rough) {
	float  repeats = m.repeats * exp2(-2 * larger);
	float2 uv      = frac(float2(origin) * repeats) + at * repeats;
	dx *= repeats;
	dy *= repeats;
	if ((UNIFORM >> material & 1) != 0) return sample_offset(m, uv, dx, dy, 0, rough);

	float  cells = repeats / PATCH_CELL;
	float2 p     = frac(float2(origin) * cells / NOISE_SIZE) + at * cells / NOISE_SIZE;
	float  bands = sample_volume(f->noise, Sampler.Linear_Repeat, float3(p, (material * 5 + larger + 0.5) / NOISE_SIZE), 0).x * PATCH_BANDS;
	float  band  = floor(bands);
	float  part  = saturate((bands - band - 0.5) / PATCH_BLEND + 0.5); // weight of the next band
	Ground_Sample s = sample_offset(m, uv, dx, dy, band_offset(part >= 1 ? band + 1 : band), rough);
	if (part > 0 && part < 1) {
		// Height-based blending, for a transition along the features of the material.
		Ground_Sample t = sample_offset(m, uv, dx, dy, band_offset(band + 1), rough);
		float a = (1 - part) * (0.05 + s.height * s.height), b = part * (0.05 + t.height * t.height);
		s = mix_samples(s, t, b / (a + b));
	}
	return s;
}

// Without `rough`, `orm` only contains the mean values.
public Ground_Sample sample_material(Frame_Constants *f, uint material, int2 origin, float2 at, float2 dx, float2 dy, bool rough = true) {
	Material m     = f->materials[material];
	float    pixel = min(length(dx), length(dy)) * m.repeats * 1024; // pixel footprint in texels
	float    seen  = saturate(2 - pixel * exp2(-2 * m.largest) / 24); // fades to the mean color beyond the largest scale
	Ground_Sample mean = { 1, 0, 0.5, float3(1, m.average_orm.yz) };
	if (seen == 0) return mean;
	float    size  = clamp(log2(max(pixel, 1)) / 2, 0, m.largest);
	float    small = floor(size);
	float    next  = smoothstep(0.6, 1, size - small);

	Ground_Sample s = sample_size(f, m, material, origin, at, dx, dy, small, rough);
	if (next > 0) {
		s = mix_samples(s, sample_size(f, m, material, origin, at, dx, dy, small + 1, rough), next);
	}
	return mix_samples(mean, s, seen);
}

float random(int3 at) {
	uint h = uint(at.x) * 0x8DA6B343u + uint(at.y) * 0xD8163841u + uint(at.z) * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h ^= h >> 12;
	return (h & 0xFFFFFF) / 16777216.0;
}

public struct Field {
	public float kind;    // random number from 0 to 1, constant per field
	public float shade;   // second random number
	public float edge;    // hedge coverage at the boundary
	public float visible; // 0 when fields are smaller than a pixel
	public float track;   // tractor track coverage
};

/*
Procedural farmland. Voronoi cells of about 600 m have a common field orientation, and contain rows of fields of varying size. `at` is in quads of
19 m, relative to the origin of `UNIT_PERIOD`.
*/
public Field field_at(int2 origin, float2 at, float2 bend, float pixel) {
	const int AREA = 32, PERIOD = 4096;
	Field field = { 0.5, 0.5, 0, saturate(2 - pixel / 2), 0 };
	if (field.visible == 0) return field;

	// Distance to the nearest cell center, and the difference to the second nearest.
	float2 p       = (at + bend) / AREA + float2(origin % AREA) / AREA;
	int2   cell    = int2(floor(p));
	int2   corner  = origin / AREA;
	float  nearest = 100, second = 100;
	int2   area    = 0;
	float2 from    = 0;
	for (int i = 0; i < 9; i++) {
		int2   c    = cell + int2(i % 3, i / 3) - 1;
		int2   id   = (c + corner) & (PERIOD / AREA - 1);
		float2 to   = p - (c + 0.15 + 0.7 * float2(random(int3(id, 1)), random(int3(id, 2))));
		float  away = length(to);
		if (away < nearest) { second = nearest; nearest = away; area = id; from = to; }
		else                { second = min(second, away); }
	}

	int   seed  = area.x * 128 + area.y;
	float angle = random(int3(seed, 3, 0)) * PI;
	float2 d    = float2(cos(angle), sin(angle));
	float2 q    = float2(dot(from, d), dot(from, float2(-d.y, d.x))) * AREA; // quads

	float height = 3 + 4 * random(int3(seed, 4, 0));
	float row    = floor(q.y / height);
	float width  = 5 + 9 * random(int3(seed, 5, int(row)));
	float x      = q.x / width + random(int3(seed, 6, int(row)));
	float column = floor(x);
	field.kind   = random(int3(seed, int(row), int(column) + 100));
	field.shade  = random(int3(seed, int(row), int(column) + 200));

	float2 inside = float2(x - column, q.y / height - row);
	float2 border = min(inside, 1 - inside) * float2(width, height);
	float  away   = min(min(border.x, border.y), (second - nearest) * AREA / 2);
	const float HEDGE = 0.13; // 2.5 m
	field.edge  = saturate((HEDGE - away) / max(pixel, 0.02) + 0.5) * saturate(HEDGE / max(pixel, 0.001));
	float track = abs(frac(q.y) - 0.5);
	field.track = saturate((0.03 - track) / max(pixel, 0.005) + 0.5) * saturate(0.03 / max(pixel, 0.001));
	return field;
}
