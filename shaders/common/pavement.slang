/*
Aprons and parking lots: polygons, tested per pixel. For each cell of a grid, the state at its center is precomputed. A pixel therefore only
counts the edges crossed on the segment from that center, each of which toggles the state.
*/
module pavement;

// Must match pavement.odin.
static const int GRID = 128;
static const int QUADS_PER_SQUARE = 2;

struct Apron_Border {
	float4 ends; // start and end, in m. The apron is on the left.
	uint   kind; // class: 2 bits, adjacent apron on the other side: 1, parking lot: 1, surface: 3
};

public struct Apron_Grid {
	Apron_Border *borders;
	uint         *lists; // 16 bits per edge
	uint          starts[GRID * GRID + 1];
	// State at the cell center. Number of polygons that contain it: 6 bits for asphalt, concrete and other surfaces each, slab heading in 256 steps: 8, the
	// other surface: 3, and whether there are parking lots nearby: 1.
	uint          middles[GRID * GRID];
};

public struct Apron_Here {
	public float asphalt, concrete, other; // coverage of the pixel
	public uint  surface;           // of `other`, as in terrain/roads.odin
	public bool  lots;              // parking lots are nearby
	public float angle;             // orientation of the concrete slabs, in radians
	public float size;              // m, approximate pixel footprint
	public float away;              // m to the nearest one, or 0 inside
	public float gap;               // the same without parking lots
};

public Apron_Here no_apron() { return { 0, 0, 0, 0, false, 0, 1, 1e3, 1e3 }; }

float side_of(float2 a, float2 b, float2 p) { return (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x); }

// As for roads: `at` is in quads, `axes` converts to meters, and the steps are the pixel footprint in meters.
public Apron_Here apron_at(Apron_Grid *grid, float2 at, float2x2 axes, float2 step_x, float2 step_y) {
	Apron_Here here = no_apron();
	int2 square = int2(floor(at / QUADS_PER_SQUARE));
	if (any(square < 0) || any(square >= GRID)) return here;
	uint index = square.y * GRID + square.x;
	uint first = grid->starts[index], end = grid->starts[index + 1], known = grid->middles[index];
	if (first == end && (known & 0x3FFFF) == 0) return here;

	// Relative to the cell center, for precision.
	float2 middle = mul(axes, (float2(square) + 0.5) * QUADS_PER_SQUARE);
	float2 p      = mul(axes, at) - middle;
	int3   count  = int3(known & 63, known >> 6 & 63, known >> 12 & 63);
	float  gap    = 1e6;
	here.surface  = known >> 26 & 7;
	here.lots     = (known >> 29 & 1) != 0;
	float3 away   = 1e6;  // m to the nearest visible edge
	float3 pixel  = 1;    // pixel footprint in that direction
	for (uint i = first; i < end; i++) {
		Apron_Border border = grid->borders[grid->lists[i / 2] >> (i % 2 * 16) & 0xFFFF];
		float2 a = border.ends.xy - middle, b = border.ends.zw - middle;
		int    k = int(border.kind & 3);
		// Whether the edge crosses the segment from the cell center, at 0, to p.
		bool left_a = p.x * a.y - p.y * a.x > 0, left_b = p.x * b.y - p.y * b.x > 0;
		if (left_a != left_b) {
			bool inside = side_of(a, b, p) > 0;
			if (inside != (side_of(a, b, 0) > 0)) count[k] += inside ? 1 : -1;
		}
		if ((border.kind & 4) != 0) continue;
		float2 along = b - a;
		float2 out_  = p - a - along * saturate(dot(p - a, along) / max(dot(along, along), 1e-6));
		float  d     = length(out_);
		if ((border.kind & 8) == 0) gap = min(gap, d);
		if (d >= away[k]) continue;
		if (k == 2) here.surface = border.kind >> 4 & 7;
		away[k]  = d;
		out_     = d > 1e-4 ? out_ / d : normalize(float2(along.y, -along.x));
		pixel[k] = max(abs(dot(out_, step_x)) + abs(dot(out_, step_y)), 0.02);
	}
	float3 cover  = saturate(0.5 + float3(count.x > 0 ? away.x : -away.x, count.y > 0 ? away.y : -away.y, count.z > 0 ? away.z : -away.z) / pixel);
	here.concrete = cover.y;
	here.asphalt  = min(cover.x, 1 - cover.y);
	here.other    = min(cover.z, 1 - here.asphalt - here.concrete);
	here.angle    = float(known >> 18 & 255) * (6.2831853 / 256);
	here.away     = any(count > 0) ? 0 : min(away.x, min(away.y, away.z));
	here.gap      = any(count > 0) ? 0 : gap;
	here.size     = max(length(step_x), length(step_y));
	return here;
}

/*
Concrete slabs with sealed joints, and brightness variation per slab. Returns the brightness relative to the mean.
*/
public float slabs(float2 p, float angle, float size) {
	const float SLAB = 7.5, GAP = 0.05; // m
	float seen = saturate(2 - size / 2);
	if (seen == 0) return 1;
	float2 along = float2(cos(angle), sin(angle));
	float2 at    = float2(dot(p, along), dot(p, float2(-along.y, along.x))) / SLAB;
	uint2  v     = uint2(int2(floor(at)) + 32768);
	uint   hash  = (v.x * 73856093u ^ v.y * 19349663u) * 2654435769u;
	float2 gap   = (0.5 - abs(frac(at) - 0.5)) * SLAB; // m to the nearest joint
	float2 dark  = saturate((GAP / 2 + size / 2 - gap) / size) * min(1, GAP / size);
	return lerp(1, (1 + (float(hash >> 24) / 255 - 0.5) * 0.14) * (1 - 0.55 * max(dark.x, dark.y)), seen);
}
