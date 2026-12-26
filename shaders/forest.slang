/*
Forests. Nobody has a list of all trees, but we know where there is forest, every 10 m. So for each part of the ground near us, a compute shader
looks at all places where a tree could be, and decides if there is one, which, how large, and how much detail it needs. It's always the same
tree, as the random numbers come from its place on the Earth, so nothing has to be stored.

The results are lists of trees: for each version of each model, and one with those that are far enough to be only an image. How long they are
becomes a command for the graphics card ("indirect drawing"), so the CPU never knows how many trees there are.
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
static const int PER_QUAD    = 3;  // places for trees, both ways: one every 6.4 m
static const int PLACES      = BLOCK_QUADS * PER_QUAD;
static const int PERIOD      = 4096; // UNIT_PERIOD in ground.odin
static const int VERSIONS    = 3;
static const int MAX_MODELS  = 16;
static const float TREE_SHADOW_DEPTH = 3000; // m, as in forests.odin

// Lists: the versions of each model, and then
static const uint IMPOSTORS = MAX_MODELS * VERSIONS, SHADOWS = IMPOSTORS + 1, LISTS = SHADOWS + 2;

// Everything from here must match forests.odin.
struct Forest_Block {
	Terrain_Tile *tile;
	float3        center; // of the tile, relative to the camera
	int2          corner; // of this block in it, in quads
	int2          origin; // of the tile
	float         drawn_scale; // how many quads of `drawn` one of ours is
	Terrain_Tile *drawn;       // what we see there: the same tile, or a part of it with more detail
	int2          drawn_corner; // where that starts in ours, in its quads
	Road_Tile    *roads;        // or null
	uint         *covered;      // where there are buildings, or null. See building_tiles.odin.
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

// Which plants grow in a part of the Earth, see assets/earth/plants.txt. Only those that we are in.
struct Forest_Area {
	float low, high; // m above the sea
	uint  town;      // it's about trees in towns, and not in forests
	float chances[MAX_MODELS];
};
static const int MAX_AREAS = 12;

struct Forest_Data {
	Frame_Constants *frame;
	Forest_Block    *blocks;
	Forest_Runway   *runways;
	Tree_Shape      *shapes;
	Tree            *trees;    // all lists
	Tree_Light      *lights;   // of each tree, without those that are only for shadows
	uint            *counts;   // of each list
	Draw_Command    *commands;
	Draw_Command    *drafts;   // the same without instance_count
	uint            *draft_lists; // which list each command is for
	uint             runway_count, command_count;
	float            versions[VERSIONS]; // m, how far away each is used
	float            reach;    // m, further away there are none
	float            all;      // m, up to where all trees are there. Further away there are fewer and fewer, but wider ones.
	uint             new_shadows; // bits, which of both to make
	uint             model_count, area_count;
	uint             ready;    // bits, which models are in memory
	Forest_Area      areas[MAX_AREAS];
	Forest_List      lists[LISTS];
};

struct Forest_Constants {
	Forest_Data *data;
	uint         shadow; // which map to draw to, or 2 for the screen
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

// The next random number from 0 to 1.
float next(inout uint state) {
	state = state * 747796405u + 2891336453u;
	uint word = ((state >> ((state >> 28) + 4)) ^ state) * 277803737u;
	return ((word >> 22) ^ word) / 4294967296.0;
}

// Returns its number, or -1 if the list is full.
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

[shader("compute")] [numthreads(8, 8, 1)]
void place_main(uint3 group : SV_GroupID, uint3 thread : SV_GroupThreadID) {
	Forest_Data     *d = constants.data;
	Frame_Constants *f = d->frame;
	Forest_Block    *block = &d->blocks[group.y];
	const int GROUPS   = PLACES / 8;
	int2 place = int2(group.x % GROUPS, group.x / GROUPS) * 8 + int2(thread.xy);

	int2   global = (((block->origin + block->corner) & (PERIOD - 1)) * PER_QUAD + place);
	uint   random = hash(uint2(global));
	float2 at     = block->corner + (place + 0.5 + float2(next(random) - 0.5, next(random) - 0.5) * 0.9) / PER_QUAD;

	Terrain_Tile *tile = block->tile;
	uint cover = cover_type(tile, int2(round(at * 2)));
	bool town  = cover == TOWN;
	if (cover != TREES && cover != MANGROVES && !(town && next(random) < 0.02)) return;

	int2 quad = int2(at);
	if (shore_at(tile, int2(round(at))) < 8) return;
	float4 heights = float4(height_or(tile, quad, -1e9), height_or(tile, quad + int2(1, 0), -1e9), height_or(tile, quad + int2(0, 1), -1e9), height_or(tile, quad + 1, -1e9));
	if (any(heights < -1e8)) return;
	float2 slope = float2(heights.y - heights.x + heights.w - heights.z, heights.z - heights.x + heights.w - heights.y) / (2 * tile->spacing);
	float  steep = length(slope);
	if (steep > 0.75 + 0.3 * next(random)) return; // there is rock

	// On the same two triangles as the ground, and a bit into it.
	float2 on     = clamp(at * block->drawn_scale - block->drawn_corner, 0, QUADS - 0.001);
	uint   bit    = uint(on.y) / BLOCK_QUADS * (QUADS / BLOCK_QUADS) + uint(on.x) / BLOCK_QUADS;
	Terrain_Tile *drawn = block->drawn;
	if ((drawn->fine_blocks[bit / 32] >> (bit % 32) & 1) == 0) { drawn = tile; on = at; } // that is what we see there
	int2   low    = int2(on);
	float2 t      = on - low;
	float4 ground_at = float4(height_or(drawn, low, 0), height_or(drawn, low + int2(1, 0), 0), height_or(drawn, low + int2(0, 1), 0), height_or(drawn, low + 1, 0));
	float  height = t.x + t.y < 1 ? ground_at.x + t.x * (ground_at.y - ground_at.x) + t.y * (ground_at.z - ground_at.x)
	                              : ground_at.w + (1 - t.x) * (ground_at.z - ground_at.w) + (1 - t.y) * (ground_at.y - ground_at.w);
	Tile_Place ground = tile_place(tile, at);
	if (ground.detail < 0.5) return;
	if (block->covered != nullptr) {
		const int SIDE = 1024; // squares
		int2 square = clamp(int2(at * (SIDE / QUADS)), 0, SIDE - 1);
		int  bit    = square.y * SIDE + square.x;
		if ((block->covered[bit / 32] >> (bit % 32) & 1) != 0) return;
	}
	if (block->roads != nullptr && is_on_road(block->roads, at, 2.5)) return;

	Tree tree;
	tree.position = block->center + ground.position + ground.up * (height - 0.1 - steep * 0.3);

	for (uint i = 0; i < d->runway_count; i++) {
		Forest_Runway r = d->runways[i];
		float3 from = tree.position - r.center;
		if (abs(dot(from, r.along)) < r.half_size.x && abs(dot(from, r.across)) < r.half_size.y) return;
	}

	// Every model has a chance to be here. If we keep each one with its part of the sum so far, all of them are as likely as they should be.
	uint  model = 0;
	float total = 0, forest_height = height + (next(random) - 0.5) * 100;
	for (uint m = 0; m < d->model_count; m++) {
		float chance = 0;
		for (uint a = 0; a < d->area_count; a++) {
			if ((d->areas[a].town != 0) != town) continue;
			const float EDGE = 200; // as in vegetation.odin
			chance += d->areas[a].chances[m] * saturate((forest_height - d->areas[a].low) / EDGE + 0.5) * saturate((d->areas[a].high - forest_height) / EDGE + 0.5);
		}
		total += chance;
		if (next(random) * total < chance) model = m;
	}
	if (town && next(random) >= total / d->model_count * 2) return;
	if (total == 0) model = min(uint(next(random) * d->model_count), d->model_count - 1);
	if ((d->ready >> model & 1) == 0) return; // it will be soon

	tree.turned = next(random) * 2 * PI;
	tree.height = lerp(0.7, 1.15, next(random));
	tree.width  = tree.height * lerp(0.95, 1.25, next(random));
	float3 normal = normalize(ground.up - (ground.step_x * slope.x + ground.step_y * slope.y) / tile->spacing);
	float  snow   = 0.6 * snow_amount_at(snow_line(f, map_offset(f, tree.position)), height, shade_at(normal, ground.up), ground.up.z, ground_noise(f, tree.position, 1024));
	float shade = lerp(0.75, 1.2, next(random));
	tree.kind   = model | uint(snow * 255) << 8 | uint(shade * 128) << 16;

	// The further away, the fewer trees. Always the same ones disappear first, and what stays gets wider.
	Tree_Shape shape = d->shapes[model];
	float3 middle    = tree.position + f->local_up * shape.center.z * tree.height;
	float  away      = length(middle);
	float  order     = next(random);
	float  share     = min(d->all / away, 1) * smoothstep(d->reach, d->reach * 0.8, away);
	float  around    = max(shape.half_height * tree.height, shape.radius * tree.width) * 1.5;

	// Is it on the screen?
	float z = dot(middle, f->forward);
	float x = abs(dot(middle, f->right)) / length(f->right), y = abs(dot(middle, f->up)) / length(f->up);
	bool  seen = x < z * length(f->right) + around * sqrt(1 + dot(f->right, f->right)) && y < z * length(f->up) + around * sqrt(1 + dot(f->up, f->up));
	if (seen && order < share) {
		tree.fade    = saturate((share - order) / 0.08);
		float normal_width = tree.width;
		Tree_Light light = tree_light_at(f, middle);
		tree.width  *= min(sqrt(1 / share), 1.5);
		if (away > d->versions[VERSIONS - 1] * 1.1) {
			add_seen(d, IMPOSTORS, tree, light);
		} else {
			// In one version, or in two while it changes. See `fade_visible`.
			float last = 1; // how much of it the more detailed versions show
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

	// And in the shadow maps? The larger one has only a third of them, but wider.
	tree.fade = 1;
	for (uint s = 0; s < 2; s++) {
		if ((d->new_shadows & (1u << s)) == 0) continue;
		if (s == 1) {
			if (order > 1.0 / 3) break;
			tree.width *= 1.7;
		}
		Near_Shadow map  = f->near_shadows->maps[s];
		float3      from = middle - map.center;
		if (abs(dot(from, f->near_shadows->right)) > map.half_size + around || abs(dot(from, f->near_shadows->up)) > map.half_size + around) continue;
		if (abs(dot(from, f->sun_direction)) < TREE_SHADOW_DEPTH - around) add(d, SHADOWS + s, tree);
	}
}

// Now that we know how long the lists are.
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
	float3 local    : LOCAL;    // in the model, from its center
	float3 relative : RELATIVE; // to the camera
	nointerpolation float3 eye : EYE; // where we look from, in the model
	nointerpolation uint   tree : TREE;
};

/*
A square that faces us. It has no thickness, but each pixel finds out where it would be in the image from one of the closest directions, as
if that image stood in the middle of the tree.
*/
Impostor_Varyings impostor_vertex(uint index, uint instance, bool from_sun) {
	Forest_Data     *d = constants.data;
	Frame_Constants *f = d->frame;
	uint       number = d->lists[from_sun ? SHADOWS + constants.shadow : IMPOSTORS].first + instance;
	Tree       tree   = d->trees[number];
	Tree_Shape shape  = d->shapes[tree_model(tree)];
	float3     scale  = float3(tree.width, tree.width, tree.height);

	// In the model everything has its original size, so directions change too.
	float3 middle = tree.position + tree_to_world(f, tree, shape.center * scale);
	float3 eye    = world_to_tree(f, tree, from_sun ? f->sun_direction * 100000 : -middle) / scale;
	float3 toward = normalize(eye);
	toward = normalize(float3(toward.xy, max(toward.z, 0.02))); // there are no images from below

	const float2 CORNERS[4] = { float2(-1, -1), float2(1, -1), float2(1, 1), float2(-1, 1) };
	Tree_View view = view_from(shape, toward);
	float2    at   = CORNERS[index] * view.half_size * 1.05;

	Impostor_Varyings output;
	output.local    = view.right * at.x + view.up * at.y;
	output.relative = middle + tree_to_world(f, tree, output.local * scale);
	output.eye      = eye;
	output.tree     = number;
	if (from_sun) {
		output.position = near_shadow_position(f, constants.shadow, output.relative);
	} else {
		output.position = mul(f->camera, float4(output.relative, 1));
	}
	return output;
}

// Where to look in the images. Random between the four closest, which becomes a mix over a few frames.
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

// Neighboring pixels can use different images, so the GPU can't work out which mipmap to use.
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
	float3 toward; // the direction of the image
	float2 uv     = impostor_uv(input, shape, float2(frac(noise + 0.3), frac(noise * 7.3)), toward);
	float4 color  = sample_texture_mipmap(shape.color, Sampler.Linear_Clamp, uv, mipmap);
	// Alpha is how much of the pixel is covered, so make it solid that often.
	if (color.a <= max(noise, 0.02) || !fade_visible(tree.fade, frac(noise + 0.5))) discard;
	float4 other  = sample_texture_mipmap(shape.normal, Sampler.Linear_Clamp, uv, mipmap) / color.a * 2 - 1;
	// Leaves that face opposite ways can add up to exactly nothing, which has no direction. Those face up.
	if (dot(other.xyz, other.xyz) < 1e-6) other.xyz = float3(0, 0, 1);
	float3 normal = normalize(tree_to_world(f, tree, other.xyz));

	// Where the leaf really is. In the plane of the image, half of the tree would be in its own shadow.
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
