package truenorth

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"
import "terrain"
import "vegetation"

/*
GPU-driven vegetation, placed by land cover class, see shaders/forest.slang. The CPU selects candidate terrain blocks, evaluates which species occur in
the region, streams their models, and bakes their impostors.

There is one layer per plant size, with its own density and draw distance. Models are assigned to layers by tag.
*/
Forest_Renderer :: struct {
	device:           ^gpu.Device,
	clear_pipeline:   gpu.Pipeline,
	place_pipeline:   gpu.Pipeline,
	finish_pipeline:  gpu.Pipeline,
	tree_pipeline:    gpu.Pipeline,
	impostor_pipeline: gpu.Pipeline,
	shadow_pipeline:  gpu.Pipeline,
	bake_pipeline:    gpu.Pipeline,
	bake_depth:       gpu.Texture,

	square:           gpu.Buffer, // indices
	plants:           []u8, // backing storage of `areas`
	areas:            []vegetation.Area, // species distribution, see package vegetation

	layers:           [Plant_Size]Forest_Layer,
	drawn:            bool, // there are draws in this frame
}

Forest_Layer :: struct {
	kinds:            [dynamic]Tree_Kind,
	trees:            gpu.Buffer, // Tree, for all lists
	lights:           gpu.Buffer, // Tree_Light, for the visible trees
	counts:           gpu.Buffer, // length of each list
	commands:         gpu.Buffer, // gpu.Indirect_Draw
	buffers:          [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Forest_Memory

	drawn:            bool, // likewise for this layer
}

Tree_Kind :: struct {
	model:         int, // index into Models
	last_used:     f64,
	has_images:    bool,
	drawn:         bool, // used in this frame, so its model and impostors must be resident
	shape:         Tree_Shape,
	color, normal: gpu.Texture, // octahedral impostor atlas
}

Plant_Size :: enum { Tree, Shrub, Herb }

/*
Distances are in meters. The coarsest mesh has about as many triangles as covered pixels, and beyond it an impostor is indistinguishable.

Full density up to `all`. Beyond it the screen-space density is constant: the fraction of plants halves with each doubling of the distance.
*/
Layer_Options :: struct {
	tag:        string,     // of the models
	per_quad:   int,        // candidate positions per terrain quad of 19 m and axis
	versions:   [3]f64,     // maximum distance per LOD
	all, reach: f64,
	impostors:  int,        // capacity
	shadows:    [2]int,     // capacity per cascade, or 0 for none
	density:    [vegetation.Ground]f32, // fraction of the candidates
	fallback:   bool,       // forests without an eligible species use all models, and the weights of zones are relative to each other. Otherwise they are
	                        // the fraction of the candidates.
	tallest:    f32,        // margin for culling
	patches:    f32,        // size of density variations, or 0 for none
	runway:     [2]f64,     // clearance beyond the ends and sides of runways
	road:       f32,        // likewise for the sides of roads and aprons
}

@(rodata)
LAYERS := [Plant_Size]Layer_Options{
	.Tree  = {
		tag = "tree", per_quad = 3, versions = {35, 80, 170}, all = 700, reach = FOREST_REACH, impostors = 200_000, shadows = {64_000, 150_000},
		density = {.Forest = 1, .Town = 0.02, .Shrubs = 0, .Grass = 0, .Bare = 0}, fallback = true, tallest = 25, runway = {250, 50}, road = 2.5,
	},
	.Shrub = {
		tag = "shrub", per_quad = 8, versions = {8, 20, 45}, all = 200, reach = 800, impostors = 80_000, shadows = {32_000, 60_000},
		density = {.Forest = 1, .Town = 1, .Shrubs = 1, .Grass = 1, .Bare = 1}, tallest = 4, patches = 32, runway = {150, 75}, road = 1.5,
	},
	.Herb  = {
		tag = "herb", per_quad = 24, versions = {3, 7, 15}, all = 35, reach = 80, impostors = 40_000,
		density = {.Forest = 1, .Town = 1, .Shrubs = 1, .Grass = 1, .Bare = 1}, tallest = 1.5, patches = 8, runway = {60, 8}, road = 0.3,
	},
}
FOREST_REACH      :: 4000.0

TREE_SHADOWS      :: 2      // only in the nearest cascades of near_shadows.odin
TREE_SHADOW_DEPTH :: 3000.0 // m, along the light direction. Must match forest.slang.

// Must match trees.slang and forest.slang.
@(private="file") VIEWS          :: 8
@(private="file") VIEW_PIXELS    :: 128
@(private="file") VIEW_MIPMAPS   :: 5
@(private="file") IMAGES_SIZE    :: [2]int{VIEWS * VIEW_PIXELS, VIEWS * VIEW_PIXELS}
@(private="file") VERSIONS       :: 3
MAX_KINDS                         :: 16
@(private="file") MAX_AREAS      :: 24
@(private="file") IMPOSTORS      :: MAX_KINDS * VERSIONS
@(private="file") SHADOWS        :: IMPOSTORS + 1
@(private="file") LISTS          :: SHADOWS + 2
@(private="file") MAX_BLOCKS     :: 512
@(private="file") MAX_RUNWAYS    :: 32
@(private="file") MAX_COMMANDS   :: 256
@(private="file") MOST_NEAR      :: 4096 // trees, per LOD of each model

// From here on, must match the structs of the same name in the shaders.
Tree :: struct {
	position: [3]f32,
	turned:   f32,
	width:    f32,
	height:   f32,
	fade:     f32,
	kind:     u32,
}

Tree_Light :: struct {
	sun, moon, sky, reflected: [3]f32,
	lamps, beams:              [2][3]f32,
	air:                       [2][3]f32,
}

Tree_Shape :: struct {
	center:        [3]f32,
	radius:        f32,
	half_height:   f32,
	color, normal: u32,
}

Forest_Block :: struct {
	tile:   gpu.Address,
	center: [3]f32,
	corner: [2]i32,
	origin: [2]i32,
	drawn_scale: f32,
	drawn:       gpu.Address,
	drawn_corner: [2]i32,
	roads:        gpu.Address,
	covered:      gpu.Address,
	first:        [2]i32,
	base:         [3]f32,
	step_x:       [3]f32,
	step_y:       [3]f32,
	up:           [3]f32,
	shadows:      u32, // bitmask of the shadow cascades to update that it affects
}

Forest_Runway :: struct {
	center, along, across: [3]f32,
	half_size:             [2]f32,
}

Forest_Area :: struct {
	low, high: f32,
	ground:    u32,
	chances:   [MAX_KINDS]f32,
}

Forest_Data :: struct {
	frame:         gpu.Address,
	blocks:        gpu.Address,
	runways:       gpu.Address,
	shapes:        gpu.Address,
	trees:         gpu.Address,
	lights:        gpu.Address,
	counts:        gpu.Address,
	commands:      gpu.Address,
	drafts:        gpu.Address,
	draft_lists:   gpu.Address,
	runway_count:  u32,
	command_count: u32,
	versions:      [VERSIONS]f32,
	reach:         f32,
	all:           f32,
	model_count:   u32,
	area_count:    u32,
	ready:         u32, // bitmask of resident models
	per_quad:      u32,
	across:        u32,
	fallback:      b32,
	tallest:       f32,
	patches:       f32,
	road:          f32,
	density:       [len(vegetation.Ground)]f32,
	weight:        [len(vegetation.Ground)]f32,
	areas:         [MAX_AREAS]Forest_Area,
	lists:         [LISTS]struct { first, capacity: u32 },
}

Forest_Constants :: struct {
	data:   gpu.Address,
	shadow: u32,
	_:      u32,
}

Bake_Constants :: struct {
	vertices:        gpu.Address,
	shape:           gpu.Address,
	low, size:       [3]f32,
	uv_low, uv_size: [2]f32,
	color:           u32,
	cut:             f32,
	view:            [2]i32,
}

@(private="file")
Forest_Memory :: struct {
	data:        Forest_Data,
	blocks:      [MAX_BLOCKS]Forest_Block,
	runways:     [MAX_RUNWAYS]Forest_Runway,
	shapes:      [MAX_KINDS]Tree_Shape,
	drafts:      [MAX_COMMANDS]gpu.Indirect_Draw,
	draft_lists: [MAX_COMMANDS]u32,
}

forests_create :: proc(f: ^Forest_Renderer, device: ^gpu.Device, models: ^Models) -> gpu.Error {
	f.device = device
	shader       := #load("build/shaders/forest.spv", []u32)
	model_shader := #load("build/shaders/model.spv", []u32)
	f.clear_pipeline  = gpu.compute_pipeline_create(device, shader, "clear_main")  or_return
	f.place_pipeline  = gpu.compute_pipeline_create(device, shader, "place_main")  or_return
	f.finish_pipeline = gpu.compute_pipeline_create(device, shader, "finish_main") or_return
	desc := gpu.Pipeline_Desc{
		shader        = shader,
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
	}
	f.impostor_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry, desc.fragment_entry, desc.color_formats = "shadow_vertex", "shadow_fragment", {}
	f.shadow_pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry, desc.fragment_entry, desc.color_formats, desc.shader = "tree_vertex", "tree_fragment", {WORLD_FORMAT}, model_shader
	f.tree_pipeline = gpu.pipeline_create(device, desc) or_return

	f.bake_pipeline = gpu.pipeline_create(device, {
		shader         = model_shader,
		vertex_entry   = "bake_vertex",
		fragment_entry = "bake_fragment",
		color_formats  = {.RGBA8_Srgb, .RGBA8_Unorm},
		depth_format   = .D32_Float,
		depth_compare  = .Greater,
		depth_write    = true,
	}) or_return
	f.bake_depth = gpu.texture_create(device, {size = IMAGES_SIZE, format = .D32_Float}) or_return

	forests_read_plants(f)
	forests_find(f, models)

	f.square = gpu.buffer_create_from(device, []u32{0, 1, 2, 0, 2, 3}) or_return
	for &layer, size in f.layers {
		options := &LAYERS[size]
		total   := IMPOSTORS * MOST_NEAR + options.impostors
		layer.lights   = gpu.buffer_create(device, total * size_of(Tree_Light), gpu_only = true) or_return
		for most in options.shadows { total += most }
		layer.trees    = gpu.buffer_create(device, total * size_of(Tree), gpu_only = true) or_return
		layer.counts   = gpu.buffer_create(device, LISTS * size_of(u32), gpu_only = true) or_return
		layer.commands = gpu.buffer_create(device, MAX_COMMANDS * size_of(gpu.Indirect_Draw), gpu_only = true) or_return
		for &buffer in layer.buffers { buffer = gpu.buffer_create(device, size_of(Forest_Memory)) or_return }
	}
	return nil
}

// Call again when the file changes.
forests_read_plants :: proc(f: ^Forest_Renderer) {
	delete(f.areas)
	delete(f.plants)
	wrong_line: int
	f.plants, _ = asset_read("earth/plants.txt", "species distribution disabled")
	f.areas, wrong_line = vegetation.parse(string(f.plants))
	if wrong_line != 0 { log.errorf("Syntax error in data/earth/plants.txt, line %d: species distribution disabled", wrong_line) }
}

// Collects the plant models. Call again when the packs change. The GPU must no longer use the previous ones.
forests_find :: proc(f: ^Forest_Renderer, models: ^Models) {
	for &layer, size in f.layers {
		for kind in layer.kinds {
			if !kind.has_images { continue }
			gpu.texture_destroy(f.device, kind.color)
			gpu.texture_destroy(f.device, kind.normal)
		}
		clear(&layer.kinds)
		tag := LAYERS[size].tag
		for model, i in models.list {
			if !vegetation.has_tag(model.tags, tag) { continue }
			if len(layer.kinds) == MAX_KINDS {
				log.warnf("At most %d models with the tag %q are supported", MAX_KINDS, tag)
				break
			}
			append(&layer.kinds, Tree_Kind{model = i})
		}
		if len(layer.kinds) == 0 { log.warnf("No model in data/packs has the tag %q", tag) }
	}
}

forests_destroy :: proc(f: ^Forest_Renderer) {
	for layer in f.layers { delete(layer.kinds) }
	delete(f.areas)
	delete(f.plants)
}

// Species candidates at the camera. Elevation limits are evaluated in the shader, as mountains span several climate zones.
@(private="file")
forest_areas :: proc(f: ^Forest_Renderer, layer: ^Forest_Layer, options: ^Layer_Options, models: ^Models, data: ^Forest_Data, at: earth.Location) {
	data.model_count = u32(len(layer.kinds))
	totals: [vegetation.Ground]f32
	for area in f.areas {
		amount := vegetation.amount(area, math.to_degrees(at.latitude), math.to_degrees(at.longitude))
		if amount == 0 || options.density[area.ground] == 0 || data.area_count == MAX_AREAS { continue }
		fits: bit_set[0..<MAX_KINDS]
		for kind, i in layer.kinds {
			model := &models.list[kind.model]
			if load_state(&model.state) != .Failed && vegetation.matches(area.tags, model.tags) { fits += {i} }
		}
		if fits == {} { continue }
		chance := f32(area.chance * amount)
		totals[area.ground] += chance
		to := &data.areas[data.area_count]
		to^ = {low = f32(area.low) if area.low > 0 else -1000, high = f32(area.high), ground = u32(area.ground)}
		for i in fits { to.chances[i] = chance if options.fallback else chance / f32(card(fits)) }
		data.area_count += 1
	}
	for total, ground in totals {
		if options.fallback {
			data.density[ground] = options.density[ground]
			data.weight[ground]  = 2 / f32(data.model_count)
		} else {
			// Rejects most of the candidates before the evaluation of the zones. The factor of 2 is the maximum of the patches.
			data.density[ground] = min(options.density[ground] * total * 2, 1)
			data.weight[ground]  = options.density[ground] / max(data.density[ground], 1e-6)
		}
	}
}

// Bitmask of the species that occur at any elevation here.
@(private="file")
forest_wanted :: proc(data: ^Forest_Data) -> (wanted: u32) {
	STEP, HIGHEST :: 100, 4500 // m. Above any tree line on Earth.
	for height := f32(0); height <= HIGHEST; height += STEP {
		in_forest: u32
		for &area in data.areas[:data.area_count] {
			if height < area.low - vegetation.EDGE_HEIGHT || height > area.high + vegetation.EDGE_HEIGHT { continue }
			for chance, i in area.chances {
				if chance == 0 { continue }
				wanted |= 1 << uint(i)
				if area.ground == u32(vegetation.Ground.Forest) && height >= area.low && height <= area.high { in_forest |= 1 << uint(i) }
			}
		}
		if in_forest == 0 && data.fallback { return 1 << data.model_count - 1 } // without a matching species, the shader selects from all of them
	}
	return
}

// Streams tree models in and out. The shader leaves placements of non-resident models empty.
@(private="file")
forest_load :: proc(
	f: ^Forest_Renderer, layer: ^Forest_Layer, models: ^Models, cmd: ^gpu.Command_Buffer, wanted: u32, memory: ^Forest_Memory, shapes: gpu.Address, baked: ^bool,
) -> (ready: u32) {
	for &kind, i in layer.kinds {
		kind.drawn = false
		if wanted & (1 << uint(i)) == 0 {
			if kind.has_images && models.now - kind.last_used > KEEP_UNUSED {
				gpu.texture_destroy(f.device, kind.color)
				gpu.texture_destroy(f.device, kind.normal)
				kind.has_images = false
			}
			continue
		}
		kind.last_used = models.now
		if model_use(models, kind.model) != .Ready { continue }
		if !kind.has_images {
			if baked^ { continue } // one per frame, to limit the frame time
			baked^ = true
			if err := forest_images_create(f, &kind, models.list[kind.model]); err != nil {
				log.errorf("Cannot bake impostors for %s: %v", models.list[kind.model].name, err)
				models.list[kind.model].state = .Failed
				continue
			}
			memory.shapes[i] = kind.shape
			forest_images_draw(f, models, cmd, kind, shapes + gpu.Address(i * size_of(Tree_Shape)))
			kind.has_images = true
		}
		memory.shapes[i] = kind.shape
		kind.drawn = true
		ready |= 1 << uint(i)
	}
	return
}

@(private="file")
forest_images_create :: proc(f: ^Forest_Renderer, kind: ^Tree_Kind, model: Model) -> (err: gpu.Error) {
	kind.color = gpu.texture_create(f.device, {size = IMAGES_SIZE, format = .RGBA8_Srgb,  mipmaps = VIEW_MIPMAPS}) or_return
	kind.normal, err = gpu.texture_create(f.device, {size = IMAGES_SIZE, format = .RGBA8_Unorm, mipmaps = VIEW_MIPMAPS})
	if err != nil {
		gpu.texture_destroy(f.device, kind.color)
		return
	}
	kind.shape = {
		center      = model.low + model.size / 2,
		radius      = model.radius,
		half_height = model.size.z / 2,
		color       = gpu.texture_index(f.device, kind.color),
		normal      = gpu.texture_index(f.device, kind.normal),
	}
	return
}

// Generates the instance lists for `forests_draw_shadow` and `forests_draw`. `scale` applies to all distances.
forests_update :: proc(
	f: ^Forest_Renderer, models: ^Models, ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address,
	camera: Camera, shadows: ^Near_Shadow_Maps, scale: f64,
) {
	f.drawn = false
	baked: bool
	for &layer, size in f.layers {
		layer_update(f, &layer, &LAYERS[size], models, ground, frame, frame_address, camera, shadows, scale, &baked)
		f.drawn ||= layer.drawn
	}
}

@(private="file")
layer_update :: proc(
	f: ^Forest_Renderer, layer: ^Forest_Layer, options: ^Layer_Options, models: ^Models, ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address,
	camera: Camera, shadows: ^Near_Shadow_Maps, scale: f64, baked: ^bool,
) {
	cmd     := frame.cmd
	reach   := options.reach * scale
	buffer  := layer.buffers[frame.index]
	address := gpu.buffer_address(f.device, buffer)
	memory  := (^Forest_Memory)(raw_data(gpu.buffer_bytes(f.device, buffer)))
	data: Forest_Data
	layer.drawn = false
	defer mem.copy_non_overlapping(&memory.data, &data, size_of(data))
	if len(layer.kinds) == 0 { return }

	data.reach    = f32(reach)
	data.per_quad = u32(options.per_quad)
	data.fallback = b32(options.fallback)
	data.tallest  = options.tallest
	data.patches  = options.patches
	data.road     = options.road
	location     := earth.location(camera.position)
	farthest     := reach

	if options.shadows != 0 { farthest = max(farthest, TREE_SHADOW_DEPTH * 1.5) }

	// Only the candidates around the camera are evaluated, in groups of 8 x 8.
	smallest := 0.7 * terrain.level_spacing(UNIT_LEVEL) // m, lower bound of the size of a quad
	groups := BLOCK_QUADS * options.per_quad / 8 // per block and axis
	across := min(int(2 * reach * f64(options.per_quad) / (8 * smallest)) + 2, groups)
	data.across = u32(across)

	// Candidate blocks.
	blocks := 0
	planes := view_planes(camera, aspect_ratio(frame.size))
	draws: for draw in ground.draws {
		// Refined tiles only provide terrain height. Placement is seeded by the ancestor tile, so that trees are stable across LOD changes.
		drawn := ground.slots[draw.slot].tile
		if drawn.level < UNIT_LEVEL || draw.distance - ground.slots[draw.slot].quadrants[draw.quadrant].radius > farthest { continue }
		levels := uint(drawn.level - UNIT_LEVEL)
		size   := 1 << levels // scale between quads of the ancestor and of `drawn`
		tile   := terrain.Tile{drawn.face, UNIT_LEVEL, drawn.x >> levels, drawn.y >> levels}
		slot   := &ground.slots[ground.loaded[tile] or_continue] // always resident, as the traversal passed through it
		at     := terrain.tile_sample(tile, location) // of the camera, in quads
		drawn_corner := [2]int{int(drawn.x), int(drawn.y)} * terrain.QUADS - [2]int{int(tile.x), int(tile.y)} * terrain.QUADS * size
		part         := drawn_corner + [2]int{draw.quadrant % 2, draw.quadrant / 2} * QUADRANT_QUADS
		for i in 0..<4 * QUADRANT_BLOCKS {
			corner := block_corner(i)
			inside := corner * size - part
			if inside.x < 0 || inside.y < 0 || inside.x >= QUADRANT_QUADS || inside.y >= QUADRANT_QUADS { continue }
			around := slot.blocks[i]
			around.radius += f64(options.tallest)
			// The bounding sphere is large relative to the reach of small plants, so the horizontal distance to the block is also tested.
			outside := linalg.max(linalg.abs(at - linalg.to_f64(corner) - BLOCK_QUADS / 2) - BLOCK_QUADS / 2, [2]f64{})
			needed  := linalg.length(outside) * smallest < reach && linalg.distance(around.center, camera.position) - around.radius < reach &&
				visible(around, camera.position, planes)
			casts: u32
			for s in shadows.redraw {
				if s < TREE_SHADOWS && options.shadows[s] > 0 && near_shadows_reach(shadows, s, around, TREE_SHADOW_DEPTH) { casts |= 1 << uint(s) }
			}
			needed ||= casts != 0
			if !needed { continue }
			point :: proc(tile: terrain.Tile, corner: [2]int) -> [3]f64 { // at sea level
				return earth.position(terrain.tile_location(tile, {f64(corner.x), f64(corner.y)}))
			}
			base  := point(tile, corner)
			first := linalg.to_int((at - linalg.to_f64(corner)) * f64(options.per_quad) / 8) - across / 2
			if blocks == MAX_BLOCKS { break draws } // draws are sorted front to back
			memory.blocks[blocks] = {
				tile   = tile_address(ground, ground.loaded[tile]),
				center = vec3_f32(slot.center - camera.position),
				corner = {i32(corner.x), i32(corner.y)},
				origin = {i32(int(slot.tile.x) * terrain.QUADS % UNIT_PERIOD), i32(int(slot.tile.y) * terrain.QUADS % UNIT_PERIOD)},
				drawn        = tile_address(ground, draw.slot),
				drawn_corner = {i32(drawn_corner.x), i32(drawn_corner.y)},
				drawn_scale  = f32(size),
				roads        = roads_address(ground, ground.loaded[tile]),
				covered      = covered_address(ground, ground.loaded[tile]),
				first        = {i32(clamp(first.x, 0, groups - across)), i32(clamp(first.y, 0, groups - across))},
				base         = vec3_f32(base - camera.position),
				step_x       = vec3_f32((point(tile, corner + {BLOCK_QUADS, 0}) - base) / BLOCK_QUADS),
				step_y       = vec3_f32((point(tile, corner + {0, BLOCK_QUADS}) - base) / BLOCK_QUADS),
				up           = vec3_f32(earth.axes(base).up),
				shadows      = casts,
			}
			blocks += 1
		}
	}
	if blocks > 0 && reach > 0 { forest_areas(f, layer, options, models, &data, location) }
	wanted := forest_wanted(&data) if blocks > 0 && reach > 0 else 0
	data.ready = forest_load(f, layer, models, cmd, wanted, memory, address + gpu.Address(offset_of(Forest_Memory, shapes)), baked)
	if data.ready == 0 { return }
	layer.drawn = true

	for r in ground.airports.runways {
		if data.runway_count == MAX_RUNWAYS { break }
		if linalg.distance(r.center, camera.position) > farthest + r.shape.length { continue }
		memory.runways[data.runway_count] = {
			center    = vec3_f32(r.center - camera.position),
			along     = vec3_f32(r.shape.along),
			across    = vec3_f32(r.shape.across),
			half_size = {f32(r.shape.length / 2 + options.runway.x), f32(r.shape.half_width + options.runway.y)},
		}
		data.runway_count += 1
	}

	data.frame       = frame_address
	data.blocks      = address + gpu.Address(offset_of(Forest_Memory, blocks))
	data.runways     = address + gpu.Address(offset_of(Forest_Memory, runways))
	data.shapes      = address + gpu.Address(offset_of(Forest_Memory, shapes))
	data.drafts      = address + gpu.Address(offset_of(Forest_Memory, drafts))
	data.draft_lists = address + gpu.Address(offset_of(Forest_Memory, draft_lists))
	data.trees       = gpu.buffer_address(f.device, layer.trees)
	data.lights      = gpu.buffer_address(f.device, layer.lights)
	data.counts      = gpu.buffer_address(f.device, layer.counts)
	data.commands    = gpu.buffer_address(f.device, layer.commands)
	for d, i in options.versions { data.versions[i] = f32(d * scale) }
	data.all     = f32(options.all * scale)
	first := 0
	for &list, i in data.lists {
		capacity := MOST_NEAR if i < IMPOSTORS else options.impostors if i == IMPOSTORS else options.shadows[i - SHADOWS]
		list   = {u32(first), u32(capacity)}
		first += capacity
	}

	// Quads first, then the meshes, in the draw order of `forests_draw`.
	add :: proc(memory: ^Forest_Memory, data: ^Forest_Data, list, first_index, index_count: int) {
		memory.drafts[data.command_count]      = {index_count = u32(index_count), first_index = u32(first_index)}
		memory.draft_lists[data.command_count] = u32(list)
		data.command_count += 1
	}
	for list in IMPOSTORS..<LISTS { add(memory, &data, list, 0, 6) }
	for kind, k in layer.kinds {
		if !kind.drawn { continue }
		model := models.list[kind.model]
		for v in 0..<VERSIONS {
			for part in version_parts(model, v) { add(memory, &data, k * VERSIONS + v, int(part.first_index), int(part.index_count)) }
		}
	}

	constants := Forest_Constants{data = address}
	gpu.cmd_set_pipeline(cmd, f.clear_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, 1)
	gpu.cmd_set_pipeline(cmd, f.place_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {across * across, blocks, 1})
	gpu.cmd_set_pipeline(cmd, f.finish_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {(int(data.command_count) + 63) / 64, 1, 1})
}

// Renders to one of the cascades of near_shadows.odin.
forests_draw_shadow :: proc(f: ^Forest_Renderer, cmd: ^gpu.Command_Buffer, frame, index: int) {
	for layer, size in f.layers {
		if !layer.drawn || LAYERS[size].shadows[index] == 0 { continue }
		constants := Forest_Constants{data = gpu.buffer_address(f.device, layer.buffers[frame]), shadow = u32(index)}
		gpu.cmd_set_pipeline(cmd, f.shadow_pipeline)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed_indirect(cmd, f.square, layer.commands, (1 + index) * size_of(gpu.Indirect_Draw))
	}
}

forests_draw :: proc(f: ^Forest_Renderer, models: ^Models, cmd: ^gpu.Command_Buffer, frame: gpu.Address, index: int) {
	for &layer in f.layers { if layer.drawn { layer_draw(f, &layer, models, cmd, frame, index) } }
}

@(private="file")
layer_draw :: proc(f: ^Forest_Renderer, layer: ^Forest_Layer, models: ^Models, cmd: ^gpu.Command_Buffer, frame: gpu.Address, index: int) {
	trees  := gpu.buffer_address(f.device, layer.trees)
	lights := gpu.buffer_address(f.device, layer.lights)

	gpu.cmd_set_pipeline(cmd, f.tree_pipeline)
	command := LISTS - IMPOSTORS
	for kind, k in layer.kinds {
		if !kind.drawn { continue }
		model := models.list[kind.model]
		constants := Model_Constants{
			frame    = frame,
			vertices = gpu.buffer_address(f.device, model.vertex_buffer),
			low      = model.low,
			size     = model.size,
		}
		for v in 0..<VERSIONS {
			first := (k * VERSIONS + v) * MOST_NEAR
			constants.trees  = trees + gpu.Address(first * size_of(Tree))
			constants.lights = lights + gpu.Address(first * size_of(Tree_Light))
			for part, i in version_parts(model, v) {
				constants.uv_low, constants.uv_size = part.uv_low, part.uv_size
				part_material(models, model, v, i, &constants)
				gpu.cmd_push_constants(cmd, &constants)
				gpu.cmd_draw_indexed_indirect(cmd, model.index_buffer, layer.commands, command * size_of(gpu.Indirect_Draw))
				command += 1
			}
		}
	}

	constants := Forest_Constants{data = gpu.buffer_address(f.device, layer.buffers[index]), shadow = 2}
	gpu.cmd_set_pipeline(cmd, f.impostor_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw_indexed_indirect(cmd, f.square, layer.commands, 0)
}

// Bakes the impostor atlas of a tree. Done once per model.
@(private="file")
forest_images_draw :: proc(f: ^Forest_Renderer, models: ^Models, cmd: ^gpu.Command_Buffer, kind: Tree_Kind, shape: gpu.Address) {
	model := models.list[kind.model]
	gpu.cmd_begin_rendering(cmd, IMAGES_SIZE, {{texture = kind.color}, {texture = kind.normal}}, gpu.Depth_Target{texture = f.bake_depth, load_op = .Clear})
	gpu.cmd_set_pipeline(cmd, f.bake_pipeline)
	constants := Bake_Constants{
		vertices = gpu.buffer_address(f.device, model.vertex_buffer),
		shape    = shape,
		low      = model.low,
		size     = model.size,
	}
	for i in 0..<VIEWS * VIEWS {
		view := [2]int{i % VIEWS, i / VIEWS}
		gpu.cmd_set_scissor(cmd, view * VIEW_PIXELS, VIEW_PIXELS)
		constants.view = {i32(view.x), i32(view.y)}
		for part, j in version_parts(model, 0) {
			constants.uv_low, constants.uv_size = part.uv_low, part.uv_size
			material: Model_Constants
			part_material(models, model, 0, j, &material)
			constants.color, constants.cut = material.color, material.cut
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw_indexed(cmd, model.index_buffer, int(part.first_index), int(part.index_count))
		}
	}
	gpu.cmd_end_rendering(cmd)
	gpu.cmd_make_mipmaps(cmd, kind.color)
	gpu.cmd_make_mipmaps(cmd, kind.normal)
}
