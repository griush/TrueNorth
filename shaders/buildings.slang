/*
Buildings: extruded footprints. The meshes are generated in building_tiles.odin.
*/
import frame;
import tile;
import exposure;
import atmosphere;
import shadow;
import sea;
import ground_color;
import noise;
import trees;
import lamps;
import ground_material;
import reflections;
import screen;

// Must match building_tiles.odin and buildings.odin.
struct Building {
	float2 center;      // in quads of the tile
	float  floor, roof; // m MSL
	float  size;        // m
	uint   color;
	uint   use;         // Building_Use in terrain/buildings.odin, the direction of the longest wall, and see building_tiles.odin
	uint   look;        // color of the walls, and the materials of the walls in 3 bits, and the roof in the upper 4. Bit 27: see `hangar_surface`
};
static const float PI = 3.14159265;
static const uint APARTMENTS = 2, OFFICE = 4, INDUSTRY = 5, CHURCH = 7, SHED = 8, ROOF = 9, HANGAR = 10, TERMINAL = 11, REGIONAL = 12, GREENHOUSE = 13, BARN = 14, TANK = 15; // up to STADIUM = 17, without windows
// As in terrain/buildings.odin.
static const uint PLASTER = 1, BRICK = 2, STONE = 3, CONCRETE = 4, GLASS = 5, WOOD = 6, METAL = 7;
static const uint COVER_TILES = 1, COVER_SLATE = 2, COVER_SHINGLES = 3, COVER_METAL = 4, COVER_TERRACE = 5, COVER_MEMBRANE = 6, COVER_GRAVEL = 7, COVER_GLASS = 8;
// Building_Part in building_roofs.odin.
static const uint SHELL = 0, SLOPE = 1, PARAPET = 2, SKYLIGHT = 3, VENT = 4, BOX = 5, CHIMNEY = 6, SOLAR = 7;
static const uint HOUSE_START = 8, HOUSE_END = 9, FRONT_START = 10; // and the end of the front

struct Corner {
	uint from_center; // 2 x i16
	uint building; // its number in 17 bits, the part in 6, and the height above the roof in 9, in units of 10 cm
};

// Small parts of the roofs, see building_roofs.odin.
struct Box {
	uint center;   // like Corner.from_center
	uint half_;    // m / 20 along the box and across, 16 bits each
	uint place;    // direction in 16 bits, and the lower and upper height in units of 10 cm, 8 bits each
	uint building; // its number in 17 bits, and the part
};

struct Building_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	Corner          *corners;
	Box             *boxes;
	Building        *buildings;
	float3           center; // of the tile, camera-relative
	float            reach;  // draw distance as a multiple of the building size
	uint             shadow; // cascade index
};
[[vk::push_constant]] ConstantBuffer<Building_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // camera-relative
	float  height   : HEIGHT;   // m MSL
	float3 from     : FROM;     // center of the building, in m
	nointerpolation uint building : BUILDING;
	nointerpolation uint part     : PART;
	float2 wall : WALL; // of houses: position along the wall, and its length, in m
	nointerpolation float3 doors  : DOORS;  // outward direction of the door wall of a hangar, or the direction of the longest wall
};

// Two vertices per corner: floor and roof.
Varyings place(uint index) {
	Corner     corner   = constants.corners[index / 2];
	uint       number   = corner.building & 0x1FFFF;
	Building   building = constants.buildings[number];
	Tile_Place middle   = tile_place(constants.tile, building.center);
	float2     from     = float2(int(corner.from_center << 16) >> 16, int(corner.from_center) >> 16) / 256; // quads

	// Lowered into the ground before it is culled.
	float away = length(constants.center + middle.position) / (building.size * constants.reach);
	uint  part  = corner.building >> 17 & 63;
	float value = (corner.building >> 23) * 0.1; // height above the roof, or for the walls of houses, their length
	bool  house = part >= HOUSE_START;
	float roof  = lerp(building.roof + (house ? 0.2 : value), building.floor, smoothstep(0.8, 1, away)); // up to the overhanging roof

	Varyings output;
	output.height   = (index & 1) != 0 ? roof : building.floor;
	output.from     = middle.step_x * from.x + middle.step_y * from.y;
	output.relative = constants.center + middle.position + output.from + middle.up * output.height;
	output.building = number;
	output.part     = part;
	output.wall     = float2((part & 1) != 0 ? value : 0, value);
	float angle     = (building.use >> 8 & 0xFF) * (6.2831853 / 256);
	output.doors    = normalize(middle.step_x * cos(angle) + middle.step_y * sin(angle));
	return output;
}

// Eight vertices per box: the lower corners, then the upper ones.
Varyings place_box(uint index) {
	Box        box      = constants.boxes[index / 8];
	uint       number   = box.building & 0x1FFFF, corner = index % 8;
	Building   building = constants.buildings[number];
	Tile_Place middle   = tile_place(constants.tile, building.center);
	float2     from     = float2(int(box.center << 16) >> 16, int(box.center) >> 16) / 256; // quads
	float      angle    = (box.place & 0xFFFF) * (6.2831853 / 65536);
	// The steps of the tile are not perpendicular, so the directions are relative to north.
	float3 east = normalize(cross(constants.frame->north - middle.up * dot(constants.frame->north, middle.up), middle.up)), north = cross(middle.up, east);
	float3 x = east * cos(angle) + north * sin(angle), y = cross(middle.up, x);
	float2 size = float2(box.half_ & 0xFFFF, box.half_ >> 16) / 20;
	size.x *= corner % 4 == 0 || corner % 4 == 3 ? -1 : 1;
	size.y *= corner % 4 < 2 ? -1 : 1;

	Varyings output;
	output.height   = building.roof + (corner < 4 ? box.place >> 16 & 255 : box.place >> 24) * 0.1;
	output.from     = middle.step_x * from.x + middle.step_y * from.y + x * size.x + y * size.y;
	output.relative = constants.center + middle.position + output.from + middle.up * output.height;
	output.building = number;
	output.part     = box.building >> 17;
	output.doors    = x;
	output.wall     = 0;
	output.position = 0;
	return output;
}

[shader("vertex")]
Varyings box_vertex(uint index : SV_VulkanVertexID) {
	Varyings output = place_box(index);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	return output;
}

[shader("vertex")]
float4 box_shadow_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return near_shadow_position(constants.frame, constants.shadow, place_box(index).relative);
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Varyings output = place(index);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	return output;
}

// Slightly farther than in the main pass, so that the same surface passes the depth test regardless of rounding.
[shader("vertex")]
float4 depth_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	float4 position = mul(constants.frame->camera, float4(place(index).relative, 1));
	position.z *= 0.9998;
	return position;
}

[shader("vertex")]
float4 shadow_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return near_shadow_position(constants.frame, constants.shadow, place(index).relative);
}

[shader("fragment")]
void shadow_fragment() {}

// Height of the ground, or of the underside of raised parts, as in building_tiles.odin.
float ground_of(Building building) {
	bool raised = (building.use & 0xFF) != HANGAR && (building.use >> 16 & 1) != 0;
	return raised ? building.floor : building.floor + constants.tile->spacing * 0.15;
}

// Filtered coverage of periodic stripes with a period of 1 and a width of `part`. `size` is the pixel footprint. Converges to the mean at a distance,
// which prevents aliasing.
float stripes(float x, float size, float part) {
	float2 ends = x + float2(-0.5, 0.5) * size;
	float2 sums = floor(ends) * part + min(frac(ends), part);
	return (sums.y - sums.x) / size;
}

// Four random numbers from 0 to 1 per window. PCG hash.
float4 random4(uint3 v) {
	uint4 r = uint4(v, v.x ^ v.y * 7919) * 1664525u + 1013904223u;
	r.x += r.y * r.w; r.y += r.z * r.x; r.z += r.x * r.y; r.w += r.y * r.z;
	r ^= r >> 16;
	r.x += r.y * r.w; r.y += r.z * r.x; r.z += r.x * r.y; r.w += r.y * r.z;
	return (r >> 8) / 16777216.0;
}

/*
Emitted luminance of a window in cd/m², or the mean of a group of 2^`group` windows. `part` is the window size relative to the spacing, and `size` the
pixel footprint, in units of the spacing. `share` is the fraction of windows with visible light.
*/
float3 window_light(uint number, float2 at, float2 size, float2 part, int2 group, float share, bool office) {
	int2   window = int2(floor(at / exp2(float2(group)))) + 4096;
	uint   seed   = number * 64 + group.x * 8 + group.y;
	float4 dice   = random4(uint3(seed, window));
	float4 more   = random4(uint3(seed + 0x5BD1E995u, window));
	// Lit windows are spatially correlated in offices.
	if (all(group == 0) && office && dice.w < 0.7) dice.x = random4(uint3(seed, window.x / 5, window.y)).x;

	// A group is lit if any of its windows is, so that distant facades remain sparse, with an unchanged mean.
	float count = exp2(float(group.x + group.y));
	float lit   = 1 - pow(1 - min(share, 0.99), count);
	if (dice.x >= lit) return 0;

	// Mostly warm, with a tail towards daylight lamps and screens. The variation averages out in large groups.
	float  cold = lerp(dice.z, 0.6, saturate(log2(max(share * count, 1)) / 4));
	float3 tint = black_body(office ? lerp(3000, 6000, cold * cold * cold) : lerp(2600, 6000, pow(cold, 5)));

	// Attenuated by curtains: most windows are dim, and a few are bright.
	float3 light = tint * (office ? 24 : 9) * lerp(0.15, 2.7, dice.y * dice.y);
	// Curtains drawn from one side (x), and roller shutters or blinds lowered to a random height (y): fraction of the windows that have them partly
	// closed, and their minimum opening.
	float2 used = office ? float2(0.1, 0.5) : float2(0.5, 1), least = 0.2;
	if (any(group > 0)) {
		float2 mean = 1 - used * (1 - least) / 2;
		return light * (share / lit) * mean.x * mean.y;
	}
	float2 open = lerp(least, 1, saturate(more.xy / used)); // uniform among those in use, and 1 for the others
	float2 here = frac(at) / part, pixel = size / part;
	if (more.z > 0.5) here.x = 1 - here.x;
	float2 seen = saturate((open - here) / pixel + 0.5);
	// Gradient from the ceiling lamps.
	return light * seen.x * seen.y * lerp(0.75, 1.25, saturate(here.y));
}

/*
Window coverage of a wall. Facades are procedural: one row of windows per floor, with a higher glass fraction for offices and high-rises. `light` is
the emitted luminance at night.
*/
float windows(Frame_Constants *f, Building building, uint number, float3 from, float height, float3 up, float3 normal, float random, out float3 light, out int2 pane) {
	light = 0;
	pane  = 0;
	uint use = building.use & 0xFF, walls = building.look >> 24 & 7;
	if (use == CHURCH || use == SHED || use == ROOF || use >= GREENHOUSE) return 0;
	if (use == INDUSTRY || use != TERMINAL && walls == METAL) return 0;
	float  ground = ground_of(building);
	float  total  = building.roof - ground;
	float  above  = height - ground;
	if (total < 2.4 || above > building.roof - ground) return 0;
	bool   curtain = walls == GLASS; // continuous glass, with the floor slabs behind opaque panels
	bool   glass  = curtain || total > 60 || use == OFFICE;
	float  floors = max(round(total / (curtain && use == TERMINAL ? 5.5 : glass ? 3.8 : 3.1)), 1);
	float  along  = dot(from, normalize(cross(up, normal)));
	float  wide   = glass ? lerp(1.6, 3.2, random) : lerp(2.4, 3.8, random); // window spacing
	float2 part   = glass ? float2(lerp(0.65, 0.95, frac(random * 13)), lerp(0.55, 0.85, frac(random * 5))) : float2(lerp(0.35, 0.5, frac(random * 13)), 0.48);
	if (use == REGIONAL) { floors = max(round(total / 5), 1); wide = 3.2; part = float2(0.55, 0.48); } // halls
	if (curtain) { wide = lerp(1.4, 2.2, random); part = float2(0.94, lerp(0.72, 0.9, frac(random * 5))); }
	float2 at     = float2(along / wide, above / total * floors - 0.28);
	pane = int2(floor(at));
	float2 size   = max(float2(fwidth(along) / wide, fwidth(height) / total * floors), 0.001);
	float  covered = stripes(at.x, size.x, part.x) * stripes(at.y, size.y, part.y) * smoothstep(0, 0.3, above);

	// Many high-rises are residential, even if not tagged.
	float sun    = dot(up, f->sun_direction);
	bool  office = use == OFFICE || use == TERMINAL || glass && use != APARTMENTS && random > 0.45;
	float share  = (office ? f->offices_lit : f->homes_lit) * smoothstep(0.17, 0.02, sun);
	if (share <= 0 || covered <= 0) return covered;
	share = saturate(share * lerp(0.6, 1.4, frac(random * 23)) * (curtain ? 0.45 : 1)); // the same light as with smaller windows

	// When windows become subpixel, they are merged into groups of 2, 4, 8 and so on, to prevent flicker, with blending between group sizes.
	float2 larger = log2(max(size * 1.5, 1));
	int2   whole  = int2(floor(larger));
	float3 a = window_light(number, at, size, part, whole, share, office);
	float3 b = window_light(number, at, size, part, whole + int2(larger > 0), share, office);
	light = lerp(a, b, max(frac(larger.x), frac(larger.y))) * covered * CANDELA;
	return covered;
}

// Fraction of the pixel footprint `size` around `x` that lies in an interval.
float inside_of(float x, float size, float low, float high) {
	return saturate((min(x + size / 2, high) - max(x - size / 2, low)) / size);
}

/*
Hangars: corrugated metal cladding unless another material is mapped, with sliding doors that cover most of the front. Walls without a mapped color are
painted at random. `roof_color` is exact if bit 27 of `look` is set, and otherwise from satellite imagery, which is mixed with the paint.
*/
float3 hangar_surface(Frame_Constants *f, Building building, Varyings input, float3 up, bool roof, float random, float3 roof_color, inout float3 normal, out float shine, out float3 orm) {
	const float3 COLORS[6] = {
		float3(0.5, 0.5, 0.49), float3(0.36, 0.37, 0.38), float3(0.42, 0.38, 0.3),   // white, gray, beige
		float3(0.17, 0.24, 0.32), float3(0.17, 0.23, 0.18), float3(0.44, 0.45, 0.45), // blue, green, zinc
	};
	const float WAVE = 0.28; // m
	float3 metal = COLORS[uint(random * 255) % 6];
	float  spots = ground_noise(f, input.relative, 16), patches = ground_noise(f, input.relative, 256);
	shine = 1;
	orm   = mean_orm(f, WALL_METAL);

	// The corrugation runs vertically on walls, and down the slope on roofs.
	float3 side  = cross(up, normal);
	side = dot(side, side) > 1e-3 ? normalize(side) : input.doors;
	float  along = dot(input.from, side), size = max(fwidth(along), 0.001);
	float  close = saturate(1.6 - size / WAVE * 4);
	float3 color = metal;
	bool   front = !roof && (dot(normal, input.doors) > 0.8 || (building.use >> 16 & 1) != 0 && dot(normal, input.doors) < -0.8);
	float  flat_ = 0; // fraction without corrugation

	float3 wall_color = float3(building.look & 0xFF, building.look >> 8 & 0xFF, building.look >> 16 & 0xFF) / 255;
	uint   walls = building.look >> 24 & 7, cover = building.look >> 28;
	if (roof && cover != 0 && cover != COVER_METAL) return roof_surface(f, building, input, up, roof_color, random, normal, shine, orm);
	if (!roof && any(wall_color > 0)) color = wall_color * wall_color;
	bool   clad = roof || walls == 0 || walls == METAL;
	float3 geometric = normal;
	if (!clad) color = wall_surface(f, building, input, up, color, random, normal, shine, orm);

	if (roof) {
		if ((building.look >> 27 & 1) != 0) color = roof_color;
		else if (any(roof_color > 0)) color = lerp(metal, roof_color, 0.5);
		color *= 1 + 0.1 * spots + 0.12 * patches;
		// Translucent roof panels.
		if (random > 0.4) color = lerp(color, float3(0.5, 0.52, 0.5), 0.5 * stripes(along / 7, size / 7, 0.13));
	} else {
		float ground = ground_of(building);
		float above  = input.height - ground, high = fwidth(input.height);
		float eaves  = max(building.roof - ground, 2);
		// Dirt accumulation at the base and below the eaves.
		if (clad) color *= 1 - 0.3 * smoothstep(1.2, 0, above + spots * 0.4) - 0.08 * saturate(spots);
		if (front) {
			float wide = (building.use >> 17 & 0x7FF) / 5.0;
			bool  row  = (building.use >> 16 & 1) != 0;
			float bays = row ? max(round(wide / 13), 1) : 1;
			float bay  = wide / bays;
			float x    = (frac(along / bay + frac(bays / 2)) - 0.5) * bay; // from the center of the door panel
			float half_door = bay * (row ? 0.44 : 0.42), top = eaves * 0.88 + (building.use >> 28) * 0.4;
			float door  = inside_of(x, size, -half_door, half_door) * inside_of(above, high, -5, top);
			float panel = 2 * half_door / max(round(2 * half_door / (row ? 3 : 4.5)), 2);
			float at    = (x + half_door) / panel;
			// Alternating panel offsets, with contact shadows.
			float seams = inside_of(abs(frac(at) - 0.5) * panel, size, panel / 2 - 0.06, panel / 2 + 1);
			float3 paint = lerp(COLORS[uint(random * 997) % 6], 0.42, 0.35) * (int(floor(at)) % 2 == 0 ? 1.06 : 0.92);
			paint = lerp(paint, 0.02, seams * 0.8);
			// Window strip at eye level, or near the top.
			float glass = row ? 0 : inside_of(abs(frac(at) - 0.5) * panel, size, -1, panel * 0.34) * inside_of(above, high, top * 0.74, top * 0.74 + 0.7);
			paint = lerp(paint, float3(0.02, 0.028, 0.032), glass);
			paint *= 1 - 0.25 * smoothstep(0.8, 0, above + spots * 0.3);
			color = lerp(color, paint, door);
			// Door rail.
			color = lerp(color, 0.05, inside_of(x, size, -half_door - 0.4, half_door + 0.4) * inside_of(above, high, top, top + 0.22));
			flat_ = max(door * 0.7, glass * door);
			if (!clad) {
				normal = normalize(lerp(normal, geometric, door));
				orm    = lerp(orm, mean_orm(f, WALL_METAL), door);
				shine  = lerp(shine, 1, door);
			}
			shine = lerp(shine, 0.9, glass * door);
		}
	}
	if (!clad) return color;
	float wave = along / WAVE * 6.2831853;
	normal = normalize(normal + side * sin(wave) * 0.45 * close * (1 - flat_));
	color *= 1 - 0.12 * (0.5 - 0.5 * cos(wave)) * close * (1 - flat_); // occlusion inside the corrugation
	return color;
}

struct House_Wall {
	float  glass;  // coverage
	float  cover;  // of frames, shutters and doors, without the glass
	float3 color;  // of these
	float  base;   // brightness of the wall
	float3 light;  // as in `windows`
	int2   pane;
};

float rectangle(float2 at, float2 size, float2 low, float2 high) { return inside_of(at.x, size.x, low.x, high.x) * inside_of(at.y, size.y, low.y, high.y); }

/*
Facade of an individual house. Every wall has its own layout, so openings are never cut off at the corners: windows of different kinds with frames, and
shutters or roller blinds. The front, which faces the street, has the entrance, and often a garage door.
*/
House_Wall house_wall(Frame_Constants *f, Building building, Varyings input, float3 up, float3 normal, float random) {
	House_Wall wall = { 0, 0, 0, 1, 0, 0 };
	float ground = ground_of(building);
	float total  = building.roof + 0.2 - ground, above = input.height - ground, along = input.wall.x, length_ = input.wall.y;
	if (total < 2) return wall;
	float2 size = max(float2(fwidth(along), fwidth(input.height)), 0.001);
	float  far  = smoothstep(0.5, 1.1, max(size.x, size.y)); // openings are too small to be resolved
	wall.base   = lerp(1, 0.72, inside_of(above, size.y, -5, 0.4)); // plinth

	if (far > 0) {
		wall.glass  = windows(f, building, input.building, input.from, input.height, up, normal, frac(random * 3.1), wall.light, wall.pane) * 0.5 * far;
		wall.light *= 0.5 * far;
	}
	if (far >= 1 || length_ < 1.8 || above < 0) return wall;

	float  floors = clamp(round(total / 2.8), 1, 3), high = total / floors;
	int    level  = clamp(int(above / high), 0, int(floors) - 1);
	float  count  = max(floor((length_ - 0.4) / lerp(2.6, 3.7, frac(random * 7.9))), 1), wide = length_ / count;
	int    cell   = clamp(int(along / wide), 0, int(count) - 1);
	float2 at     = float2(along - (cell + 0.5) * wide, above - level * high); // from the middle of the floor of the cell
	bool   front  = input.part >= FRONT_START;
	uint   side   = (dot(normal, input.doors) > 0 ? 1 : 0) + (dot(cross(up, normal), input.doors) > 0 ? 2 : 0) + uint(length_ * 10) * 4;
	uint   seed   = input.building * 64 + side;
	float4 dice   = random4(uint3(seed, cell + 64, level + 64)), more = random4(uint3(seed, cell + 640, level + 64)), whole = random4(uint3(input.building, 7, 7));

	const float3 PAINTS[6] = {
		float3(0.45, 0.44, 0.42), float3(0.13, 0.07, 0.04), float3(0.05, 0.11, 0.07),  // white, brown, green
		float3(0.2, 0.2, 0.2), float3(0.09, 0.14, 0.2), float3(0.22, 0.13, 0.07),       // gray, blue, light wood
	};
	float3 paint = PAINTS[uint(whole.x * 5.99)], frames = whole.y < 0.6 ? PAINTS[0] : PAINTS[1];
	float  shown = 1 - far;

	int entrance = int(whole.z * 0.999 * count), garage = count >= 3 && whole.w < 0.5 ? (entrance * 2 < int(count) ? int(count) - 1 : 0) : -1;
	if (front && level == 0 && cell == entrance) {
		float half_ = min(0.5, wide * 0.3), top = min(2.1, high - 0.2);
		float door  = rectangle(at, size, float2(-half_, 0), float2(half_, top));
		float edge  = rectangle(at, size, float2(-half_ - 0.1, 0), float2(half_ + 0.1, top + 0.1)) - door;
		wall.cover += shown * (door + edge);
		wall.color  = (paint * 0.9 * door + frames * edge) / max(door + edge, 1e-4);
		return wall;
	}
	if (front && level == 0 && cell == garage && wide > 2.5) {
		float half_ = min(1.35, wide * 0.44), door = rectangle(at, size, float2(-half_, 0), float2(half_, min(2.25, high - 0.2)));
		wall.cover += shown * door;
		wall.color  = lerp(PAINTS[0], paint, 0.5) * (1 - 0.35 * stripes(at.y / 0.45, size.y / 0.45, 0.1)); // panels
		return wall;
	}
	if (dice.x > (front ? 0.92 : length_ < 6 ? 0.55 : 0.8)) return wall; // no window

	float2 half_ = float2(lerp(0.45, 0.7, dice.z), 0.58);
	float  sill  = 0.95;
	bool   tall  = dice.y > 0.8 && !(front && level == 0), small = dice.y < 0.14 && !front;
	if (small) { half_ = 0.28; sill = 1.45; }
	if (tall)  { half_ = float2(0.65, 1.02); sill = 0.06; }
	half_.x = min(half_.x, wide * 0.32);
	sill    = min(sill, max(high - 2 * half_.y - 0.25, 0.05));
	float2 q      = at - float2(0, sill + half_.y);
	float  pane   = rectangle(q, size, -half_, half_);
	float  edge   = rectangle(q, size, -half_ - 0.08, half_ + 0.08) - pane;
	float  bars   = small ? 0 : pane * inside_of(q.x, size.x, -0.035, 0.035);
	float  closed = 0, panels = 0; // shutters over the window, and beside it
	bool   hinged = whole.y > 0.45 && !small && wide > half_.x * 4 + 0.3;
	if (hinged) {
		if (more.x < 0.25) closed = pane; else panels = rectangle(float2(abs(q.x), q.y), size, float2(half_.x + 0.08, -half_.y), float2(half_.x * 2 + 0.05, half_.y));
	} else {
		closed = pane * inside_of(q.y, size.y, half_.y * (1 - 2 * (more.x < 0.2 ? 1 : more.x * 0.6)), 9); // roller blind
	}
	float  rail   = tall && level > 0 ? rectangle(at, size, float2(-half_.x - 0.1, 0), float2(half_.x + 0.1, 1)) : 0;
	rail         *= max(inside_of(at.y, size.y, 0.93, 1), stripes(at.x / 0.12, size.x / 0.12, 0.2));
	float  open   = max(pane - bars - closed, 0) * (1 - rail);
	float3 blind  = hinged ? paint : PAINTS[0];
	float  slats  = 1 - 0.25 * stripes(q.y / 0.07, size.y / 0.07, 0.3);
	float  cover  = saturate(edge + bars + closed + panels);
	float3 sum    = frames * (edge + bars * (1 - closed)) + blind * slats * (closed + panels);
	wall.color    = lerp(sum / max(edge + bars * (1 - closed) + closed + panels, 1e-4), 0.03, rail);
	wall.cover    = shown * max(cover, rail);
	// `glass` is applied after the cover, which therefore must not be reduced by it.
	wall.glass   += shown * open;
	wall.pane     = int2(cell, level) + int2(side & 3, 0) * 32;

	float share = f->homes_lit * smoothstep(0.17, 0.02, dot(up, f->sun_direction));
	if (share > 0 && open > 0) {
		float2 local = saturate((q + half_) / (2 * half_)) * 0.5;
		wall.light += window_light(seed, float2(cell, level) + local, size / (4 * half_), 0.5, 0, saturate(share * lerp(0.6, 1.4, frac(random * 23))), false) * open * shown * CANDELA;
	}
	return wall;
}

// Radiance from the direction of the reflection. Beyond a distance of `traced` in m, only an approximation of the sky and the ground.
float3 surroundings(Frame_Constants *f, Light light, float3 relative, float3 normal, float3 up, float2 pixel, float traced) {
	float3 mirror = reflect(normalize(relative), normal);
	float  height = dot(mirror, up);
	// Outside of the screen: the sky, which is brighter near the horizon, and below it the streets, partly in the shadow of the buildings.
	float3 sky    = light.sky / PI * lerp(1.5, 0.75, saturate(height));
	float3 ground = light.reflected / PI * 0.6;
	float3 around = lerp(ground, sky, smoothstep(-0.12, 0.06, height));
	if (dot(relative, relative) > traced * traced) return around;
	float4 seen = screen_reflection(f, relative + normal * 0.05, mirror, moving_noise(f, pixel));
	return lerp(around, seen.rgb, seen.a);
}

// Applies the slope of a normal map with the texture axes `x` and `y`.
float3 bent(float3 normal, float3 x, float3 y, float2 slope) { return normalize(normal - x * slope.x - y * slope.y); }

// Skylights, smoke vents and solar panels. The first is translucent plastic.
float3 roof_part(Varyings input, float3 up, float3 normal, out float shine, out float glass) {
	bool top = dot(normal, up) > 0.5;
	shine = 0.3;
	glass = 0;
	float3 side = normalize(cross(up, input.doors));
	float2 at   = float2(dot(input.from, input.doors), dot(input.from, side));
	switch (input.part) {
	case SKYLIGHT:
		glass = top ? 0.7 : 0;
		return top ? float3(0.24, 0.27, 0.29) : float3(0.42, 0.42, 0.41);
	case VENT:
		return top ? float3(0.15, 0.16, 0.17) : float3(0.34, 0.34, 0.33);
	default: { // solar panels
		glass = top ? 0.8 : 0;
		float2 size = max(fwidth(at), 0.001);
		float  gaps = max(stripes(at.x, size.x, 0.04), stripes(at.y / 1.7, size.y / 1.7, 0.03)); // panels of 1 x 1.7 m
		return top ? lerp(float3(0.012, 0.018, 0.04), 0.35, gaps) : 0.1;
	}
	}
}

// Panes between white bars. `at` is in meters.
float3 greenhouse_glass(float2 at, float2 dx, float2 dy, out float shine) {
	float2 size = max(abs(dx) + abs(dy), 0.001);
	float  bars = max(max(stripes(at.x, size.x, 0.05), stripes(at.y / 2, size.y / 2, 0.025)), stripes(at.x / 4, size.x / 4, 0.03));
	shine = 0.8;
	return lerp(float3(0.27, 0.32, 0.29), 0.55, bars);
}

float3 roof_surface(Frame_Constants *f, Building building, Varyings input, float3 up, float3 color, float random, inout float3 normal, out float shine, out float3 orm) {
	uint   cover = building.look >> 28;
	bool   slope = input.part == SLOPE || (building.use & 0xFF) == HANGAR;
	// Along the eaves and down the slope, or the axes of the building on flat roofs.
	float3 along = cross(up, normal), geometric = normal;
	along = slope && dot(along, along) > 1e-4 ? normalize(along) : input.doors;
	float3 down  = normalize(cross(normal, along));
	float3 from  = input.from + up * (input.height - building.roof);
	float2 at    = float2(dot(from, along), -dot(from, down));
	float2 dx    = ddx(at), dy = ddy(at);
	float  pixel = max(length(dx), length(dy));
	float  spots = ground_noise(f, input.relative, 16), patches = ground_noise(f, input.relative, 256);
	shine = 1;

	uint material = ROOF_BITUMEN;
	float bumps = 1;
	switch (cover) {
	case COVER_TILES:    material = ROOF_TILES; break;
	case COVER_SLATE:    material = ROOF_SLATE; break;
	case COVER_SHINGLES: material = ROOF_SLATE; bumps = 0.5; break;
	case COVER_METAL:    material = WALL_METAL; at = at.yx; dx = dx.yx; dy = dy.yx; break;
	case COVER_TERRACE: {
		// Ceramic paving, in sections of different age between the light wells.
		float2 section = floor(at / float2(9, 7));
		float  tone    = random4(uint3(input.building, int2(section) + 4096)).x;
		float2 size    = max(abs(dx) + abs(dy), 0.001);
		color *= lerp(0.8, 1.22, tone);
		color *= 1 - 0.18 * max(stripes(at.x / 0.3, size.x / 0.3, 0.08), stripes(at.y / 0.3, size.y / 0.3, 0.08));
		bumps  = 0.3;
		break;
	}
	case COVER_GLASS: color = greenhouse_glass(at, dx, dy, shine); orm = float3(1, 0.15, 0); return color;
	default: {
		// Sheets, and on large halls gutters and expansion joints with rust stains.
		float2 size = max(abs(dx) + abs(dy), 0.001);
		color *= 1 - 0.1 * stripes(at.x / 2, size.x / 2, 0.05);
		if (building.size > 30) {
			float across = (frac(at.y / 34 + 0.5) - 0.5) * 34, joint = (frac(at.x / 72 + 0.5) - 0.5) * 72;
			float gutter = saturate((0.35 + size.y / 2 - abs(across)) / size.y), seam = saturate((0.2 + size.x / 2 - abs(joint)) / size.x);
			float rust   = saturate(ground_noise(f, input.relative, 32) * 1.6 - 0.1) * exp(-abs(across) * 0.8);
			color = lerp(color, float3(0.22, 0.1, 0.05), rust * 0.55);
			color = lerp(color, 0.06, max(gutter * 0.5 * min(1, 0.7 / size.y), seam * 0.8 * min(1, 0.4 / size.x)));
		}
	}
	}
	color *= 1 + 0.09 * spots + 0.13 * patches;
	orm = mean_orm(f, material);
	if (pixel < 1) {
		Ground_Sample s = sample_regular(f, material, at, dx, dy);
		float seen = saturate(2 - 2 * pixel);
		color *= lerp(1, s.color, seen * (material == ROOF_BITUMEN ? 0.7 : 1));
		orm    = lerp(orm, s.orm, seen);
		normal = bent(normal, cover == COVER_METAL ? -down : along, cover == COVER_METAL ? along : -down, s.slope * bumps * seen);
	}
	return color;
}

float3 wall_surface(Frame_Constants *f, Building building, Varyings input, float3 up, float3 color, float random, inout float3 normal, out float shine, out float3 orm) {
	uint   walls = building.look >> 24 & 7;
	float3 along = normalize(cross(up, normal));
	float2 at    = float2(dot(input.from, along), input.height);
	float2 dx    = ddx(at), dy = ddy(at);
	float  pixel = max(length(dx), length(dy));
	float  above = input.height - ground_of(building);
	shine = 1;
	orm   = float3(1, 0.25, 0);

	uint use = building.use & 0xFF;
	if (use == GREENHOUSE || use == HANGAR && walls == GLASS) return greenhouse_glass(at, dx, dy, shine);

	uint  material = WALL_PLASTER;
	float bumps = 0.6;
	switch (walls) {
	case BRICK:    material = WALL_BRICK;    bumps = 1; break;
	case STONE:    material = WALL_CONCRETE; bumps = 0.5; break;
	case CONCRETE: material = WALL_CONCRETE; break;
	case METAL:    material = WALL_METAL;    break;
	case GLASS:    color = lerp(color, 0.16, 0.55); shine = 0.5; break; // metal frames
	case WOOD: {
		float size = max(abs(dx.y) + abs(dy.y), 0.001);
		color *= 1 - 0.22 * stripes(at.y / 0.18, size / 0.18, 0.14); // siding
		break;
	}
	}
	orm = walls == GLASS ? orm : walls == WOOD ? float3(1, 0.8, 0) : mean_orm(f, material);
	// Rain and street dirt darken the base and the top, and the floors are marked by a ledge.
	float spots = ground_noise(f, input.relative, 32);
	color *= 1 - 0.18 * smoothstep(2.5, 0, above + spots) + 0.05 * spots;
	if (input.part == SHELL && walls != METAL && walls != WOOD) {
		float total  = building.roof - ground_of(building);
		float floors = max(round(total / 3.1), 1);
		float level  = above / max(total, 1) * floors, size = max(fwidth(level), 0.001);
		if (total > 9 && walls != GLASS && use != HANGAR) color *= 1 - 0.14 * stripes(level + 0.04, size, 0.05);
	}
	if (pixel < 1 && walls != GLASS && walls != WOOD) {
		Ground_Sample s = sample_regular(f, material, float2(at.x, -at.y), float2(dx.x, -dx.y), float2(dy.x, -dy.y));
		float seen = saturate(2 - 2 * pixel);
		if (material == WALL_PLASTER) { seen *= 0.35; } // only slight irregularities
		color *= lerp(1, s.color, seen);
		orm    = lerp(orm, s.orm, seen);
		normal = bent(normal, along, up, s.slope * bumps * seen);
	}
	return color;
}

float4 finished(Frame_Constants *f, Varyings input, float4 light, float3 inside) {
	// SSAO only attenuates ambient light, and not emission, so this is added to the direct component.
	light.a   *= dot(light.rgb, 1) / max(dot(light.rgb + inside, 1), 1e-20);
	light.rgb += inside;
	return stored(f, through_air(air_until(f, input.relative), light));
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Building building = constants.buildings[input.building];
	float3 up     = up_at(f, input.relative);
	// Geometric normal from screen-space derivatives.
	float3 normal = normalize(cross(ddy(input.relative), ddx(input.relative)));
	if (dot(normal, input.relative) > 0) normal = -normal;
	bool   roof   = dot(normal, up) > 0.7;

	float3 stored_color = float3(building.color & 0xFF, building.color >> 8 & 0xFF, building.color >> 16 & 0xFF) / 255;
	float  random = (building.color >> 24) / 255.0;
	float3 color  = stored_color * stored_color;
	float  glass  = 0, coated = 0;
	float3 orm = float3(1, 0.25, 0);
	float3 inside = 0;
	float  shine = 0;
	int2   pane  = 0;
	bool   hangar = (building.use & 0xFF) == HANGAR;
	if (input.part == SLOPE) roof = true;
	if (hangar) {
		roof  = input.part == SLOPE || dot(normal, up) > 0.3; // arched roofs are steep at the sides
		color = hangar_surface(f, building, input, up, roof, random, color, normal, shine, orm);
	} else if (input.part >= SKYLIGHT && input.part <= SOLAR && input.part != BOX && input.part != CHIMNEY) {
		color = roof_part(input, up, normal, shine, glass);
	} else if (roof) {
		color = roof_surface(f, building, input, up, color, random, normal, shine, orm);
	} else {
		float3 wall_color = float3(building.look & 0xFF, building.look >> 8 & 0xFF, building.look >> 16 & 0xFF) / 255;
		wall_color *= wall_color;
		House_Wall house = { 0, 0, 0, 1, 0, 0 };
		bool is_house = input.part >= HOUSE_START;
		if (is_house) {
			house  = house_wall(f, building, input, up, normal, random);
			glass  = house.glass;
			inside = house.light;
			pane   = house.pane;
		}
		if (input.part == SHELL) glass = windows(f, building, input.building, input.from, input.height, up, normal, frac(random * 3.1), inside, pane);
		bool   curtain = (building.look >> 24 & 7) == GLASS;
		float3 flat_   = normal;
		color = wall_surface(f, building, input, up, wall_color, random, normal, shine, orm);
		// Homes have clear glass, and curtain walls a tinted and reflective coating.
		float3 dark = lerp(float3(0.015, 0.02, 0.022), float3(0.035, 0.05, 0.06), frac(random * 9.1));
		if (is_house) color = lerp(color * house.base, house.color, house.cover);
		color  = lerp(color, curtain ? wall_color * 0.18 : dark, glass);
		coated = glass * (curtain ? lerp(0.28, 0.45, frac(random * 7.3)) : 0.12);
		normal = normalize(lerp(normal, flat_, glass));
		shine  = max(shine, glass);
		if (glass > 0) {
			// The panes aren't perfectly parallel, so each reflects a slightly different direction.
			float2 dice = random4(uint3(input.building, pane + 4096)).xy - 0.5;
			float  size = fwidth(dot(input.from, input.doors)) + fwidth(input.height);
			normal = normalize(normal + (normalize(cross(up, normal)) * dice.x + up * dice.y) * (curtain ? 0.01 : 0.03) * saturate(2 - size));
			orm    = lerp(orm, float3(1, 0.12, 0), glass);
		}
	}
	if (dot(normal, up) > 0.3 && input.part != SOLAR) {
		float snow = snow_amount_at(snow_line(f, map_offset(f, input.relative)), input.height, 0, up.z, ground_noise(f, input.relative, 1024));
		color  = with_snow(color, snow, 1);
		shine *= 1 - snow;
	}

	Light light = light_at(f, input.relative);
	if (any(light.sun > 0) && dot(normal, f->sun_direction) > 0) {
		light.sun *= near_shadows(f, input.relative, normal);
		if (any(light.sun > 0)) light.sun *= far_shadows(f, input.relative);
	}
	color = lerp(diffuse_part(color, shine), color, glass);
	Surface surface = { color, normal, orm.y, shine, orm.z, orm.x };
	if (glass <= 0.02) return finished(f, input, surface_light(f, light, surface, input.relative), inside);
	float3  mirrored = surroundings(f, light, input.relative, normal, up, input.position.xy, (building.look >> 24 & 7) == GLASS ? 1500 : 500);
	float4  result  = surface_light(f, light, surface, input.relative, mirrored, coated);
	return finished(f, input, result, inside);
}
