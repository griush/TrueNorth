/*
Roads, as a part of the terrain: every pixel finds out which ones it's on. They are arcs, so they are smooth from any distance, and there are
no meshes that have to fit the ground.

As in runway.slang, we calculate which part of a pixel each road covers. A road that is thinner than a pixel is then a faint line, and doesn't
flicker.
*/
module road_surface;

import frame;
import noise;
import atmosphere;
import ground_color;
import ground_material;
import pavement;

// These must match road_tiles.odin.
static const int   GRID  = 128;
static const float SIDES = 6;
static const float CORNER = 5; // m, the radius of those at junctions. Less than SIDES.
static const float TAXIWAY_CORNER = 15, SHOULDER = 5; // the same for planes. Next to wide taxiways there is more asphalt.
static const int   QUADS_PER_SQUARE = 2;

struct Road_Arc {
	float4 ends;      // from and to
	uint   kind;
	float  along;
	uint   bend_road; // 16 bits each
	uint   junctions; // the same. For taxiways it's where they end.

	property uint road { get { return bend_road >> 16; } }
};

public struct Road_Tile {
	Road_Arc  *arcs;
	uint      *lists; // 16 bits for each arc
	Apron_Grid *aprons; // or null
	float4     to_meters;
	uint       parent_until;
	uint       starts[GRID * GRID + 1];
};

// As in terrain/roads.odin.
static const uint TRACK = 8, TAXIWAY = 9;
static const uint ASPHALT = 0, CONCRETE = 1, PAVING = 2, GRAVEL = 3, DIRT = 4;

Road_Arc arc_in_list(Road_Tile *tile, uint i) {
	return tile->arcs[tile->lists[i / 2] >> (i % 2 * 16) & 0xFFFF];
}

uint road_class(uint kind)   { return kind & 15; }
uint road_surface(uint kind) { return kind >> 4 & 7; }
uint road_lanes(uint kind)   { return max(kind >> 7 & 31, 1); }
float road_width(uint kind)  { return (kind >> 12 & 255) / 4.0; }
float shoulder(uint kind)    { return road_class(kind) == TAXIWAY && road_width(kind) > 20 ? SHOULDER : 0; }

// How much of a road there is, while the terrain changes to a larger tile that may not have it. Those with any roads have all taxiways.
float road_there(Road_Tile *tile, uint kind, float change) {
	return road_class(kind) >= tile->parent_until && (road_class(kind) != TAXIWAY || tile->parent_until == 0) ? 1 - change : 1;
}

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
	public float edge;     // m to the edge, negative on the road. Only up close.
	public float taxiway;  // the same for the closest taxiway, and how wide that is
	public float taxiway_width;
};

Road_Here no_road() { return { 0, 0, 0, 0, 1, false, -1e3, 1e3, 0 }; }

// Which part of a pixel is less than `half_width` from the center line, if it covers `size` there.
float covered(float across, float size, float half_width) {
	return saturate((min(across + size / 2, half_width) - max(across - size / 2, -half_width)) / size);
}

struct Taxiway_Edge {
	float  edge;    // m to it
	float  round;   // the largest radius of corners here
	float2 outward;
};

// m to the edge of two together, if the corner between them is round.
float round_corner(Taxiway_Edge a, Taxiway_Edge b) {
	float radius = min(a.round, b.round) * abs(a.outward.x * b.outward.y - a.outward.y * b.outward.x);
	return max(radius, min(a.edge, b.edge)) - length(max(radius - float2(a.edge, b.edge), 0));
}

/*
	at, dx, dy: the place in the tile, in quads, and how much it changes to the next pixel
	change:     from 0 to 1, how much the terrain looks like the larger tile that this one is a part of
*/
public Road_Here road_at(Road_Tile *tile, float2 at, float2 dx, float2 dy, float change) {
	Road_Here here = no_road();
	int2 square = int2(floor(at / QUADS_PER_SQUARE));
	if (any(square < 0) || any(square >= GRID)) return here;
	uint first = tile->starts[square.y * GRID + square.x], end = tile->starts[square.y * GRID + square.x + 1];
	if (first == end) return here;

	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	float2   p = mul(axes, at), step_x = mul(axes, dx), step_y = mul(axes, dy);

	float  nearest = 1e6, junction_there = 0; // m to the edge of the road, negative on it. Of all roads together.
	float2 outward = 0;
	uint   i = first;
	Taxiway_Edge first_taxiway = { 1e3, 0, 0 }, second_taxiway = { 1e3, 0, 0 }; // the closest two
	if (min(length(step_x), length(step_y)) > 2) {
		// Far away nobody sees corners, so any arc will do.
		for (; i < end; i++) {
			Road_Arc  a      = arc_in_list(tile, i);
			On_Road   on     = on_arc(p, a);
			float     size   = abs(dot(on.outward, step_x)) + abs(dot(on.outward, step_y));
			float     cover  = covered(on.across, size, road_width(a.kind) / 2 + shoulder(a.kind)) * road_there(tile, a.kind, change);
			if (road_class(a.kind) == TAXIWAY) {
				float edge = abs(on.across) - road_width(a.kind) / 2 - shoulder(a.kind);
				if (edge < here.taxiway) { here.taxiway = edge; here.taxiway_width = road_width(a.kind); }
			}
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

		bool  taxiway    = road_class(kind) == TAXIWAY;
		float sides      = taxiway ? TAXIWAY_CORNER : SIDES, corner = taxiway ? TAXIWAY_CORNER : CORNER;
		float half_width = road_width(kind) / 2 + shoulder(kind);
		float edge       = away - half_width;
		float size       = max(abs(dot(best.outward, step_x)) + abs(dot(best.outward, step_y)), 0.02);
		if (taxiway && edge < here.taxiway) { here.taxiway = edge; here.taxiway_width = road_width(kind); }
		if (edge > max(sides, size / 2)) continue;

		float there = road_there(tile, kind, change);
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
		if (taxiway) {
			// Every pair on its own, or the edges would have steps where three of them meet. One that ends here has no corner on the other side.
			if (size < 2) {
				Taxiway_Edge this_one = { edge, corner * smoothstep(0.3, 0.85, best.junction / half_width), best.outward };
				both = min(both, min(round_corner(first_taxiway, this_one), round_corner(second_taxiway, this_one)));
				if (edge < first_taxiway.edge) { second_taxiway = first_taxiway; first_taxiway = this_one; } else if (edge < second_taxiway.edge) { second_taxiway = this_one; }
				here.cover = max(here.cover, saturate(0.5 - both / size) * there * saturate(2 - size));
			}
		} else if (nearest < sides && size < 2) {
			float turn   = abs(outward.x * best.outward.y - outward.y * best.outward.x);
			float radius = corner * turn * saturate(2 - max(best.junction, junction_there) / (2.4 * corner));
			both = min(both, max(radius, both) - length(max(radius - float2(nearest, edge), 0)));
			here.cover = max(here.cover, saturate(0.5 - both / size) * there * saturate(2 - size));
		}
		if (edge < nearest) { outward = best.outward; junction_there = best.junction; }
		nearest    = both;
		here.sides = max(here.sides, smoothstep(1.6, 0.3, edge) * there * saturate(2 - size / 2) * (road_class(kind) == TRACK ? 0.3 : 1));
	}
	here.edge = nearest;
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

	if (road_class(here.kind) == TAXIWAY) {
		// Most planes follow the line in the middle, and leave oil and rubber there. Nobody rolls on the shoulders, so they get old.
		float close = saturate(1.5 - here.size / 2);
		look.color *= 1 - 0.1 * exp(-here.across * here.across / 9) * close;
		float side = shoulder(here.kind);
		if (side > 0) look.color = lerp(look.color, look.color * float3(1.32, 1.27, 1.17), smoothstep(-0.15 - here.size, 0.15 + here.size, here.edge + side) * close);
		return look;
	}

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

// Everything that is paved in a pixel.
public struct Paved_Here {
	public Road_Here  road;
	public Apron_Here apron;  // with what is between it and taxiways
	public float2     meters; // where we are, on the map of the tile
};

// As `road_at`, together with aprons.
public Paved_Here paved_at(Road_Tile *tile, float2 at, float2 dx, float2 dy, float change) {
	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	Paved_Here here;
	here.meters = mul(axes, at);
	here.apron  = no_apron();
	if (tile->aprons != nullptr) here.apron = apron_at(tile->aprons, at, axes, mul(axes, dx), mul(axes, dy));

	// Taxiways go through aprons, but their pavement is that of the apron. So there is nothing to look for in the middle of one.
	here.road = no_road();
	if (here.apron.asphalt + here.apron.concrete < 1) here.road = road_at(tile, at, dx, dy, change);
	if (here.apron.away > 0 && here.apron.away < 1e3) {
		// Maps have the places where planes park and the middle of taxiways, but planes also roll on what is in between.
		float filled = saturate(0.5 + (here.road.taxiway_width * 1.5 - max(here.road.taxiway, 0) - here.apron.away) / (2 * here.apron.size));
		if (filled > 0.5) here.road.edge = -1e3; // no shoulder
		here.apron.asphalt += filled * (1 - here.road.cover) * (1 - here.apron.asphalt - here.apron.concrete);
	}
	float there = tile->parent_until == 0 ? 1 - change : 1;
	here.apron.asphalt  *= there;
	here.apron.concrete *= there;
	return here;
}

/*
Puts roads, taxiways and aprons on top of the ground. Water below them disappears. `town` is how much of a town is here, for sidewalks, and `up`
which way the ground faces.
*/
public void add_roads(Frame_Constants *f, Paved_Here here, float3 up, Ground_Place on, inout Surface surface, inout float water, float town) {
	Road_Here  road  = here.road;
	Apron_Here apron = here.apron;
	const uint MATERIALS[5] = { ASPHALTS, ASPHALTS, ASPHALTS, STONES, SOIL };
	float close = smoothstep(200, 100, length(on.relative)); // enough to see its stones
	if (road.cover > 0 || road.sides > 0) {
		Road_Look look = road_look(f, road, on.patches, on.relative);

		// Next to it: a sidewalk in towns, and gravel elsewhere.
		surface.color = lerp(surface.color, lerp(float3(0.13, 0.115, 0.085), float3(0.17, 0.165, 0.155), town), road.sides * 0.6);

		float3 color = look.color, normal = up;
		if (close > 0) {
			Ground_Sample s = sample_material(f, MATERIALS[look.surface], on.origin, on.at, on.dx, on.dy);
			color *= lerp(1, s.color, close);
			normal = normalize(normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * close * 0.7);
		}
		surface.color     = lerp(surface.color, color, road.cover);
		surface.normal    = normalize(lerp(surface.normal, normal, road.cover));
		surface.roughness = look.roughness;
		surface.shine     = road.cover;
		water *= 1 - road.cover;
	}

	float cover = apron.asphalt + apron.concrete;
	if (cover == 0) return;
	float  old   = saturate(0.55 + 0.5 * on.patches), spots = ground_noise(f, on.relative, 16);
	float3 color = lerp(float3(0.032, 0.032, 0.035), float3(0.088, 0.086, 0.081), old) * apron.asphalt;
	if (apron.concrete > 0) color += float3(0.2, 0.19, 0.175) * lerp(1.1, 0.85, old) * slabs(here.meters, apron.angle, apron.size) * apron.concrete;
	color *= (1 + spots * 0.08) / cover;
	float3 normal = up;
	if (close > 0) {
		Ground_Sample s = sample_material(f, ASPHALTS, on.origin, on.at, on.dx, on.dy);
		color *= lerp(1, s.color, close);
		normal = normalize(normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * close * 0.5);
	}
	surface.color     = lerp(surface.color, color, cover);
	surface.normal    = normalize(lerp(surface.normal, normal, cover));
	surface.roughness = lerp(surface.roughness, 0.6, cover);
	surface.shine     = max(surface.shine, cover);
	water *= 1 - cover;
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
