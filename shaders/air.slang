/*
Follows the light through the air, for everything on the screen. See `air_length` in atmosphere.slang.

	1. columns: go along each column of the grid, and write down what we have at every place.
	2. copy:    from there to textures, as those can mix neighbors for us. The layers of the grid are next to each other in it.
	3. sky:     the same for directions with nothing in them, in an image of its own.
*/
import frame;
import atmosphere;
import screen;
import shadow;
import cloud_field;
import numbers;

struct Air_Constants {
	float4x4         last_camera;
	Frame_Constants *frame;
	uint2           *cells;    // two for each place: light, and which part passes
	uint            *lit;      // which part of the sunlight gets past the clouds, and past the mountains
	uint            *last_lit; // of the last frame
	float3           camera_moved;
	float            last_reach;
	uint             number;   // of the frame
	uint             has_last;
};
[[vk::push_constant]] ConstantBuffer<Air_Constants> constants;

// From 0 to 1, and different for everything. PCG, by Mark Jarzynski and Marc Olano.
float3 random3(uint3 v) {
	v = v * 1664525u + 1013904223u;
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	v ^= v >> 16u;
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	return float3(v >> 8) / 16777216.0;
}

// Two numbers from 0 to 1.
uint   pack_lit(float2 v) { return uint(v.x * 65535 + 0.5) | uint(v.y * 65535 + 0.5) << 16; }
float2 unpack_lit(uint v) { return float2(v & 0xFFFF, v >> 16) / 65535; }

int cell_index(int3 at) { return ((at.z * AIR_GRID.y + at.y) * AIR_GRID.x + at.x) * 2; }

/*
Beams of light are much thinner than the pieces of a column, so one look per piece would miss most of them. Instead, look at another
random place in each frame, and mix that with what we saw before. The world stands still, so only the camera's movement counts.
*/
float2 lit_before(Frame_Constants *f, float3 relative) { // -1 if we don't know
	relative += constants.camera_moved;
	float4 position = mul(constants.last_camera, float4(relative, 1));
	if (constants.has_last == 0 || position.w <= 0) return -1;
	float2 screen = position.xy / position.w * float2(0.5, -0.5) + 0.5;
	float  away   = length(relative);
	float  length = 1 / (1 / constants.last_reach + 1 / air_length(f, relative / away) - 1 / f->air_reach);
	float3 at     = float3(screen * (AIR_GRID.xy - 1), pow(away / length, 1.0 / 3) * AIR_GRID.z - 0.5);
	if (any(at.xy < 0) || any(at.xy > AIR_GRID.xy - 1) || at.z > AIR_GRID.z) return -1;

	at = clamp(at, 0, float3(AIR_GRID - 1) - 0.001);
	int3   low = int3(at);
	float3 part = at - low;
	float2 sum = 0;
	for (int i = 0; i < 8; i++) {
		int3   o = int3(i & 1, (i >> 1) & 1, i >> 2);
		float3 w = lerp(1 - part, part, float3(o));
		sum += unpack_lit(constants.last_lit[cell_index(low + o) / 2]) * (w.x * w.y * w.z);
	}
	return sum;
}

float2 lit_at(Frame_Constants *f, float3 relative, bool mountains) {
	float2 edge = mountains ? shadow_edge(f->shadows, relative) : 0;
	return float2(cloud_shadow(f, relative), mountains ? part_above(edge, edge) : 1);
}

[shader("compute")]
[numthreads(8, 8, 1)]
void columns(uint3 thread : SV_DispatchThreadID) {
	if (any(thread.xy >= AIR_GRID.xy)) return;
	Frame_Constants *f = constants.frame;
	float2 screen    = float2(thread.xy) / (AIR_GRID.xy - 1) * float2(2, -2) + float2(-1, 1);
	float3 direction = normalize(f->forward + f->right * screen.x + f->up * screen.y);
	float  length    = air_length(f, direction);

	Line_Of_Sight line = line_of_sight(f, direction, true);
	for (int i = 0; i < AIR_GRID.z; i++) {
		float from = min(air_place(i) * length * line.scale, line.end), to = min(air_place(i + 1) * length * line.scale, line.end);
		int cell = cell_index(int3(thread.xy, i));
		if (to > from) {
			float2 before = lit_before(f, direction * ((from + to) / 2 / line.scale));
			int    looks  = before.x < 0 ? 6 : 1;
			float2 now    = 0;
			float3 start  = random3(uint3(thread.xy, i));
			for (int j = 0; j < looks; j++) {
				// Each place starts somewhere else, and then goes in steps that spread evenly ("R3", by Martin Roberts).
				float3 random = frac(start + (constants.number + j) * float3(0.8191725, 0.6710436, 0.5497005)) - 0.5;
				float2 at     = screen + random.xy * float2(2, -2) / (AIR_GRID.xy - 1);
				now += lit_at(f, normalize(f->forward + f->right * at.x + f->up * at.y) * (lerp(from, to, random.z + 0.5) / line.scale), line.shadows);
			}
			now /= looks;
			line.lit = before.x < 0 ? now : lerp(before, now, 0.05);
			line.go(from, to);
		}
		constants.lit[cell / 2]   = pack_lit(to > from ? saturate(line.lit) : 1);
		constants.cells[cell]     = pack_halves(float4(line.light * f->air_scale, 0));
		constants.cells[cell + 1] = pack_halves(float4(line.passed(), 0));
	}
}

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

struct Copy {
	float4 light  : SV_Target0;
	float4 passed : SV_Target1;
};

[shader("fragment")]
Copy copy_fragment(Screen_Varyings input) {
	int2 pixel = int2(input.position.xy), tile = pixel / AIR_GRID.xy;
	int  cell  = cell_index(int3(pixel - tile * AIR_GRID.xy, tile.y * AIR_TILES.x + tile.x));
	return { unpack_halves(constants.cells[cell]), unpack_halves(constants.cells[cell + 1]) };
}

[shader("fragment")]
float4 sky_fragment(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 at = (input.position.xy - 0.5) / (SKY_SIZE - 1); // the outer pixels are exactly at the edges
	Air   air = look_through(f, sky_direction(f, at), 1e12, 24);
	return float4((air.light + air.transmitted * night_sky(f)) * f->air_scale, 1);
}
