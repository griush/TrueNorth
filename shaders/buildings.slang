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

// Must match building_tiles.odin and buildings.odin.
struct Building {
	float2 center;      // in quads of the tile
	float  floor, roof; // m MSL
	float  size;        // m
	uint   color;
	uint   use;         // Building_Use in terrain/buildings.odin, and for hangars, the door layout
};
static const uint APARTMENTS = 2, OFFICE = 4, INDUSTRY = 5, CHURCH = 7, SHED = 8, ROOF = 9, HANGAR = 10;

struct Corner {
	uint from_center; // 2 x i16
	uint building; // the upper 12 bits are the roof height offset, in units of 10 cm
};

struct Building_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	Corner          *corners;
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
	nointerpolation float3 doors  : DOORS;  // outward direction of the door wall of a hangar
};

// Two vertices per corner: floor and roof.
Varyings place(uint index) {
	Corner     corner   = constants.corners[index / 2];
	uint       number   = corner.building & 0xFFFFF;
	Building   building = constants.buildings[number];
	Tile_Place middle   = tile_place(constants.tile, building.center);
	float2     from     = float2(int(corner.from_center << 16) >> 16, int(corner.from_center) >> 16) / 256; // quads

	// Lowered into the ground before it is culled.
	float away = length(constants.center + middle.position) / (building.size * constants.reach);
	float roof = lerp(building.roof + (corner.building >> 20) * 0.1, building.floor, smoothstep(0.8, 1, away));

	Varyings output;
	output.height   = (index & 1) != 0 ? roof : building.floor;
	output.from     = middle.step_x * from.x + middle.step_y * from.y;
	output.relative = constants.center + middle.position + output.from + middle.up * output.height;
	output.building = number;
	output.doors    = 0;
	if ((building.use & 0xFF) == HANGAR) {
		float angle  = (building.use >> 8 & 0xFF) * (6.2831853 / 256);
		output.doors = normalize(middle.step_x * cos(angle) + middle.step_y * sin(angle));
	}
	return output;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Varyings output = place(index);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	return output;
}

[shader("vertex")]
float4 shadow_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return near_shadow_position(constants.frame, constants.shadow, place(index).relative);
}

[shader("fragment")]
void shadow_fragment() {}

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
float windows(Frame_Constants *f, Building building, uint number, float3 from, float height, float3 up, float3 normal, float random, out float3 light) {
	light = 0;
	if (building.use == INDUSTRY || building.use == CHURCH || building.use == SHED || building.use == ROOF) return 0;
	float  ground = building.floor + constants.tile->spacing * 0.15; // as in building_tiles.odin
	float  total  = building.roof - ground;
	float  above  = height - ground;
	if (total < 2.4 || above > building.roof - ground) return 0;
	bool   glass  = total > 60 || building.use == OFFICE;
	float  floors = max(round(total / (glass ? 3.8 : 3.1)), 1);
	float  along  = dot(from, normalize(cross(up, normal)));
	float  wide   = glass ? lerp(1.6, 3.2, random) : lerp(2.4, 3.8, random); // window spacing
	float2 part   = glass ? float2(lerp(0.65, 0.95, frac(random * 13)), lerp(0.55, 0.85, frac(random * 5))) : float2(lerp(0.35, 0.5, frac(random * 13)), 0.48);
	float2 at     = float2(along / wide, above / total * floors - 0.28);
	float2 size   = max(float2(fwidth(along) / wide, fwidth(height) / total * floors), 0.001);
	float  covered = stripes(at.x, size.x, part.x) * stripes(at.y, size.y, part.y) * smoothstep(0, 0.3, above);

	// Many high-rises are residential, even if not tagged.
	float sun    = dot(up, f->sun_direction);
	bool  office = building.use == OFFICE || glass && building.use != APARTMENTS && random > 0.45;
	float share  = (office ? f->offices_lit : f->homes_lit) * smoothstep(0.17, 0.02, sun);
	if (share <= 0 || covered <= 0) return covered;
	share = saturate(share * lerp(0.6, 1.4, frac(random * 23)));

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
Hangars: corrugated metal cladding, with sliding doors that cover most of the front. `up_close` enables normal perturbation by the corrugation. The roof
color is from satellite imagery.
*/
float3 hangar_metal(Frame_Constants *f, Building building, Varyings input, float3 up, bool roof, float random, float3 from_space, inout float3 normal, out float shine) {
	const float3 COLORS[6] = {
		float3(0.5, 0.5, 0.49), float3(0.36, 0.37, 0.38), float3(0.42, 0.38, 0.3),   // white, gray, beige
		float3(0.17, 0.24, 0.32), float3(0.17, 0.23, 0.18), float3(0.44, 0.45, 0.45), // blue, green, zinc
	};
	const float WAVE = 0.28; // m
	float3 metal = COLORS[uint(random * 255) % 6];
	float  spots = ground_noise(f, input.relative, 16), patches = ground_noise(f, input.relative, 256);
	shine = 0.35;

	// The corrugation runs vertically on walls, and down the slope on roofs.
	float3 side  = cross(up, normal);
	side = dot(side, side) > 1e-3 ? normalize(side) : input.doors;
	float  along = dot(input.from, side), size = max(fwidth(along), 0.001);
	float  close = saturate(1.6 - size / WAVE * 4);
	float3 color = metal;
	bool   front = !roof && (dot(normal, input.doors) > 0.8 || (building.use >> 16 & 1) != 0 && dot(normal, input.doors) < -0.8);
	float  flat_ = 0; // fraction without corrugation

	if (roof) {
		if (any(from_space > 0)) color = lerp(metal, from_space, 0.5);
		color *= 1 + 0.1 * spots + 0.12 * patches;
		// Translucent roof panels.
		if (random > 0.4) color = lerp(color, float3(0.5, 0.52, 0.5), 0.5 * stripes(along / 7, size / 7, 0.13));
	} else {
		float ground = building.floor + constants.tile->spacing * 0.15; // as in building_tiles.odin
		float above  = input.height - ground, high = fwidth(input.height);
		float eaves  = max(building.roof - ground, 2);
		// Dirt accumulation at the base and below the eaves.
		color *= 1 - 0.3 * smoothstep(1.2, 0, above + spots * 0.4) - 0.08 * saturate(spots);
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
			shine = lerp(shine, 0.9, glass * door);
		}
	}
	float wave = along / WAVE * 6.2831853;
	normal = normalize(normal + side * sin(wave) * 0.45 * close * (1 - flat_));
	color *= 1 - 0.12 * (0.5 - 0.5 * cos(wave)) * close * (1 - flat_); // occlusion inside the corrugation
	return color;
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

	// Satellite albedo has a resolution of 20 m, which mixes roofs and streets, so variation per roof is added.
	float3 stored_color = float3(building.color & 0xFF, building.color >> 8 & 0xFF, building.color >> 16 & 0xFF) / 255;
	float  random = (building.color >> 24) / 255.0;
	float3 color  = any(stored_color > 0) ? stored_color * stored_color : float3(0.17, 0.16, 0.15);
	float  glass  = 0;
	float3 inside = 0;
	float  shine = 0;
	bool   hangar = (building.use & 0xFF) == HANGAR;
	if (hangar) {
		roof = dot(normal, up) > 0.3; // arched roofs are steep at the sides
		color = hangar_metal(f, building, input, up, roof, random, stored_color * stored_color, normal, shine);
		if (roof) {
			float snow = snow_amount_at(snow_line(f, map_offset(f, input.relative)), input.height, 0, up.z, ground_noise(f, input.relative, 1024));
			color  = with_snow(color, snow, 1);
			shine *= 1 - snow;
		}
	} else if (roof) {
		color *= lerp(0.8, 1.25, random) * (1 + 0.12 * ground_noise(f, input.relative, 16));
		float snow = snow_amount_at(snow_line(f, map_offset(f, input.relative)), input.height, 0, up.z, ground_noise(f, input.relative, 1024));
		color = with_snow(color, snow, 1);
	} else {
		// Walls are not visible in satellite imagery, so typical materials are used, tinted with the roof color.
		const float3 WALLS[6] = {
			float3(0.38, 0.34, 0.28), float3(0.3, 0.25, 0.19), float3(0.25, 0.24, 0.225), // plaster, sandstone, concrete
			float3(0.5, 0.48, 0.44), float3(0.2, 0.105, 0.075), float3(0.36, 0.26, 0.17), // white, brick, ocher
		};
		float3 plain = WALLS[uint(random * 255) % 6];
		color = lerp(plain, color * dot(plain, 1) / max(dot(color, 1), 0.01), 0.3) * lerp(0.85, 1.15, frac(random * 5.7));
		glass = windows(f, building, input.building, input.from, input.height, up, normal, frac(random * 3.1), inside);
		color = lerp(color, lerp(float3(0.015, 0.02, 0.022), float3(0.035, 0.05, 0.06), frac(random * 9.1)), glass);
	}

	Light light = light_at(f, input.relative);
	if (any(light.sun > 0) && dot(normal, f->sun_direction) > 0) {
		light.sun *= near_shadows(f, input.relative, normal);
		if (any(light.sun > 0)) light.sun *= far_shadows(f, input.relative);
	}
	Surface surface = { color, normal, hangar ? 0.4 : 0.25, hangar ? shine : glass };
	float4  result  = surface_light(f, light, surface, input.relative);
	// SSAO only attenuates ambient light, and not emission, so this is added to the direct component.
	result.a   *= dot(result.rgb, 1) / max(dot(result.rgb + inside, 1), 1e-20);
	result.rgb += inside;
	return stored(f, through_air(air_until(f, input.relative), result));
}
