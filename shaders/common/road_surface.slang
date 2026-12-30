/*
Roads are evaluated per pixel on the terrain, as arcs. They are smooth at any distance, and don't require meshes that conform to the terrain.

As in runway.slang, the pixel coverage of each road is computed analytically, so that roads narrower than a pixel fade instead of flickering.
*/
module road_surface;

import frame;
import noise;
import atmosphere;
import ground_color;
import ground_material;
import pavement;
import arcs;
import asphalt;
import markings;
import paint;

// Must match road_tiles.odin.
static const int   GRID  = 128;
static const float SIDES = 6;
static const float CORNER = 5; // m, curb radius at junctions. Less than SIDES.
static const float TAXIWAY_CORNER = 15, SHOULDER = 5; // the same for taxiways, which have wide shoulders
static const int   QUADS_PER_SQUARE = 2;

struct Road_Arc {
	float4 ends;      // start and end
	uint   kind;
	float  along;
	uint   bend_road; // 16 bits each
	uint   junctions; // 16 bits each. For taxiways, their ends.

	property uint road { get { return bend_road >> 16; } }
};

public struct Road_Tile {
	Road_Arc  *arcs;
	uint      *lists; // 16 bits per arc
	Apron_Grid *aprons; // or null
	Markings_Grid *markings; // or null
	float4     to_meters;
	uint       parent_until;
	uint       starts[GRID * GRID + 1];
};

// As in terrain/roads.odin.
static const uint TRUNK = 1, SERVICE = 7, TRACK = 8, TAXIWAY = 9;
static const uint ONE_WAY = 1 << 20, BACKWARDS = 1 << 21, LIT = 1 << 24, BRIDGE = 1 << 25; // flags in `kind`
static const uint ASPHALT = 0, CONCRETE = 1, PAVING = 2, GRAVEL = 3, DIRT = 4, GRASS = 5, CLAY = 6, COURT = 7;

Road_Arc arc_in_list(Road_Tile *tile, uint i) {
	return tile->arcs[tile->lists[i / 2] >> (i % 2 * 16) & 0xFFFF];
}

uint road_class(uint kind)   { return kind & 15; }
uint road_surface(uint kind) { return kind >> 4 & 7; }
uint road_lanes(uint kind)   { return max(kind >> 7 & 31, 1); }
float road_width(uint kind)  { return (kind >> 12 & 255) / 4.0; }
uint road_condition(uint kind) { return kind >> 28 & 7; }
bool road_is(uint kind, uint flag) { return (kind & flag) != 0; }
float shoulder(uint kind)    { return road_class(kind) == TAXIWAY && road_width(kind) > 20 ? SHOULDER : 0; }

// Visibility of a road during the transition to a coarser tile that may not contain it. Tiles with roads always contain all taxiways.
float road_there(Road_Tile *tile, uint kind, float change) {
	return road_class(kind) >= tile->parent_until && (road_class(kind) != TAXIWAY || tile->parent_until == 0) ? 1 - change : 1;
}

On_Road on_road(float2 p, Road_Arc arc) { return on_arc(p, arc.ends, (int(arc.bend_road << 16) >> 16) / 32767.0); }

// m to the nearest junction, along the road.
float to_junction(On_Road on, Road_Arc arc) {
	return min((arc.junctions & 0xFFFF) / 10.0 + on.part * on.chord, (arc.junctions >> 16) / 10.0 + (1 - on.part) * on.chord);
}

// The visible road at a pixel, with its coverage.
public struct Road_Here {
	public float cover;    // from 0 to 1
	public float sides;    // coverage of the adjacent strip
	public uint  kind;
	public float across;   // m from the centerline, positive to the right
	public float size;     // m, pixel footprint across the road
	public bool  beyond;   // in the round cap past its end
	public float edge;     // m, signed distance to the edge, negative on the road. Only up close.
	public float taxiway;  // the same for the nearest taxiway, and its width
	public float taxiway_width;
	// For markings and wear, only up close.
	public float along;      // m, arc length, continuous across tiles
	public float along_size; // m, pixel footprint along the road
	public float junction;   // m to the nearest junction
	public float curve;      // 1/m, curvature
	public float joined;     // coverage of other roads at the same level
	public float crossed;    // the same for roads of the same class, by the sine of the angle between them
};

Road_Here no_road() { return { 0, 0, 0, 0, 1, false, -1e3, 1e3, 0, 0, 1, 1e3, 0, 0, 0 }; }

// Coverage of a band of `half_width` around the centerline, for a pixel footprint of `size`.
float covered(float across, float size, float half_width) {
	return saturate((min(across + size / 2, half_width) - max(across - size / 2, -half_width)) / size);
}

struct Taxiway_Edge {
	float  edge;    // m, signed distance
	float  round;   // maximum curb radius
	float2 outward;
};

// Smooth union of two signed distances, with a circular fillet.
float round_corner(Taxiway_Edge a, Taxiway_Edge b) {
	float radius = min(a.round, b.round) * abs(a.outward.x * b.outward.y - a.outward.y * b.outward.x);
	return max(radius, min(a.edge, b.edge)) - length(max(radius - float2(a.edge, b.edge), 0));
}

/*
	at, dx, dy: position in the tile, in quads, and its screen-space derivatives
	change:     geomorphing factor towards the parent tile, 0 to 1
*/
public Road_Here road_at(Road_Tile *tile, float2 at, float2 dx, float2 dy, float change) {
	Road_Here here = no_road();
	int2 square = int2(floor(at / QUADS_PER_SQUARE));
	if (any(square < 0) || any(square >= GRID)) return here;
	uint first = tile->starts[square.y * GRID + square.x], end = tile->starts[square.y * GRID + square.x + 1];
	if (first == end) return here;

	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	float2   p = mul(axes, at), step_x = mul(axes, dx), step_y = mul(axes, dy);

	float  nearest = 1e6, junction_there = 0; // m, signed distance to the union of all roads
	float2 outward = 0, top_outward = 0; // of the nearest road, and of the visible one
	uint   top_arc = 0;
	uint   i = first;
	Taxiway_Edge first_taxiway = { 1e3, 0, 0 }, second_taxiway = { 1e3, 0, 0 }; // the two nearest
	if (min(length(step_x), length(step_y)) > 2) {
		// At a distance, corners are not visible, so any arc is sufficient.
		for (; i < end; i++) {
			Road_Arc  a      = arc_in_list(tile, i);
			On_Road   on     = on_road(p, a);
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
		// The nearest arc of this road.
		On_Road best;
		float   away = 1e6, junction = 0;
		uint    nearest_arc = i;
		uint    kind = 0, road = 0;
		for (uint j = i; i < end; i++) {
			Road_Arc arc = arc_in_list(tile, i);
			if (i > j && arc.road != road) break;
			road = arc.road;
			kind = arc.kind;
			On_Road on = on_road(p, arc);
			if (abs(on.across) < away) { best = on; away = abs(on.across); junction = to_junction(on, arc); nearest_arc = i; }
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
		// Sorted by ascending priority, so later ones are on top.
		// The round cap at the end of a road doesn't replace the road that continues there.
		bool capped = best.beyond && here.cover > 0.5 && !here.beyond;
		bool top    = cover > 0 && cover >= here.cover * 0.5 && !capped || edge < nearest && here.cover == 0;
		bool joins  = !best.beyond && !here.beyond && min(cover, here.cover) > 0 && road_is(kind, BRIDGE) == road_is(here.kind, BRIDGE);
		float other = joins ? (top ? here.cover : cover) : 0;
		float cross = abs(top_outward.x * best.outward.y - top_outward.y * best.outward.x) * (road_class(kind) == road_class(here.kind) ? 1 : 0);
		here.joined  = joins ? max(here.joined, other) : top ? 0 : here.joined;
		here.crossed = joins ? max(here.crossed, other * cross) : top ? 0 : here.crossed;
		if (top) {
			here.kind       = kind;
			here.across     = best.across;
			here.size       = size;
			here.beyond     = best.beyond;
			top_outward     = best.outward;
			top_arc         = nearest_arc;
		}
		here.cover = 1 - (1 - here.cover) * (1 - cover);

		// Rounded junction corners, except between roads that continue in the same direction.
		float both = min(nearest, edge);
		if (taxiway) {
			// Evaluated per pair, to avoid discontinuities where three roads meet. A road that ends at the junction only has corners on one side.
			if (size < 2) {
				Taxiway_Edge this_one = { edge, corner * smoothstep(0.3, 0.85, junction / half_width), best.outward };
				both = min(both, min(round_corner(first_taxiway, this_one), round_corner(second_taxiway, this_one)));
				if (edge < first_taxiway.edge) { second_taxiway = first_taxiway; first_taxiway = this_one; } else if (edge < second_taxiway.edge) { second_taxiway = this_one; }
				here.cover = max(here.cover, saturate(0.5 - both / size) * there * saturate(2 - size));
			}
		} else if (nearest < sides && size < 2) {
			float turn   = abs(outward.x * best.outward.y - outward.y * best.outward.x);
			float radius = corner * turn * saturate(2 - max(junction, junction_there) / (2.4 * corner));
			both = min(both, max(radius, both) - length(max(radius - float2(nearest, edge), 0)));
			here.cover = max(here.cover, saturate(0.5 - both / size) * there * saturate(2 - size));
		}
		if (edge < nearest) { outward = best.outward; junction_there = junction; }
		nearest    = both;
		here.sides = max(here.sides, smoothstep(1.6, 0.3, edge) * there * saturate(2 - size / 2) * (road_class(kind) == TRACK ? 0.3 : 1));
	}
	here.edge = nearest;
	if (here.cover > 0 && here.size < 2 && road_class(here.kind) != TAXIWAY) {
		Road_Arc arc  = arc_in_list(tile, top_arc);
		On_Road  on   = on_road(p, arc);
		float    bend = abs(int(arc.bend_road << 16) >> 16) / 32767.0;
		here.junction   = to_junction(on, arc);
		here.curve      = 4 * bend / ((1 + bend * bend) * on.chord);
		here.along      = arc.along + on.part * on.chord * (1 + bend * bend) * (1 - bend * bend * (1 / 3.0 - bend * bend / 5)); // series of atan(bend) / bend
		here.along_size = max(abs(on.outward.y * step_x.x - on.outward.x * step_x.y) + abs(on.outward.y * step_y.x - on.outward.x * step_y.y), 0.02);
	}
	return here;
}

/*
Asphalt age, from 0 to 1, see asphalt.slang. The main roads and urban streets are resurfaced regularly, and rural roads rarely. A tagged condition takes
precedence. Within a road, the age varies slightly.
*/
static const float AGE_BY_CLASS[9]     = { 0.12, 0.18, 0.28, 0.5, 0.6, 0.8, 0.32, 0.7, 0.95 }; // motorway, trunk, primary, secondary, tertiary, local, residential, service, track
static const float AGE_BY_CONDITION[5] = { 0, 0.1, 0.4, 0.65, 0.95 }; // unknown, excellent, good, intermediate, bad

float road_age(uint kind, float patches) {
	if (road_class(kind) == TAXIWAY) return asphalt_age(patches);
	uint condition = road_condition(kind);
	return saturate((condition > 0 ? AGE_BY_CONDITION[min(condition, 4)] : AGE_BY_CLASS[road_class(kind)]) + 0.12 * patches);
}

/*
Lanes and markings per class, from the Spanish standard 8.2-IC, which is similar to the rest of Europe. The dash lengths depend on the speed limit.
Markings are omitted for a width of 0.
*/
struct Road_Paint {
	float  lane;   // m, standard lane width. The remainder is shoulder.
	float  edge;   // m, width of the edge lines
	float  line;   // m, width of the lane lines and the centerline
	float2 dash;   // m, length and period
};
static const Road_Paint ROAD_PAINT[9] = {
	{ 3.6,  0.2,  0.1, { 5,   17 } },   // motorway
	{ 3.5,  0.15, 0.1, { 5,   17 } },   // trunk
	{ 3.5,  0.15, 0.1, { 3.5, 12.5 } }, // primary
	{ 3.25, 0.1,  0.1, { 3.5, 12.5 } }, // secondary
	{ 3,    0.1,  0.1, { 2,   7.5 } },  // tertiary
	{ 2.6,  0,    0,   { 2,   7.5 } },  // local
	{ 2.8,  0,    0,   { 2,   7.5 } },  // residential
	{ 3.5,  0,    0,   { 2,   7.5 } },  // service
	{ 2.8,  0,    0,   { 2,   7.5 } },  // track
};
static const float LEFT_SHOULDER   = 0.3;       // fraction of the total shoulder width, on one-way roads
static const float NO_OVERTAKING_CURVE = 1.0 / 200; // 1/m. The centerline is solid in tighter curves, and before junctions.
static const float NO_OVERTAKING_BEFORE = 30;   // m

// Lane geometry at a pixel, in the direction of travel.
struct Lane_Here {
	float x;     // m from the left edge of the leftmost lane
	float width; // m, lane width
	uint  count;
	Road_Paint paint;
};

Lane_Here lane_at(Road_Here here) {
	Lane_Here lane;
	Road_Paint paint = ROAD_PAINT[min(road_class(here.kind), 8)];
	lane.paint    = paint;
	bool  one_way = road_is(here.kind, ONE_WAY);
	float width   = road_width(here.kind);
	lane.count = road_lanes(here.kind);
	lane.width = min(paint.lane, (width - (paint.edge > 0 ? 2 * paint.edge + 0.4 : 0)) / lane.count);
	float across = road_is(here.kind, BACKWARDS) ? -here.across : here.across;
	lane.x = across + width / 2 - (width - lane.width * lane.count) * (one_way ? LEFT_SHOULDER : 0.5);
	return lane;
}

// Coverage of white paint.
float road_paint(Road_Here here, Lane_Here lane) {
	Road_Paint paint = lane.paint;
	float seen = saturate(2 - here.size); // not visible beyond this
	if (paint.line == 0 || here.beyond || seen == 0) return 0;

	// Edge lines are dashed where another road joins. Lit roads below the trunk class are mostly urban, with curbs instead.
	float size  = here.size, whole = lane.width * lane.count;
	float edges = between(lane.x, size, -paint.edge, 0) + between(lane.x, size, whole, whole + paint.edge);
	edges *= lerp(1, stripes(here.along, here.along_size, 1, 2), here.joined) * (road_is(here.kind, LIT) && road_class(here.kind) > TRUNK ? 0 : 1);

	// The nearest line between two lanes.
	float line = 0;
	int   next = int(round(lane.x / lane.width));
	if (next > 0 && next < int(lane.count)) {
		float x      = lane.x - next * lane.width;
		float dashes = stripes(here.along, here.along_size, paint.dash.x, paint.dash.y);
		bool  center = !road_is(here.kind, ONE_WAY) && next == int(lane.count + 1) / 2;
		if (center && lane.count >= 4) {
			line = between(abs(x), size, paint.line / 2, paint.line * 1.5);
		} else {
			bool solid = center && (here.curve > NO_OVERTAKING_CURVE || here.junction < NO_OVERTAKING_BEFORE);
			line = between(x, size, -paint.line / 2, paint.line / 2) * (solid ? 1 : dashes);
		}
	}
	return saturate(edges + line) * seen * (1 - saturate(here.crossed * 2));
}

/*
Repairs of old asphalt: rectangular patches of newer asphalt, and cracks sealed with bitumen. x is the coverage of patches, and y that of bitumen. Both
are placed per cell of a grid along each lane.
*/
float2 road_repairs(Road_Here here, Lane_Here lane, float age) {
	const float CELL = 14, SEAL = 0.03; // m, length of a cell, and half the width of a sealed crack
	float amount = smoothstep(0.45, 0.95, age) * saturate(2 - 2 * here.size) * (here.beyond ? 0 : 1);
	if (amount == 0) return 0;
	int   row  = int(floor(lane.x / lane.width));
	float cell = floor(here.along / CELL);
	int3  id   = int3(int(cell), row, int(here.kind & 0xFFFFF));
	float a    = random(id), b = random(id + int3(0, 0, 7919)), c = random(id + int3(0, 0, 15838));
	float2 at   = float2(lane.x - row * lane.width, here.along - cell * CELL);
	float2 size = float2(here.size, here.along_size);

	float2 repairs = 0;
	if (a < amount * 0.35) {
		float2 low = float2(0.1 + b * 0.8, 0.5 + c * 4), high = low + float2(0.7 + c * (lane.width - 1.8), 1.5 + b * 7);
		repairs.x  = box(at, size, low, high);
		repairs.y  = (box(at, size, low - 0.04, high + 0.04) - repairs.x) * 0.7;
	}
	// One crack along each lane, interrupted, and one across per cell.
	float wander = 0.18 * sin(here.along * 0.7) + 0.08 * sin(here.along * 1.9 + 2) + 0.03 * sin(here.along * 6.1);
	float jagged = 0.25 * sin(lane.x * 1.3 + a * 6) + 0.06 * sin(lane.x * 5.3 + b * 6);
	float cracks = between(at.x - lane.width * 0.5 - wander, size.x, -SEAL, SEAL) * (b < amount * 0.6 ? 1 : 0)
	             + between(at.y - CELL * (0.3 + 0.4 * c) - jagged, size.y, -SEAL, SEAL) * (c < amount * 0.7 ? 1 : 0);
	repairs.y = saturate(max(repairs.y, cracks * (1 - repairs.x)));
	return repairs;
}

public struct Road_Look {
	public float3 color;
	public float  roughness; // see Surface in atmosphere.slang
	public uint   surface;
	public float  paint;     // coverage
	public float3 paint_color;
};

public static const float PAINT_ROUGHNESS = 0.6; // of traffic paint

// Color and roughness.
float4 pavement_color(uint surface, float age) {
	switch (surface) {
	case ASPHALT:  return float4(asphalt_color(age), ASPHALT_ROUGHNESS);
	case CONCRETE: return float4(float3(0.2, 0.19, 0.175) * lerp(1.1, 0.85, age), 0.85);
	case PAVING:   return float4(0.13, 0.118, 0.106, 0.8);
	case GRAVEL:   return float4(0.17, 0.152, 0.125, 0.9);
	case GRASS:    return float4(0.045, 0.074, 0.022, 0.95);
	case CLAY:     return float4(0.24, 0.095, 0.05, 0.9);
	case COURT:    return float4(0.06, 0.12, 0.13, 0.7);
	default:       return float4(0.14, 0.11, 0.073, 0.95);
	}
}

// Vegetation reduces `cover`. Roads are assumed to be cleared of snow. `patches` is ground_noise(1024).
public Road_Look road_look(Frame_Constants *f, inout Road_Here here, float patches, float3 relative) {
	float old   = road_age(here.kind, patches);
	float spots = ground_noise(f, relative, 16);
	Road_Look look;
	look.surface     = road_surface(here.kind);
	look.paint       = 0;
	look.paint_color = 0;
	float4 base    = pavement_color(look.surface, old);
	look.color     = base.rgb;
	look.roughness = base.a;
	look.color *= 1 + spots * 0.08;

	if (road_class(here.kind) == TAXIWAY) {
		// Oil and rubber deposits along the centerline. Shoulders have no traffic, and are aged more.
		float close = saturate(1.5 - here.size / 2);
		look.color *= 1 - 0.1 * exp(-here.across * here.across / 9) * close;
		float side = shoulder(here.kind);
		if (side > 0) look.color = lerp(look.color, look.color * float3(1.32, 1.27, 1.17), smoothstep(-0.15 - here.size, 0.15 + here.size, here.edge + side) * close);
		// Double yellow edge lines between pavement and shoulder. Omitted at small airports.
		if (side > 0 && here.size < 1) {
			float from  = here.edge + side, size = max(here.size, 0.01);
			float lines = between(from, size, -0.6, -0.45) + between(from, size, -0.3, -0.15);
			look.color  = lerp(look.color, float3(0.62, 0.36, 0.025), saturate(lines) * saturate(2 - 2 * here.size));
		}
		return look;
	}

	// Close range: polished wheel tracks in each lane, with oil deposits in between.
	float seen = here.beyond ? 0 : saturate(1.5 - here.size);
	Lane_Here lane = lane_at(here);
	if (seen > 0) {
		float half_width = road_width(here.kind) / 2;
		float middle = clamp(floor(lane.x / lane.width), 0, lane.count - 1) + 0.5;
		float x     = abs(lane.x - middle * lane.width); // from the lane center
		float wheel = exp(-(x - 0.85) * (x - 0.85) * 7) * seen * saturate(0.6 + spots);
		float edge  = smoothstep(0.5, 0, half_width - abs(here.across)) * seen;
		if (look.surface <= PAVING) {
			look.color     *= 1 + 0.08 * wheel - 0.08 * exp(-x * x * 6) * seen;
			look.roughness -= 0.08 * wheel;
			look.color      = lerp(look.color, float3(0.13, 0.11, 0.08), edge * saturate(0.35 + 0.35 * spots)); // dust
		} else {
			// Grass strip between the wheel tracks.
			look.color *= 1 + 0.12 * wheel;
			here.cover *= 1 - edge * saturate(0.5 + spots);
			if (road_class(here.kind) == TRACK) here.cover *= 1 - saturate(0.75 * exp(-x * x * 9) * (1 + spots)) * seen;
		}
	}
	if (look.surface == ASPHALT) {
		float2 repairs = road_repairs(here, lane, old);
		look.color      = lerp(look.color, asphalt_color(old * 0.5), repairs.x);
		look.color      = lerp(look.color, 0.018, repairs.y * 0.85);
		look.roughness -= 0.2 * repairs.y;
	}
	if (look.surface <= CONCRETE) {
		// Paint wears off and gets dirty with the age of the surface.
		look.paint       = road_paint(here, lane) * saturate(1 - 0.55 * old * (1 + spots));
		look.paint_color = lerp(float3(0.6, 0.6, 0.58), float3(0.4, 0.39, 0.36), old);
	}
	return look;
}

// All paved surfaces at a pixel.
public struct Paved_Here {
	public Road_Here  road;
	public Apron_Here apron;  // including the area between aprons and taxiways
	public float2     meters; // m, position in the tile
	public float4     paint;  // see markings_at
};

// `road_at` combined with aprons.
public Paved_Here paved_at(Road_Tile *tile, float2 at, float2 dx, float2 dy, float change) {
	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	Paved_Here here;
	here.meters = mul(axes, at);
	here.apron  = no_apron();
	if (tile->aprons != nullptr) here.apron = apron_at(tile->aprons, at, axes, mul(axes, dx), mul(axes, dy));

	// Taxiways across an apron use its pavement, so they are skipped inside of aprons. So do service roads and aisles in parking lots, but not streets.
	here.road = no_road();
	float own = here.apron.asphalt + here.apron.concrete + here.apron.other;
	if (own < 1 || here.apron.lots) here.road = road_at(tile, at, dx, dy, change);
	if (here.apron.lots && own > 0) {
		if (here.road.cover > 0 && road_class(here.road.kind) < SERVICE) {
			float free = 1 - here.road.cover;
			here.apron.asphalt  *= free;
			here.apron.concrete *= free;
			here.apron.other    *= free;
		} else {
			here.road.cover *= 1 - own;
		}
		here.road.sides *= 1 - own;
	}
	if (here.apron.gap > 0 && here.apron.gap < 1e3) {
		// Fills the gaps between mapped stands and taxiways, which are also paved.
		float filled = saturate(0.5 + (here.road.taxiway_width * 1.5 - max(here.road.taxiway, 0) - here.apron.gap) / (2 * here.apron.size));
		if (filled > 0.5) here.road.edge = -1e3; // no shoulder
		here.apron.asphalt += filled * (1 - here.road.cover) * (1 - here.apron.asphalt - here.apron.concrete - here.apron.other);
	}
	float there = tile->parent_until == 0 ? 1 - change : 1;
	here.paint = 0;
	if (tile->markings != nullptr && here.road.cover + here.apron.asphalt + here.apron.concrete + here.apron.other > 0) {
		here.paint = markings_at(tile->markings, at, here.meters, mul(axes, dx), mul(axes, dy)) * there;
		here.paint.zw *= saturate(here.apron.asphalt + here.apron.concrete + here.apron.other); // not on streets
	}
	here.apron.asphalt  *= there;
	here.apron.concrete *= there;
	here.apron.other    *= there;
	return here;
}

/*
Composites roads, taxiways and aprons over the terrain, and removes water below them. `town` is the urban fraction, for sidewalks, and `up` the terrain
normal.
*/
public void add_roads(Frame_Constants *f, Paved_Here here, float3 up, Ground_Place on, inout Surface surface, inout float water, float town) {
	Road_Here  road  = here.road;
	Apron_Here apron = here.apron;
	const uint MATERIALS[8] = { ASPHALTS, ASPHALTS, ASPHALTS, STONES, SOIL, GRASSES, SOIL, ASPHALTS };
	float close = smoothstep(200, 100, length(on.relative)); // visibility of the aggregate
	if (road.cover > 0 || road.sides > 0) {
		Road_Look look = road_look(f, road, on.patches, on.relative);

		// Roadside: sidewalk in urban areas, gravel elsewhere.
		surface.color = lerp(surface.color, lerp(float3(0.13, 0.115, 0.085), float3(0.17, 0.165, 0.155), town), road.sides * 0.6);

		float3 color = look.color, normal = up;
		float  occlusion = 1;
		if (close > 0) {
			float2 slope;
			if (look.surface == ASPHALT) {
				Asphalt s = asphalt_at(f, road_age(road.kind, on.patches), on.origin, on.at, on.dx, on.dy);
				color          *= lerp(1, s.color, close);
				slope           = s.slope;
				look.roughness += (s.roughness - ASPHALT_ROUGHNESS) * close;
				occlusion       = lerp(1, s.occlusion, close);
			} else {
				Ground_Sample s = sample_material(f, MATERIALS[look.surface], on.origin, on.at, on.dx, on.dy);
				color *= lerp(1, s.color, close);
				slope  = s.slope * 0.7;
				look.roughness += (s.orm.y - mean_orm(f, MATERIALS[look.surface]).y) * close;
				occlusion       = lerp(1, s.orm.x, close);
			}
			normal = normalize(normal - (on.axis_x * slope.x + on.axis_y * slope.y) * close);
		}
		color = lerp(color, look.paint_color, look.paint);
		look.roughness = lerp(look.roughness, PAINT_ROUGHNESS, look.paint);
		surface.color     = lerp(surface.color, color, road.cover);
		surface.normal    = normalize(lerp(surface.normal, normal, road.cover));
		surface.roughness = lerp(surface.roughness, saturate(look.roughness), road.cover);
		surface.shine     = lerp(surface.shine, 1, road.cover);
		surface.metalness *= 1 - road.cover;
		surface.occlusion = lerp(surface.occlusion, occlusion, road.cover);
		water *= 1 - road.cover;
	}

	float cover = apron.asphalt + apron.concrete + apron.other;
	if (cover > 0) {
		float  old   = asphalt_age(on.patches), spots = ground_noise(f, on.relative, 16);
		float3 color = asphalt_color(old) * apron.asphalt;
		if (apron.concrete > 0) color += float3(0.2, 0.19, 0.175) * lerp(1.1, 0.85, old) * slabs(here.meters, apron.angle, apron.size) * apron.concrete;
		float4 other = pavement_color(apron.surface, old);
		if (apron.surface == GRASS) {
			// Mowing bands across the field, in alternating directions.
			const float BAND = 5.5; // m
			float along = dot(here.meters, float2(cos(apron.angle), sin(apron.angle))) / BAND, size = apron.size / BAND;
			other.rgb *= 1 + 0.12 * clamp((0.25 - abs(frac(along / 2) - 0.5)) * 2 / max(size, 0.02), -1, 1) * saturate(2 - 2 * size);
		}
		color = (color + other.rgb * apron.other) * (1 + spots * 0.08) / cover;
		float3 normal = up;
		float  roughness = ASPHALT_ROUGHNESS, occlusion = 1;
		if (apron.other > cover / 2) {
			roughness = other.a;
			if (close > 0) {
				Ground_Sample s = sample_material(f, MATERIALS[apron.surface], on.origin, on.at, on.dx, on.dy);
				color *= lerp(1, s.color, close);
				normal = normalize(normal - (on.axis_x * s.slope.x + on.axis_y * s.slope.y) * 0.7 * close);
				roughness += (s.orm.y - mean_orm(f, MATERIALS[apron.surface]).y) * close;
				occlusion  = lerp(1, s.orm.x, close);
			}
		} else if (close > 0) {
			// Concrete shares the large-scale detail and has a similar grain, with lower roughness.
			Asphalt s     = asphalt_at(f, old, on.origin, on.at, on.dx, on.dy);
			float2  slope = s.slope * lerp(1, 0.5, apron.concrete / cover);
			color    *= lerp(1, s.color, close);
			normal    = normalize(normal - (on.axis_x * slope.x + on.axis_y * slope.y) * close);
			roughness = lerp(roughness, s.roughness, close);
			occlusion = lerp(1, s.occlusion, close);
		}
		surface.color     = lerp(surface.color, color, cover);
		surface.normal    = normalize(lerp(surface.normal, normal, cover));
		surface.roughness = lerp(surface.roughness, saturate(roughness), cover);
		surface.shine     = lerp(surface.shine, 1, cover);
		surface.metalness *= 1 - cover;
		surface.occlusion = lerp(surface.occlusion, occlusion, cover);
		water *= 1 - cover;
	}

	// Paint, with wear.
	if (here.paint.z + here.paint.w > 0) {
		float worn = 0.75 + 0.2 * ground_noise(f, on.relative, 16);
		surface.color = lerp(surface.color, float3(0.02, 0.09, 0.32), here.paint.w * worn);
		surface.color = lerp(surface.color, float3(0.55, 0.55, 0.53), here.paint.z * worn);
	}
	if (here.paint.y > 0) {
		float worn = 0.88 + 0.12 * ground_noise(f, on.relative, 16);
		surface.color = lerp(surface.color, 0.03, here.paint.y * apron.concrete * 0.8);
		surface.color = lerp(surface.color, float3(0.62, 0.36, 0.025), here.paint.x * worn);
	}
}

// Clearance for trees. `at` is in quads.
public bool is_on_road(Road_Tile *tile, float2 at, float space) {
	int2 square = clamp(int2(floor(at / QUADS_PER_SQUARE)), 0, GRID - 1);
	uint first  = tile->starts[square.y * GRID + square.x], end = tile->starts[square.y * GRID + square.x + 1];
	float2 p    = mul(float2x2(tile->to_meters.xy, tile->to_meters.zw), at);
	for (uint i = first; i < end; i++) {
		Road_Arc arc = arc_in_list(tile, i);
		if (abs(on_road(p, arc).across) < road_width(arc.kind) / 2 + space) return true;
	}
	return false;
}

// `space` is the margin in meters.
public bool is_on_pavement(Road_Tile *tile, float2 at, float space) {
	if (is_on_road(tile, at, space)) return true;
	float2x2 axes = float2x2(tile->to_meters.xy, tile->to_meters.zw);
	return tile->aprons != nullptr && apron_at(tile->aprons, at, axes, 0.01, 0.01).away < space;
}
