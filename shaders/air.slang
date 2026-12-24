/*
Follows the light through the air, for everything on the screen. See `air_length` in atmosphere.slang.

	1. columns: go along each column of the grid, and write down what we have at every place.
	2. copy:    from there to textures, as those can mix neighbors for us. The layers of the grid are next to each other in it.
	3. sky:     the same for directions with nothing in them, in an image of its own.
*/
import frame;
import atmosphere;
import screen;

struct Air_Constants {
	Frame_Constants *frame;
	float4          *cells; // two for each place: light, and which part passes
};
[[vk::push_constant]] ConstantBuffer<Air_Constants> constants;

int cell_index(int3 at) { return ((at.z * AIR_GRID.y + at.y) * AIR_GRID.x + at.x) * 2; }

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
		if (to > from) line.go(from, to);
		int cell = cell_index(int3(thread.xy, i));
		constants.cells[cell]     = float4(line.light, 0);
		constants.cells[cell + 1] = float4(line.passed(), 0);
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
	return { constants.cells[cell], constants.cells[cell + 1] };
}

[shader("fragment")]
float4 sky_fragment(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 at = (input.position.xy - 0.5) / (SKY_SIZE - 1); // the outer pixels are exactly at the edges
	Air   air = look_through(f, sky_direction(f, at), 1e12, 24);
	return float4(air.light + air.transmitted * night_sky(f), 1);
}
