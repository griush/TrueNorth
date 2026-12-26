/*
Buildings: boxes with the shape of their outline. See building_tiles.odin, which makes the triangles.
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

// These must match building_tiles.odin and buildings.odin.
struct Building {
	float2 center;      // in quads of the tile
	float  floor, roof; // m above the sea
	float  size;        // m
	uint   color;
	uint   use;         // Building_Use in terrain/buildings.odin, and for hangars, where their doors are
};
static const uint APARTMENTS = 2, OFFICE = 4, INDUSTRY = 5, CHURCH = 7, SHED = 8, ROOF = 9, HANGAR = 10;

struct Corner {
	uint from_center; // two i16
	uint building; // the highest 12 bits are how much higher the roof is here, in steps of 10 cm
};

struct Building_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	Corner          *corners;
	Building        *buildings;
	float3           center; // of the tile, relative to the camera
	float            reach;  // how many times their own size buildings can be away
	uint             shadow; // which map to draw to
};
[[vk::push_constant]] ConstantBuffer<Building_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // to the camera
	float  height   : HEIGHT;   // m above the sea
	float3 from     : FROM;     // the middle of the building, in m
	nointerpolation uint building : BUILDING;
	nointerpolation float3 doors  : DOORS;  // the direction out of the wall with those of a hangar
};

// Each corner has two vertices: at the floor, and at the roof.
Varyings place(uint index) {
	Corner     corner   = constants.corners[index / 2];
	uint       number   = corner.building & 0xFFFFF;
	Building   building = constants.buildings[number];
	Tile_Place middle   = tile_place(constants.tile, building.center);
	float2     from     = float2(int(corner.from_center << 16) >> 16, int(corner.from_center) >> 16) / 256; // quads

	// Before it is too small to see, it sinks into the ground.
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

// How much of a pixel is in stripes that start at every whole number and are `part` wide. `size` is that of the pixel. From far away this
// is just their average, so they don't flicker.
float stripes(float x, float size, float part) {
	float2 ends = x + float2(-0.5, 0.5) * size;
	float2 sums = floor(ends) * part + min(frac(ends), part);
	return (sums.y - sums.x) / size;
}

// Four random numbers from 0 to 1, always the same for the same window. This is "PCG".
float4 random4(uint3 v) {
	uint4 r = uint4(v, v.x ^ v.y * 7919) * 1664525u + 1013904223u;
	r.x += r.y * r.w; r.y += r.z * r.x; r.z += r.x * r.y; r.w += r.y * r.z;
	r ^= r >> 16;
	r.x += r.y * r.w; r.y += r.z * r.x; r.z += r.x * r.y; r.w += r.y * r.z;
	return (r >> 8) / 16777216.0;
}

// From 0, a warm light bulb, to 1, the cold white of an office.
float3 lamp_color(float cold) { return lerp(float3(1.35, 0.83, 0.36), float3(0.95, 1, 1.05), cold); }

// What comes out of a window, or on average out of a group of 2^`group` of them, in candela per m².
float3 window_light(uint number, float2 at, int2 group, float share, bool office) {
	int2   window = int2(floor(at / exp2(float2(group)))) + 4096;
	uint   seed   = number * 64 + group.x * 8 + group.y;
	float4 dice   = random4(uint3(seed, window));
	float3 light  = lamp_color(office ? 0.25 + 0.6 * dice.z : 0.7 * dice.z * dice.z) * (office ? 55 : 26); // curtains hide some of it
	if (all(group == 0)) {
		// In offices, often a few next to each other are on.
		if (office && dice.w < 0.7) dice.x = random4(uint3(seed, window.x / 5, window.y)).x;
		// Lamps hang from the ceiling, and not every one is as bright.
		return dice.x < share ? light * lerp(0.2, 1.8, dice.y) * lerp(0.7, 1.4, frac(at.y) * 2) : 0;
	}
	return light * share * 3 * dice.x * dice.x;
}

/*
How much of a wall is window here. Nobody mapped them, but nearly every building has a row of them on each floor. Offices, and what is so high
that it can only be a tower, often have a lot more glass. `light` is what comes out of them at night.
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
	float  wide   = glass ? lerp(1.6, 3.2, random) : lerp(2.4, 3.8, random); // from one window to the next
	float2 part   = glass ? float2(lerp(0.65, 0.95, frac(random * 13)), lerp(0.55, 0.85, frac(random * 5))) : float2(lerp(0.35, 0.5, frac(random * 13)), 0.48);
	float2 at     = float2(along / wide, above / total * floors - 0.28);
	float2 size   = max(float2(fwidth(along) / wide, fwidth(height) / total * floors), 0.001);
	float  covered = stripes(at.x, size.x, part.x) * stripes(at.y, size.y, part.y) * smoothstep(0, 0.3, above);

	// Many towers are homes too, also when the map doesn't say it.
	float sun    = dot(up, f->sun_direction);
	bool  office = building.use == OFFICE || glass && building.use != APARTMENTS && random > 0.45;
	float share  = (office ? f->offices_lit : f->homes_lit) * smoothstep(0.17, 0.02, sun);
	if (share <= 0 || covered <= 0) return covered;
	share = saturate(share * lerp(0.6, 1.4, frac(random * 23)));

	// From far away, one pixel has many windows. Then these are groups of 2, 4, 8 and so on, or it would flicker. Between two sizes, it's a mix.
	float2 larger = log2(max(size * 1.5, 1));
	int2   whole  = int2(floor(larger));
	float3 a = window_light(number, at, whole, share, office);
	float3 b = window_light(number, at, whole + int2(larger > 0), share, office);
	light = lerp(a, b, max(frac(larger.x), frac(larger.y))) * covered * CANDELA;
	return covered;
}

// How much of a pixel is between two places, if it covers `size` around `x`.
float inside_of(float x, float size, float low, float high) {
	return saturate((min(x + size / 2, high) - max(x - size / 2, low)) / size);
}

/*
Hangars are metal: thin sheets with waves, so that they don't bend. In front there are sliding doors, which are nearly as large as the wall.
`up_close` changes `normal` for the waves. The color of a roof comes from space.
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

	// The sheets go up and down, so the waves are next to each other along the wall, or along the ridge of the roof.
	float3 side  = cross(up, normal);
	side = dot(side, side) > 1e-3 ? normalize(side) : input.doors;
	float  along = dot(input.from, side), size = max(fwidth(along), 0.001);
	float  close = saturate(1.6 - size / WAVE * 4);
	float3 color = metal;
	bool   front = !roof && (dot(normal, input.doors) > 0.8 || (building.use >> 16 & 1) != 0 && dot(normal, input.doors) < -0.8);
	float  flat_ = 0; // how much of it has no waves

	if (roof) {
		if (any(from_space > 0)) color = lerp(metal, from_space, 0.5);
		color *= 1 + 0.1 * spots + 0.12 * patches;
		// Some sheets let light through.
		if (random > 0.4) color = lerp(color, float3(0.5, 0.52, 0.5), 0.5 * stripes(along / 7, size / 7, 0.13));
	} else {
		float ground = building.floor + constants.tile->spacing * 0.15; // as in building_tiles.odin
		float above  = input.height - ground, high = fwidth(input.height);
		float eaves  = max(building.roof - ground, 2);
		// Rain washes dirt down, and splashes it up again from the ground.
		color *= 1 - 0.3 * smoothstep(1.2, 0, above + spots * 0.4) - 0.08 * saturate(spots);
		if (front) {
			float wide = (building.use >> 17 & 0x7FF) / 5.0;
			bool  row  = (building.use >> 16 & 1) != 0;
			float bays = row ? max(round(wide / 13), 1) : 1;
			float bay  = wide / bays;
			float x    = (frac(along / bay + frac(bays / 2)) - 0.5) * bay; // from the middle of the door
			float half_door = bay * (row ? 0.44 : 0.42), top = eaves * 0.88 + (building.use >> 28) * 0.4;
			float door  = inside_of(x, size, -half_door, half_door) * inside_of(above, high, -5, top);
			float panel = 2 * half_door / max(round(2 * half_door / (row ? 3 : 4.5)), 2);
			float at    = (x + half_door) / panel;
			// Every other one is further out, so each side has a shadow.
			float seams = inside_of(abs(frac(at) - 0.5) * panel, size, panel / 2 - 0.06, panel / 2 + 1);
			float3 paint = lerp(COLORS[uint(random * 997) % 6], 0.42, 0.35) * (int(floor(at)) % 2 == 0 ? 1.06 : 0.92);
			paint = lerp(paint, 0.02, seams * 0.8);
			// Windows, a row at the height of eyes or close to the top.
			float glass = row ? 0 : inside_of(abs(frac(at) - 0.5) * panel, size, -1, panel * 0.34) * inside_of(above, high, top * 0.74, top * 0.74 + 0.7);
			paint = lerp(paint, float3(0.02, 0.028, 0.032), glass);
			paint *= 1 - 0.25 * smoothstep(0.8, 0, above + spots * 0.3);
			color = lerp(color, paint, door);
			// The rail above it.
			color = lerp(color, 0.05, inside_of(x, size, -half_door - 0.4, half_door + 0.4) * inside_of(above, high, top, top + 0.22));
			flat_ = max(door * 0.7, glass * door);
			shine = lerp(shine, 0.9, glass * door);
		}
	}
	float wave = along / WAVE * 6.2831853;
	normal = normalize(normal + side * sin(wave) * 0.45 * close * (1 - flat_));
	color *= 1 - 0.12 * (0.5 - 0.5 * cos(wave)) * close * (1 - flat_); // less light gets into them
	return color;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Building building = constants.buildings[input.building];
	float3 up     = up_at(f, input.relative);
	// Which way a flat surface faces, from how the place changes to the next pixels.
	float3 normal = normalize(cross(ddy(input.relative), ddx(input.relative)));
	if (dot(normal, input.relative) > 0) normal = -normal;
	bool   roof   = dot(normal, up) > 0.7;

	// Colors from space are a mix of 20 m of roofs and streets. Real roofs are all a bit different.
	float3 stored_color = float3(building.color & 0xFF, building.color >> 8 & 0xFF, building.color >> 16 & 0xFF) / 255;
	float  random = (building.color >> 24) / 255.0;
	float3 color  = any(stored_color > 0) ? stored_color * stored_color : float3(0.17, 0.16, 0.15);
	float  glass  = 0;
	float3 inside = 0;
	float  shine = 0;
	bool   hangar = (building.use & 0xFF) == HANGAR;
	if (hangar) {
		roof = dot(normal, up) > 0.3; // arches are steep at their sides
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
		// Nobody sees walls from space, so these are the usual materials, with a bit of the color of the roof.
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
	// SSAO makes light from all around darker in corners, but not this. So it counts as light from the Sun.
	result.a   *= dot(result.rgb, 1) / max(dot(result.rgb + inside, 1), 1e-20);
	result.rgb += inside;
	return stored(f, through_air(air_until(f, input.relative), result));
}
