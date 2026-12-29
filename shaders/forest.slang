/*
GPU-driven vegetation. The land cover has a resolution of 10 m, so individual plants are procedural: for each terrain block near the camera, a compute shader
evaluates all candidate positions, and determines presence, model, size and LOD. The random sequence is seeded by geographic position, so the result is
deterministic and requires no storage.

Trees, shrubs and herbs are separate layers with the same shader, see `Layer_Options` in forests.odin.

The output is one instance list per model LOD, and one for impostors. Their lengths are written to indirect draw commands, without readback to the CPU.
*/
import frame;
import tile;
import sea;
import ground_color;
import noise;
import bindless;
import exposure;
import atmosphere;
import screen;
import trees;
import shadow;
import numbers;
import road_surface;

static const int BLOCK_QUADS = 32; // as in ground.odin
static const int PERIOD      = 4096; // UNIT_PERIOD in ground.odin
static const int VERSIONS    = 3;
static const int MAX_MODELS  = 16;
static const float TREE_SHADOW_DEPTH = 3000; // m, as in forests.odin

// Instance lists: all LODs of all models, followed by
static const uint IMPOSTORS = MAX_MODELS * VERSIONS, SHADOWS = IMPOSTORS + 1, LISTS = SHADOWS + 2;

// Must match forests.odin.
struct Forest_Block {
	Terrain_Tile *tile;
	float3        center; // of the tile, camera-relative
	int2          corner; // of this block in the tile, in quads
	int2          origin; // of the tile
	float         drawn_scale; // quads of `drawn` per quad of this tile
	Terrain_Tile *drawn;       // the rendered tile: this one, or a more detailed descendant
	int2          drawn_corner; // its offset in this tile, in quads of `drawn`
	Road_Tile    *roads;        // or null
	uint         *covered;      // building footprint mask, or null. See building_tiles.odin.
	int2          first;        // group of 8 x 8 candidates
	float3        base, step_x, step_y, up; // linear approximation of the block at sea level: camera-relative origin, and steps per quad
	uint          shadows;      // bit mask of the shadow cascades to update that it affects
};

struct Forest_Runway {
	float3 center, along, across;
	float2 half_size;
};

struct Forest_List { uint first, capacity; };

struct Draw_Command {
	uint index_count, instance_count, first_index;
	int  vertex_offset;
	uint first_instance;
};

// Vegetation zone, see assets/earth/plants.txt. Only zones that contain the camera.
struct Forest_Area {
	float low, high; // m MSL, elevation range
	uint  ground;
	float chances[MAX_MODELS];
};
static const int MAX_AREAS = 24;

// As in vegetation.odin.
static const uint FOREST = 0, STREETS = 1, SHRUBLAND = 2, GRASSLAND = 3, BARREN = 4, GROUNDS = 5;

// By land cover class, see terrain/cover.odin.
static const uint GROUND_BY_COVER[12] = {
	GROUNDS, FOREST, SHRUBLAND, GRASSLAND, GROUNDS, STREETS, BARREN, GROUNDS, GROUNDS, GRASSLAND, FOREST, GRASSLAND,
};

struct Forest_Data {
	Frame_Constants *frame;
	Forest_Block    *blocks;
	Forest_Runway   *runways;
	Tree_Shape      *shapes;
	Tree            *trees;    // instances of all lists
	Tree_Light      *lights;   // per tree, except for shadow-only instances
	uint            *counts;   // per list
	Draw_Command    *commands;
	Draw_Command    *drafts;   // draw commands without instance_count
	uint            *draft_lists; // list index of each command
	uint             runway_count, command_count;
	float            versions[VERSIONS]; // m, maximum distance per LOD
	float            reach;    // m, draw distance
	float            all;      // m, range with full density. Beyond it the density decreases, compensated by wider trees.
	uint             model_count, area_count;
	uint             ready;    // bit mask of loaded models
	uint             per_quad; // candidates per quad and axis
	uint             across;   // groups of candidates per block and axis
	uint             fallback; // whether forests without an eligible species use all models
	float            tallest;  // m, margin for culling
	float            patches;  // m, size of density variations, or 0
	float            road;     // m, clearance
	float            density[GROUNDS]; // fraction of candidates to evaluate
	float            weight[GROUNDS];  // converts the sum of the weights of all zones to the fraction that remains
	Forest_Area      areas[MAX_AREAS];
	Forest_List      lists[LISTS];
};

struct Forest_Constants {
	Forest_Data *data;
	uint         shadow; // cascade index, or 2 for the main view
};
[[vk::push_constant]] ConstantBuffer<Forest_Constants> constants;

[shader("compute")] [numthreads(64, 1, 1)]
void clear_main(uint3 thread : SV_DispatchThreadID) {
	if (thread.x < LISTS) constants.data->counts[thread.x] = 0;
}

uint hash(uint2 at) {
	uint h = at.x * 0x8DA6B343u + at.y * 0xD8163841u;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h = (h ^ (h >> 12)) * 0x297A2D39u;
	return h ^ (h >> 15);
}

// Next random number, 0 to 1.
float next(inout uint state) {
	state = state * 747796405u + 2891336453u;
	uint word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
	return ((word >> 22) ^ word) / 4294967296.0;
}

// Returns the instance index, or -1 if the list is full.
int add(Forest_Data *d, uint list, Tree tree) {
	uint at;
	InterlockedAdd(d->counts[list], 1, at);
	if (at >= d->lists[list].capacity) return -1;
	d->trees[d->lists[list].first + at] = tree;
	return d->lists[list].first + at;
}

void add_seen(Forest_Data *d, uint list, Tree tree, Tree_Light light) {
	int number = add(d, list, tree);
	if (number >= 0) d->lights[number] = light;
}

bool in_view(Frame_Constants *f, float3 middle, float around) {
	float z = dot(middle, f->forward);
	float x = abs(dot(middle, f->right)) / length(f->right), y = abs(dot(middle, f->up)) / length(f->up);
	return x < z * length(f->right) + around * sqrt(1 + dot(f->right, f->right)) && y < z * length(f->up) + around * sqrt(1 + dot(f->up, f->up));
}

bool in_shadow_map(Frame_Constants *f, uint index, float3 middle, float around) {
	Near_Shadow map  = f->near_shadows->maps[index];
	float3      from = middle - map.center;
	return abs(dot(from, f->near_shadows->right)) <= map.half_size + around && abs(dot(from, f->near_shadows->up)) <= map.half_size + around &&
	       abs(dot(from, f->sun_direction)) < TREE_SHADOW_DEPTH - around;
}

[shader("compute")] [numthreads(8, 8, 1)]
void place_main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
	Forest_Data     *d = constants.data;
	Frame_Constants *f = d->frame;
	Forest_Block    *block = &d->blocks[group.y];
	int  per_quad = d->per_quad;
	int2 place    = (block->first + int2(group.x % d->across, group.x / d->across)) * 8 + int2(thread.xy);

	int2   global = (((block->origin + block->corner) & (PERIOD - 1)) * per_quad + place);
	uint   random = hash(uint2(global));
	float2 at     = block->corner + (place + 0.5 + float2(next(random) - 0.5, next(random) - 0.5) * 0.9) / per_quad;

	// Culling, in order of increasing cost. The distance thins out the plants in a stable order.
	float  order = hash(uint2(global) + 0x5bd1e995u) / 4294967296.0;
	float3 rough = block->base + block->step_x * (at.x - block->corner.x) + block->step_y * (at.y - block->corner.y);
	float  nearest = max(length(rough - block->up * dot(rough, block->up)) - d->tallest, 1);
	if (block->shadows == 0 && (nearest > d->reach || order > d->all / nearest)) return;

	Terrain_Tile *tile = block->tile;
	uint type  = GROUND_BY_COVER[min(cover_type(tile, int2(round(at * 2))), 11)];
	if (type == GROUNDS || (d->density[type] < 1 && next(random) >= d->density[type])) return;

	int2 quad = int2(at);
	float height_near = height_or(tile, quad, 0);
	rough += block->up * height_near;
	float margin = d->tallest + 2 * tile->spacing;
	nearest = max(length(rough) - margin, 1);
	bool needed = nearest < d->reach && order < d->all / nearest && in_view(f, rough, margin);
	for (uint s = 0; s < 2; s++) needed = needed || ((block->shadows & (1u << s)) != 0 && (s == 0 || order < 1.0 / 3) && in_shadow_map(f, s, rough, margin));
	if (!needed) return;

	// Weighted reservoir sampling: each model replaces the current selection with a probability of its weight relative to the running sum.
	uint  model = 0;
	float total = 0, forest_height = height_near + (next(random) - 0.5) * 100;
	for (uint m = 0; m < d->model_count; m++) {
		float chance = 0;
		for (uint a = 0; a < d->area_count; a++) {
			if (d->areas[a].ground != type) continue;
			const float EDGE = 200; // as in vegetation.odin
			chance += d->areas[a].chances[m] * saturate((forest_height - d->areas[a].low) / EDGE + 0.5) * saturate((d->areas[a].high - forest_height) / EDGE + 0.5);
		}
		total += chance;
		if (next(random) * total < chance) model = m;
	}
	if (type != FOREST || d->fallback == 0) {
		if (d->patches > 0) total *= 1 + ground_waves(f, rough, int(d->patches));
		if (next(random) >= total * d->weight[type]) return;
	}
	if (total == 0) model = min(uint(next(random) * d->model_count), d->model_count - 1);
	if ((d->ready >> model & 1) == 0) return; // model is still loading

	if (shore_at(tile, int2(round(at))) < 8) return;
	float4 heights = float4(height_or(tile, quad, -1e9), height_or(tile, quad + int2(1, 0), -1e9), height_or(tile, quad + int2(0, 1), -1e9), height_or(tile, quad + 1, -1e9));
	if (any(heights < -1e8)) return;
	Tile_Place ground = tile_place(tile, at);
	if (ground.detail < 0.5) return;

	float2 slope = float2(heights.y - heights.x + heights.w - heights.z, heights.z - heights.x + heights.w - heights.y) / (2 * tile->spacing);
	float  steep = length(slope);
	if (steep > 0.75 + 0.3 * next(random)) return; // exposed rock

	// On the rendered triangles of the terrain.
	float2 on     = clamp(at * block->drawn_scale - block->drawn_corner, 0, QUADS - 0.001);
	uint   bit    = uint(on.y) / BLOCK_QUADS * (QUADS / BLOCK_QUADS) + uint(on.x) / BLOCK_QUADS;
	Terrain_Tile *drawn = block->drawn;
	if ((drawn->fine_blocks[bit / 32] >> (bit % 32) & 1) == 0) { drawn = tile; on = at; } // the rendered tile has no additional detail here
	int2   low    = int2(on);
	float2 t      = on - low;
	float4 ground_at = float4(height_or(drawn, low, 0), height_or(drawn, low + int2(1, 0), 0), height_or(drawn, low + int2(0, 1), 0), height_or(drawn, low + 1, 0));
	float  height = t.x + t.y < 1 ? ground_at.x + t.x * (ground_at.y - ground_at.x) + t.y * (ground_at.z - ground_at.x)
	                              : ground_at.w + (1 - t.x) * (ground_at.z - ground_at.w) + (1 - t.y) * (ground_at.y - ground_at.w);
	if (block->covered != nullptr) {
		const int SIDE = 1024; // cells per side of the mask
		int2 square = clamp(int2(at * (SIDE / QUADS)), 0, SIDE - 1);
		int  bit    = square.y * SIDE + square.x;
		if ((block->covered[bit / 32] >> (bit % 32) & 1) != 0) return;
	}
	if (block->roads != nullptr && is_on_pavement(block->roads, at, d->road)) return;

	Tree tree;
	tree.position = block->center + ground.position + ground.up * height;

	for (uint i = 0; i < d->runway_count; i++) {
		Forest_Runway r = d->runways[i];
		float3 from = tree.position - r.center;
		if (abs(dot(from, r.along)) < r.half_size.x && abs(dot(from, r.across)) < r.half_size.y) return;
	}

	Tree_Shape shape = d->shapes[model];
	tree.position -= ground.up * min(0.1 + steep * 0.3, shape.half_height * (0.05 + steep * 0.5)); // slightly embedded

	tree.turned = next(random) * 2 * PI;
	tree.height = lerp(0.7, 1.15, next(random));
	tree.width  = tree.height * lerp(0.95, 1.25, next(random));
	float3 normal = normalize(ground.up - (ground.step_x * slope.x + ground.step_y * slope.y) / tile->spacing);
	float  snow   = 0.6 * snow_amount_at(snow_line(f, map_offset(f, tree.position)), height, shade_at(normal, ground.up), ground.up.z, ground_noise(f, tree.position, 1024));
	if (shape.half_height * tree.height < snow * 0.4) return; // buried
	float shade = lerp(0.75, 1.2, next(random));
	tree.kind   = model | uint(snow * 255) << 8 | uint(shade * 128) << 16;

	// Density decreases with distance, in a stable order, and the remaining trees are widened.
	float3 middle    = tree.position + f->local_up * shape.center.z * tree.height;
	float  away      = length(middle);
	float  share     = min(d->all / away, 1) * smoothstep(d->reach, d->reach * 0.8, away);
	float  around    = max(shape.half_height * tree.height, shape.radius * tree.width) * 1.5;

	bool seen = in_view(f, middle, around);
	if (seen && order < share) {
		tree.fade    = saturate((share - order) / 0.08);
		float normal_width = tree.width;
		Tree_Light light = tree_light_at(f, middle);
		tree.width  *= min(sqrt(1 / share), 1.5);
		if (away > d->versions[VERSIONS - 1] * 1.1) {
			add_seen(d, IMPOSTORS, tree, light);
		} else {
			// One LOD, or two during a transition. See `fade_visible`.
			float last = 1; // fraction covered by more detailed LODs
			for (uint v = 0; v <= VERSIONS; v++) {
				float shown = v == VERSIONS ? 0 : saturate((d->versions[v] * 1.1 - away) / (d->versions[v] * 0.2));
				if (v == 0 || last < 1) {
					tree.fade = v == 0 || last == 0 ? 1 : -(1 - last);
					if (v < VERSIONS && shown < 1 && shown > 0) tree.fade = shown;
					bool any_of_it = v == VERSIONS ? last < 1 : shown > 0;
					if (any_of_it) add_seen(d, v == VERSIONS ? IMPOSTORS : model * VERSIONS + v, tree, light);
				}
				if (v < VERSIONS) last = shown;
				if (last == 1) break;
			}
		}
		tree.width = normal_width;
	}

	// Shadow cascades. The larger one contains a third of the trees, widened.
	tree.fade = 1;
	for (uint s = 0; s < 2; s++) {
		if ((block->shadows & (1u << s)) == 0) continue;
		if (s == 1) {
			if (order > 1.0 / 3) break;
			tree.width *= 1.7;
		}
		if (in_shadow_map(f, s, middle, around)) add(d, SHADOWS + s, tree);
	}
}

// Writes the instance counts to the draw commands.
[shader("compute")] [numthreads(64, 1, 1)]
void finish_main(uint3 thread : SV_DispatchThreadID) {
	Forest_Data *d = constants.data;
	if (thread.x >= d->command_count) return;
	uint         list    = d->draft_lists[thread.x];
	Draw_Command command = d->drafts[thread.x];
	command.instance_count = min(d->counts[list], d->lists[list].capacity);
	d->commands[thread.x]  = command;
}

struct Impostor_Varyings {
	float4 position : SV_Position;
	float3 local    : LOCAL;    // model space, relative to the center
	float3 relative : RELATIVE; // camera-relative
	nointerpolation float3 eye : EYE; // camera position in model space
	nointerpolation uint   tree : TREE;
};

/*
Camera-facing impostor quad. For each pixel, the view ray is intersected with the plane of one of the nearest prerendered views, through the center of the
tree.
*/
Impostor_Varyings impostor_vertex(uint index, uint instance, bool from_sun) {
	Forest_Data     *d = constants.data;
	Frame_Constants *f = d->frame;
	uint       number = d->lists[from_sun ? SHADOWS + constants.shadow : IMPOSTORS].first + instance;
	Tree       tree   = d->trees[number];
	Tree_Shape shape  = d->shapes[tree_model(tree)];
	float3     scale  = float3(tree.width, tree.width, tree.height);

	// Inverse of the instance scale, which also affects directions.
	float3 middle = tree.position + tree_to_world(f, tree, shape.center * scale);
	float3 eye    = world_to_tree(f, tree, from_sun ? f->sun_direction * 100000 : -middle) / scale;
	float3 toward = normalize(eye);
	toward = normalize(float3(toward.xy, max(toward.z, 0.02))); // only the upper hemisphere is prerendered

	const float2 CORNERS[4] = { float2(-1, -1), float2(1, -1), float2(1, 1), float2(-1, 1) };
	Tree_View view = view_from(shape, toward);
	float2    at   = CORNERS[index] * view.half_size * 1.05;

	Impostor_Varyings output;
	output.local    = view.right * at.x + view.up * at.y;
	output.relative = middle + tree_to_world(f, tree, output.local * scale);
	output.eye      = eye;
	output.tree     = number;
	if (from_sun) {
		// Moved away from the Sun by a few texels, up to a fraction of its size, as small plants would otherwise shadow themselves.
		float texel  = 2 * f->near_shadows->maps[constants.shadow].half_size / 2048; // as in shadow.slang
		float behind = min(3 * texel, 0.35 * shape.radius * tree.width);
		output.position = near_shadow_position(f, constants.shadow, output.relative - f->sun_direction * behind);
	} else {
		output.position = mul(f->camera, float4(output.relative, 1));
	}
	return output;
}

// Stochastic selection among the four nearest views, which is averaged by TAA.
float2 impostor_uv(Impostor_Varyings input, Tree_Shape shape, float2 random, out float3 toward) {
	float3 eye    = input.eye;
	int2   view   = clamp(int2(floor(view_at(normalize(float3(eye.xy, max(eye.z, 0.02 * length(eye.xy))))) + random)), 0, VIEWS - 1);
	Tree_View v   = view_from(shape, view_direction(view));
	toward = v.toward;
	float3 ray    = normalize(input.local - eye);
	float3 hit    = input.local - ray * dot(input.local, v.toward) / min(dot(ray, v.toward), -0.2);
	return view_uv(view, clamp(float2(dot(hit, v.right), dot(hit, v.up)) / v.half_size, -1.03, 1.03));
}

[shader("vertex")]
Impostor_Varyings vertex_main(uint index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID) { return impostor_vertex(index, instance, false); }

[shader("vertex")]
Impostor_Varyings shadow_vertex(uint index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID) { return impostor_vertex(index, instance, true); }

// Explicit gradients, as adjacent pixels can use different views.
float impostor_mipmap(Impostor_Varyings input, Tree_Shape shape) {
	float pixel = length(ddx(input.local)) + length(ddy(input.local));
	return clamp(log2(pixel / 2 * VIEW_PIXELS / (2 * max(shape.radius, shape.half_height))), 0, 4);
}

[shader("fragment")]
float4 fragment_main(Impostor_Varyings input) : SV_Target {
	Forest_Data     *d = constants.data;
	Frame_Constants *f = d->frame;
	Tree       tree  = d->trees[input.tree];
	Tree_Shape shape = d->shapes[tree_model(tree)];

	float  noise  = moving_noise(f, input.position.xy);
	float  mipmap = impostor_mipmap(input, shape);
	float3 toward; // direction of the view
	float2 uv     = impostor_uv(input, shape, float2(frac(noise + 0.3), frac(noise * 7.3)), toward);
	float4 color  = sample_texture_mipmap(shape.color, Sampler.Linear_Clamp, uv, mipmap);
	// Alpha is the coverage, used as the probability of an opaque pixel.
	if (color.a <= max(noise, 0.02) || !fade_visible(tree.fade, frac(noise + 0.5))) discard;
	float4 other  = sample_texture_mipmap(shape.normal, Sampler.Linear_Clamp, uv, mipmap) / color.a * 2 - 1;
	// Opposing leaf normals can cancel out in the average, in which case the up vector is used.
	if (dot(other.xyz, other.xyz) < 1e-6) other.xyz = float3(0, 0, 1);
	float3 normal = normalize(tree_to_world(f, tree, other.xyz));

	// Reconstructed depth. The plane of the impostor would cause self-shadowing.
	float3 leaf = input.relative + tree_to_world(f, tree, toward * clamp(other.w, -1, 1) * deepest(shape) * float3(tree.width, tree.width, tree.height));
	color.rgb = with_snow(color.rgb / color.a * tree_shade(tree), tree_snow(tree), dot(normal, f->local_up));
	return stored(f, tree_light(f, d->lights[input.tree], color.rgb, leaf, normal, 1, true));
}

[shader("fragment")]
void shadow_fragment(Impostor_Varyings input) {
	Forest_Data *d = constants.data;
	Tree_Shape shape = d->shapes[tree_model(d->trees[input.tree])];
	float3 toward;
	float2 uv = impostor_uv(input, shape, 0.5, toward);
	if (sample_texture_mipmap(shape.color, Sampler.Linear_Clamp, uv, impostor_mipmap(input, shape)).a < 0.35) discard;
}
