/*
One tile of terrain. The game writes heights to a buffer, and the vertex shader makes the surface out of them.
*/
import frame;
import atmosphere;
import sea;
import ground_color;

// As in terrain/tile.odin.
static const int QUADS   = 256;
static const int SAMPLES = QUADS + 1;
static const int BORDER  = 1;
static const int STRIDE  = SAMPLES + 2 * BORDER;
static const uint NO_DATA = 0xFFFF;

static const int POINTS         = 17; // per side of the grid of exact positions
static const int QUADS_PER_CELL = QUADS / (POINTS - 1);

static const float EARTH_RADIUS = 6371000;

// Must match Terrain_Tile in ground.odin.
struct Terrain_Tile {
	// Calculating where each vertex is needs f64, which is slow on a GPU. So the CPU does that for a few points
	// at sea level, relative to the center of the tile, and we fill in the rest.
	float3 positions[POINTS * POINTS];
	float3 ups[POINTS * POINTS];
	float  height_offset;
	float  height_scale;
	float  skirt;         // meters
	uint   heights[(STRIDE * STRIDE + 1) / 2]; // two u16 in each
};

struct Terrain_Constants {
	Frame_Constants *frame;
	Terrain_Tile    *tile;
	float3           center; // relative to the camera
};
[[vk::push_constant]] ConstantBuffer<Terrain_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // to the camera
	float3 normal   : NORMAL;
	float3 up       : UP;
	float  height   : HEIGHT;
	float  land     : LAND;     // 1 for land, 0 for sea, and in between next to a coast
};

uint sample(int2 at) {
	uint i    = (at.y + BORDER) * STRIDE + at.x + BORDER;
	uint pair = constants.tile->heights[i / 2];
	return (i & 1) != 0 ? pair >> 16 : pair & 0xFFFF;
}

float height_or(int2 at, float otherwise) {
	uint s = sample(at);
	return s == NO_DATA ? otherwise : constants.tile->height_offset + constants.tile->height_scale * s;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Terrain_Tile *tile = constants.tile;

	// After the vertices of the surface come those of the skirt.
	bool is_skirt = index >= SAMPLES * SAMPLES;
	if (is_skirt) { index -= SAMPLES * SAMPLES; }
	int2 at = int2(index % SAMPLES, index / SAMPLES);

	Varyings output;
	if (sample(at) == NO_DATA) {
		// The GPU skips triangles with a vertex that is not a number.
		output          = (Varyings)0;
		output.position = asfloat(0x7FC00000);
		return output;
	}

	int2   cell = min(at / QUADS_PER_CELL, POINTS - 2);
	float2 t    = float2(at - cell * QUADS_PER_CELL) / QUADS_PER_CELL;
	int    i    = cell.y * POINTS + cell.x;
	float3 a = tile->positions[i],          b = tile->positions[i + 1];
	float3 c = tile->positions[i + POINTS], d = tile->positions[i + POINTS + 1];
	float3 up   = normalize(lerp(lerp(tile->ups[i], tile->ups[i + 1], t.x), lerp(tile->ups[i + POINTS], tile->ups[i + POINTS + 1], t.x), t.y));
	float3 base = lerp(lerp(a, b, t.x), lerp(c, d, t.x), t.y);

	// Between those points the Earth bulges above the straight line, by up to 8 km for the largest tiles.
	float2 squared = float2(lerp(dot(b - a, b - a), dot(d - c, d - c), t.y), lerp(dot(c - a, c - a), dot(d - b, d - b), t.x));
	float2 bulge   = t * (1 - t) * squared / (2 * EARTH_RADIUS);
	float height = height_or(at, 0);
	float drop   = is_skirt ? tile->skirt : 0;

	// How the surface moves for one step in x and y. The normal is at right angles to both.
	float3 step_x = lerp(b - a, d - c, t.y) / QUADS_PER_CELL;
	float3 step_y = lerp(c - a, d - b, t.x) / QUADS_PER_CELL;
	// Those are straight lines between the points. Without this, light would show the cells on large, curved tiles.
	step_x -= up * dot(step_x, up);
	step_y -= up * dot(step_y, up);
	step_x += up * (height_or(at + int2(1, 0), height) - height_or(at - int2(1, 0), height)) / 2;
	step_y += up * (height_or(at + int2(0, 1), height) - height_or(at - int2(0, 1), height)) / 2;

	output.relative = constants.center + base + up * (bulge.x + bulge.y + height - drop);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = normalize(cross(step_x, step_y));
	output.up       = up;
	output.height   = height;
	output.land     = height != 0 ? 1 : 0; // only the sea is at exactly 0, see terrain/region.odin
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Sea_Point point = sea_point(f, input.relative);
	float3    light;

	// The coast is halfway between a sample on land and one in the sea.
	if (input.land > 0.5) {
		float3 normal = normalize(input.normal);
		float  slope  = acos(clamp(dot(normal, normalize(input.up)), -1, 1));

		// How much it faces the nearest pole: 1 is a wall facing north, in the northern hemisphere.
		float3 pole  = float3(0, 0, input.up.z > 0 ? 1 : -1);
		float  shade = dot(normal, normalize(pole - input.up * dot(pole, input.up)));

		float3 color = ground_color(f, input.relative, satellite_color(f, point), input.height, slope, shade, normalize(input.up).z);
		light = surface_light(f, color, input.relative, normal);
	} else {
		light = sea_light(f, input.relative, point);
	}

	float distance = length(input.relative);
	Air   air      = look_through(f, input.relative / distance, distance, 6);
	return float4(tonemap(light * air.transmitted + air.light), 1);
}
