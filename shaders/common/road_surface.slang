/*
Roads, as a part of the terrain: every pixel finds out which ones it's on. They are arcs, so they are smooth from any distance, and there are
no meshes that have to fit the ground.

As in runway.slang, we calculate which part of a pixel each road covers. A road that is thinner than a pixel is then a faint line, and doesn't
flicker.
*/
module road_surface;

import frame;
import noise;

// These must match road_tiles.odin.
static const int   GRID  = 128;
static const float SIDES = 6;
static const float CORNER = 5; // m, the radius of those at junctions. Less than SIDES.
static const int   QUADS_PER_SQUARE = 2;

struct Road_Arc {
	float4 ends;      // from and to
	uint   kind;
	float  along;
	uint   bend_road; // 16 bits each
	uint   junctions; // the same

	property uint road { get { return bend_road >> 16; } }
};

public struct Road_Tile {
	Road_Arc  *arcs;
	uint      *lists; // 16 bits for each arc
	float4     to_meters;
	uint       parent_until;
	uint       starts[GRID * GRID + 1];
};

// As in terrain/roads.odin.
static const uint TRACK = 8;
public static const uint ASPHALT = 0, CONCRETE = 1, PAVING = 2, GRAVEL = 3, DIRT = 4;

Road_Arc arc_in_list(Road_Tile *tile, uint i) {
	return tile->arcs[tile->lists[i / 2] >> (i % 2 * 16) & 0xFFFF];
}

uint road_class(uint kind)   { return kind & 15; }
uint road_surface(uint kind) { return kind >> 4 & 7; }
uint road_lanes(uint kind)   { return max(kind >> 7 & 31, 1); }
float road_width(uint kind)  { return (kind >> 12 & 255) / 4.0; }

// Where a place is compared to an arc.
struct On_Road {
	float  across;   // m from the center line, positive to the right
	float2 outward;  // the direction in which that grows
	float  junction; // m to the closest one, along the road
	bool   beyond;   // after its end
};

/*
With `bend` = 0 it's a straight line, and close to that a circle can have a radius of thousands of kilometers, which is
too much for 32 bits. So everything here is multiplied by 4 * bend, and then nothing gets large.

	x, y:    along the straight line from a to b, and to the left of it
	circle:  bend * (x² - L * x + y²) * 4 - 2 * (1 - bend²) * L * y = 0
*/
On_Road on_arc(float2 p, Road_Arc arc) {
	float2 chord = arc.ends.zw - arc.ends.xy;
	float  size  = max(length(chord), 1e-3);
	float2 along = chord / size, left = float2(-along.y, along.x);
	float2 q     = float2(dot(p - arc.ends.xy, along), dot(p - arc.ends.xy, left));
	float  bend  = (int(arc.bend_road << 16) >> 16) / 32767.0, square = bend * bend;
	// The direction of the road at `a` is (c, -s), and at `b` it's (c, s).
	float  c = (1 - square) / (1 + square), s = 2 * bend / (1 + square);
	float  after = q.x * c - q.y * s, before = (size - q.x) * c - q.y * s;

	On_Road on;
	float2 out_;
	on.beyond = after < 0 || before < 0;
	if (on.beyond) {
		// The ends are round.
		out_      = after < 0 ? q : q - float2(size, 0);
		on.across = max(length(out_), 1e-4);
		out_     /= on.across;
	} else {
		out_ = float2(4 * bend * (q.x - size / 2), 4 * bend * q.y - (1 - square) * size);
		float away = length(out_);
		on.across  = (4 * bend * (dot(q, q) - size * q.x) - 2 * (1 - square) * size * q.y) / (away + (1 + square) * size);
		out_      /= away;
	}
	on.outward  = along * out_.x + left * out_.y;
	float t     = saturate(after / max(after + before, 1e-4));
	on.junction = min((arc.junctions & 0xFFFF) / 10.0 + t * size, (arc.junctions >> 16) / 10.0 + (1 - t) * size);
	return on;
}

// The road that a pixel shows, and how much of the pixel it is.
public struct Road_Here {
	public float cover;    // from 0 to 1
	public float sides;    // the same for the strip next to it
	public uint  kind;
	public float across;   // m from its center line, to the right
	public float size;     // how many meters the pixel covers in that direction
	public bool  beyond;   // the round part after its end
};

// Which part of a pixel is less than `half_width` from the center line, if it covers `size` there.
float covered(float across, float size, float half_width) {
	return saturate((min(across + size / 2, half_width) - max(across - size / 2, -half_width)) / size);
}

/*
	at, dx, dy: the place in the tile, in quads, and how much it changes to the next pixel
	change:     from 0 to 1, how much the terrain looks like the larger tile that this one is a part of
*/
public Road_Here road_at(Road_Tile *tile, float2 at, float2 dx, float2 dy, float change) {
	Road_Here here = { 0, 0, 0, 0, 1, false };
	int2 square = int2(floor(at / QUADS_PER_SQUARE));
	if (any(square < 0) || any(square >= GRID)) return here;
	uint first = tile->starts[square.y * GRID + square.x], end = tile->starts[square.y * GRID + square.x + 1];
	if (first == end) return here;

	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	float2   p = mul(axes, at), step_x = mul(axes, dx), step_y = mul(axes, dy);

	float  nearest = 1e6, junction_there = 0; // m to the edge of the road, negative on it. Of all roads together.
	float2 outward = 0;
	uint   i = first;
	if (min(length(step_x), length(step_y)) > 2) {
		// Far away nobody sees corners, so any arc will do.
		for (; i < end; i++) {
			Road_Arc  a      = arc_in_list(tile, i);
			On_Road   on     = on_arc(p, a);
			float     size   = abs(dot(on.outward, step_x)) + abs(dot(on.outward, step_y));
			float     cover  = covered(on.across, size, road_width(a.kind) / 2) * (road_class(a.kind) >= tile->parent_until ? 1 - change : 1);
			if (cover == 0 || cover < here.cover) continue;
			here.cover = cover;
			here.kind  = a.kind;
			here.size  = size;
		}
		return here;
	}
	while (i < end) {
		// The closest arc of this road.
		On_Road best;
		float   away = 1e6;
		uint    kind = 0, road = 0;
		for (uint j = i; i < end; i++) {
			Road_Arc arc = arc_in_list(tile, i);
			if (i > j && arc.road != road) break;
			road = arc.road;
			kind = arc.kind;
			On_Road on = on_arc(p, arc);
			if (abs(on.across) < away) { best = on; away = abs(on.across); }
		}

		float half_width = road_width(kind) / 2;
		float edge       = away - half_width;
		float size       = max(abs(dot(best.outward, step_x)) + abs(dot(best.outward, step_y)), 0.02);
		if (edge > max(SIDES, size / 2)) continue;

		float there = road_class(kind) >= tile->parent_until ? 1 - change : 1;
		float cover = covered(best.across, size, half_width) * there;
		// The last ones are the most important, so those are on top.
		if (cover > 0 && cover >= here.cover * 0.5 || edge < nearest && here.cover == 0) {
			here.kind   = kind;
			here.across = best.across;
			here.size   = size;
			here.beyond = best.beyond;
		}
		here.cover = 1 - (1 - here.cover) * (1 - cover);

		// The corners of a junction are round, for cars that turn. Not where two roads go on in the same direction.
		float both = min(nearest, edge);
		if (nearest < SIDES && size < 2) {
			float turn   = abs(outward.x * best.outward.y - outward.y * best.outward.x);
			float radius = CORNER * turn * saturate(2 - max(best.junction, junction_there) / 12);
			both = min(both, max(radius, both) - length(max(radius - float2(nearest, edge), 0)));
			here.cover = max(here.cover, saturate(0.5 - both / size) * there * saturate(2 - size));
		}
		if (edge < nearest) { outward = best.outward; junction_there = best.junction; }
		nearest    = both;
		here.sides = max(here.sides, smoothstep(1.6, 0.3, edge) * there * saturate(2 - size / 2) * (road_class(kind) == TRACK ? 0.3 : 1));
	}
	return here;
}

public struct Road_Look {
	public float3 color;
	public float  roughness; // see Surface in atmosphere.slang
	public uint   surface;
};

// `cover` gets less where something grows on the road. There is never snow on it, as people clear that. `patches` is ground_noise(1024).
public Road_Look road_look(Frame_Constants *f, inout Road_Here here, float patches, float3 relative) {
	float old   = saturate(0.55 + 0.5 * patches);
	float spots = ground_noise(f, relative, 16);
	Road_Look look;
	look.surface = road_surface(here.kind);
	switch (look.surface) {
	// New asphalt is black. The Sun bleaches it, and its stones appear.
	case ASPHALT:  look.color = lerp(float3(0.032, 0.032, 0.035), float3(0.088, 0.086, 0.081), old); look.roughness = 0.55; break;
	case CONCRETE: look.color = float3(0.2, 0.19, 0.175) * lerp(1.1, 0.85, old);                     look.roughness = 0.6;  break;
	case PAVING:   look.color = float3(0.13, 0.118, 0.106);                                          look.roughness = 0.6;  break;
	case GRAVEL:   look.color = float3(0.17, 0.152, 0.125);                                          look.roughness = 0.9;  break;
	default:       look.color = float3(0.14, 0.11, 0.073);                                           look.roughness = 0.95; break;
	}
	look.color *= 1 + spots * 0.08;

	// Up close: tires polish two stripes in each lane, and between them there is oil.
	float seen = here.beyond ? 0 : saturate(1.5 - here.size);
	if (seen > 0) {
		float half_width = road_width(here.kind) / 2;
		float lane  = 2 * half_width / road_lanes(here.kind);
		float x     = abs(frac((here.across + half_width) / lane) - 0.5) * lane; // from the middle of the lane
		float wheel = exp(-(x - 0.85) * (x - 0.85) * 7) * seen * saturate(0.6 + spots);
		float edge  = smoothstep(0.5, 0, half_width - abs(here.across)) * seen;
		if (look.surface <= PAVING) {
			look.color     *= 1 + 0.08 * wheel - 0.08 * exp(-x * x * 6) * seen;
			look.roughness -= 0.08 * wheel;
			look.color      = lerp(look.color, float3(0.13, 0.11, 0.08), edge * saturate(0.35 + 0.35 * spots)); // dust
		} else {
			// Cars never touch the middle, so grass grows there.
			look.color *= 1 + 0.12 * wheel;
			here.cover *= 1 - edge * saturate(0.5 + spots);
			if (road_class(here.kind) == TRACK) here.cover *= 1 - saturate(0.75 * exp(-x * x * 9) * (1 + spots)) * seen;
		}
	}
	return look;
}

// Trees leave some space. `at` is in quads.
public bool is_on_road(Road_Tile *tile, float2 at, float space) {
	int2 square = clamp(int2(floor(at / QUADS_PER_SQUARE)), 0, GRID - 1);
	uint first  = tile->starts[square.y * GRID + square.x], end = tile->starts[square.y * GRID + square.x + 1];
	float2 p    = mul(float2x2(tile->to_meters.xy, tile->to_meters.zw), at);
	for (uint i = first; i < end; i++) {
		Road_Arc arc = arc_in_list(tile, i);
		if (abs(on_arc(p, arc).across) < road_width(arc.kind) / 2 + space) return true;
	}
	return false;
}
