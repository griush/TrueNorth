module ground_material;

import frame;
import bindless;
import numbers;

/*
What the ground is made of, up close. See tools/terrain/materials.odin.

A texture of 2 m that repeats looks like a floor of tiles from a plane, and further away it's only its average color. So we never look at it
from far: when its pixels would get smaller than those of the screen, we use a version that is 4 times as large, and then 16 times...
Stones become rocks, and there is always detail of the size that you can see. Most materials look alike at every scale, as nature does.
*/

// As in materials.odin.
public static const uint GRASSES = 0, SHRUBS = 1, ROCKS = 2, SOIL = 3, STONES = 4, SAND = 5, SNOWY = 6, ASPHALTS = 7;
public static const uint ASPHALT_NEW = 8; // and then worn and old, see asphalt.slang

public struct Ground_Sample {
	public float3 color;  // compared to its average: 1 is the same
	public float2 slope;  // of its bumps, along both directions of the texture
	public float  height; // 0 to 1
};

/*
	origin: where the tile starts, a whole number of quads of 19 m
	at:     place in the tile, in the same quads
	dx, dy: how much that changes to the next pixel
*/
Ground_Sample sample_size(Frame_Constants *f, Material m, int2 origin, float2 at, float2 dx, float2 dy, float larger) {
	const float PIXELS = 1024;
	float  repeats = m.repeats * exp2(-2 * larger);
	float2 uv      = frac(float2(origin) * repeats) + at * repeats;
	float4 color   = sample_texture_gradient(m.color,  Sampler.Sharp_Repeat, uv, dx * repeats, dy * repeats);
	float2 normal  = sample_texture_gradient(m.normal, Sampler.Sharp_Repeat, uv, dx * repeats, dy * repeats).xy * 2 - 1;

	Ground_Sample s;
	s.color  = color.rgb / m.average;
	s.slope  = normal / max(sqrt(saturate(1 - dot(normal, normal))), 0.35) * float2(1, -1); // rows go down, and the normal map counts up
	s.height = color.a;
	return s;
}

public Ground_Sample sample_material(Frame_Constants *f, uint material, int2 origin, float2 at, float2 dx, float2 dy) {
	Material m     = f->materials[material];
	float    pixel = min(length(dx), length(dy)) * m.repeats * 1024; // of the texture, for one of the screen
	float    seen  = saturate(2 - pixel * exp2(-2 * m.largest) / 24); // even the largest size is only its average color from very far away
	if (seen == 0) return { 1, 0, 0.5 };
	float    size  = clamp(log2(max(pixel, 1)) / 2, 0, m.largest);
	float    small = floor(size);
	float    next  = smoothstep(0.6, 1, size - small);

	Ground_Sample s = sample_size(f, m, origin, at, dx, dy, small);
	if (next > 0) {
		Ground_Sample l = sample_size(f, m, origin, at, dx, dy, small + 1);
		s.color  = lerp(s.color,  l.color,  next);
		s.slope  = lerp(s.slope,  l.slope,  next);
		s.height = lerp(s.height, l.height, next);
	}
	s.color   = lerp(1, s.color, seen);
	s.slope  *= seen;
	s.height  = lerp(0.5, s.height, seen);
	return s;
}

float random(int3 at) {
	uint h = uint(at.x) * 0x8DA6B343u + uint(at.y) * 0xD8163841u + uint(at.z) * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h ^= h >> 12;
	return (h & 0xFFFFFF) / 16777216.0;
}

public struct Field {
	public float kind;    // a random number from 0 to 1, the same in the whole field
	public float shade;   // another
	public float edge;    // how much of this pixel is the hedge around it
	public float visible; // 0 when fields are smaller than a pixel
	public float track;   // how much is a track of the tractor
};

/*
Farmland, as nobody has a map of all fields. Around random points there are areas of about 600 m where all fields go in the same direction, and
each of those has rows of fields of different sizes. `at` is in quads of 19 m, from the start of `UNIT_PERIOD`.
*/
public Field field_at(int2 origin, float2 at, float2 bend, float pixel) {
	const int AREA = 32, PERIOD = 4096;
	Field field = { 0.5, 0.5, 0, saturate(2 - pixel / 2), 0 };
	if (field.visible == 0) return field;

	// The nearest point, and how much further the second one is.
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
