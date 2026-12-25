package fsim

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"
import "terrain"
import "vegetation"

/*
Trees where the map says that there is forest, explained in shaders/forest.slang. The graphics card does nearly everything. Here we decide which
parts of the ground it has to look at, which species grow there, and make images of them for when they are far away. Only the species that
grow around here are in memory.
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

	kinds:            [dynamic]Tree_Kind,
	plants:           []u8, // the text of `areas`
	areas:            []vegetation.Area, // which plants grow where, see package vegetation

	trees:            gpu.Buffer, // Tree, all lists
	lights:           gpu.Buffer, // Tree_Light, for those that we see
	counts:           gpu.Buffer, // how long they are
	commands:         gpu.Buffer, // gpu.Indirect_Draw
	square:           gpu.Buffer, // indices
	buffers:          [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Forest_Memory

	shadow_maps:      [2]gpu.Texture,
	shadows:          [2]Tree_Shadow_Place, // when each was drawn
	anchor:           [3]f64,
	frame:            int,
	drawn:            bool, // there is something to draw in this frame
}

Tree_Kind :: struct {
	model:         int, // in Models
	last_used:     f64,
	has_images:    bool,
	drawn:         bool, // in this frame. Then its model and images are in memory.
	shape:         Tree_Shape,
	color, normal: gpu.Texture, // images from all sides
}

Tree_Shadow_Place :: struct {
	center:    [3]f64,
	half_size: f64, // 0 if it wasn't drawn yet
}

/*
How far away things change, in meters. The simplest model has as many triangles as fit in its pixels, and after it an image looks the same.

All trees up to FOREST_ALL. From there on the number of trees stays the same in each part of the screen: at twice the distance it's half of them.
*/
@(rodata)
FOREST_VERSIONS  := [3]f64{35, 80, 170}
FOREST_ALL       :: 700.0
FOREST_REACH     :: 4000.0

TREE_SHADOW_PIXELS :: 2048
TREE_SHADOW_SIZES  :: [2]f64{150, 1400} // m, half of a side
TREE_SHADOW_DEPTH  :: 3000.0            // as in frame.slang

// As in trees.slang and forest.slang.
@(private="file") VIEWS          :: 8
@(private="file") VIEW_PIXELS    :: 128
@(private="file") VIEW_MIPMAPS   :: 5
@(private="file") IMAGES_SIZE    :: [2]int{VIEWS * VIEW_PIXELS, VIEWS * VIEW_PIXELS}
@(private="file") VERSIONS       :: 3
MAX_KINDS                         :: 16
@(private="file") MAX_AREAS      :: 12
@(private="file") IMPOSTORS      :: MAX_KINDS * VERSIONS
@(private="file") SHADOWS        :: IMPOSTORS + 1
@(private="file") LISTS          :: SHADOWS + 2
@(private="file") GROUPS         :: (BLOCK_QUADS * 3 / 8) * (BLOCK_QUADS * 3 / 8) // for each block
@(private="file") MAX_BLOCKS     :: 512
@(private="file") MAX_RUNWAYS    :: 32
@(private="file") MAX_COMMANDS   :: 256
@(private="file") MOST_NEAR      :: 4096 // trees, of each version of each model
@(private="file") MOST_IMPOSTORS :: 200_000
@(private="file") MOST_SHADOWS   :: [2]int{64_000, 150_000}

// From here on: must match the structs with these names in the shaders.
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
	air:                       [2][3]f32,
}

Tree_Shape :: struct {
	center:        [3]f32,
	radius:        f32,
	half_height:   f32,
	color, normal: u32,
}

Tree_Shadow :: struct {
	center:    [3]f32,
	half_size: f32,
	shadow:    u32,
}

Forests :: struct {
	reach:       f32,
	has_shadows: b32,
	right, up:   [3]f32,
	shadows:     [2]Tree_Shadow,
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
}

Forest_Runway :: struct {
	center, along, across: [3]f32,
	half_size:             [2]f32,
}

Forest_Area :: struct {
	low, high: f32,
	town:      b32,
	chances:   [MAX_KINDS]f32,
}

Forest_Data :: struct {
	forests:       Forests,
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
	all:           f32,
	new_shadows:   u32,
	model_count:   u32,
	area_count:    u32,
	ready:         u32, // a bit for each model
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

	wrong_line: int
	f.plants, _ = asset_read("earth/plants.txt", "all trees grow everywhere")
	f.areas, wrong_line = vegetation.parse(string(f.plants))
	if wrong_line != 0 { log.errorf("data/earth/plants.txt has a mistake in line %d, so all trees grow everywhere", wrong_line) }
	forests_find(f, models)

	total := IMPOSTORS * MOST_NEAR + MOST_IMPOSTORS
	f.lights   = gpu.buffer_create(device, total * size_of(Tree_Light), gpu_only = true) or_return
	for most in MOST_SHADOWS { total += most }
	f.trees    = gpu.buffer_create(device, total * size_of(Tree), gpu_only = true) or_return
	f.counts   = gpu.buffer_create(device, LISTS * size_of(u32), gpu_only = true) or_return
	f.commands = gpu.buffer_create(device, MAX_COMMANDS * size_of(gpu.Indirect_Draw), gpu_only = true) or_return
	f.square   = gpu.buffer_create_from(device, []u32{0, 1, 2, 0, 2, 3}) or_return
	for &buffer in f.buffers     { buffer = gpu.buffer_create(device, size_of(Forest_Memory)) or_return }
	for &m      in f.shadow_maps { m = gpu.texture_create(device, {size = TREE_SHADOW_PIXELS, format = .D32_Float}) or_return }
	return nil
}

// Which models are trees. Again when the packs change, and then the graphics card must be done with the old ones.
forests_find :: proc(f: ^Forest_Renderer, models: ^Models) {
	for kind in f.kinds {
		if !kind.has_images { continue }
		gpu.texture_destroy(f.device, kind.color)
		gpu.texture_destroy(f.device, kind.normal)
	}
	clear(&f.kinds)
	f.shadows = {} // draws them again
	for model, i in models.list {
		if !vegetation.has_tag(model.tags, "tree") { continue }
		if len(f.kinds) == MAX_KINDS {
			log.warnf("Forests can't have more than %d models of trees", MAX_KINDS)
			break
		}
		append(&f.kinds, Tree_Kind{model = i})
	}
	if len(f.kinds) == 0 { log.warn("There are no trees, as no model in data/packs has that tag") }
}

forests_destroy :: proc(f: ^Forest_Renderer) {
	delete(f.kinds)
	delete(f.areas)
	delete(f.plants)
}

// What can grow around here. The heights are up to the shader, as mountains are high enough to have more than one climate.
@(private="file")
forest_areas :: proc(f: ^Forest_Renderer, models: ^Models, data: ^Forest_Data, at: earth.Location) {
	data.model_count = u32(len(f.kinds))
	failed: [MAX_KINDS]bool
	for kind, i in f.kinds { failed[i] = load_state(&models.list[kind.model].state) == .Failed }
	for area in f.areas {
		amount := vegetation.amount(area, math.to_degrees(at.latitude), math.to_degrees(at.longitude))
		if amount == 0 || data.area_count == MAX_AREAS { continue }
		to := &data.areas[data.area_count]
		to^ = {low = f32(area.low) if area.low > 0 else -1000, high = f32(area.high), town = area.ground == .Town}
		for kind, i in f.kinds {
			if !failed[i] && vegetation.matches(area.tags, models.list[kind.model].tags) { to.chances[i] = f32(area.chance * amount) }
		}
		data.area_count += 1
	}
}

// Which trees can be somewhere around here, as bits.
@(private="file")
forest_wanted :: proc(data: ^Forest_Data) -> (wanted: u32) {
	STEP, HIGHEST :: 100, 4500 // m. Nowhere on Earth are there forests higher up.
	for height := f32(0); height <= HIGHEST; height += STEP {
		in_forest: u32
		for &area in data.areas[:data.area_count] {
			if height < area.low - vegetation.EDGE_HEIGHT || height > area.high + vegetation.EDGE_HEIGHT { continue }
			for chance, i in area.chances {
				if chance == 0 { continue }
				wanted |= 1 << uint(i)
				if !area.town && height >= area.low && height <= area.high { in_forest |= 1 << uint(i) }
			}
		}
		if in_forest == 0 { return 1 << data.model_count - 1 } // in a forest where nothing fits, the shader takes any of them
	}
	return
}

// Gets the trees that we need into memory, and the others out of it. Until one is there, the shader leaves its places empty.
@(private="file")
forest_load :: proc(f: ^Forest_Renderer, models: ^Models, cmd: ^gpu.Command_Buffer, wanted: u32, memory: ^Forest_Memory, shapes: gpu.Address) -> (ready: u32) {
	baked := false
	for &kind, i in f.kinds {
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
			if baked { continue } // one per frame, as it takes a while
			baked = true
			if err := forest_images_create(f, &kind, models.list[kind.model]); err != nil {
				log.errorf("Cannot make the images of %s: %v", models.list[kind.model].name, err)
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

// Before drawing anything that uses its shadows. Returns where the shaders find a `Forests`.
forests_update :: proc(
	f: ^Forest_Renderer, models: ^Models, ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address,
	camera: Camera, sun: [3]f64, graphics: Graphics, jumped: bool,
) -> gpu.Address {
	cmd     := frame.cmd
	buffer  := f.buffers[frame.index]
	address := gpu.buffer_address(f.device, buffer)
	memory  := (^Forest_Memory)(raw_data(gpu.buffer_bytes(f.device, buffer)))
	data: Forest_Data
	f.frame += 1
	f.drawn  = false
	defer mem.copy_non_overlapping(&memory.data, &data, size_of(data))
	if len(f.kinds) == 0 { return address }

	reach := FOREST_REACH * max(graphics.forests, 0)
	data.forests.reach = f32(reach)
	location := earth.location(camera.position)
	axes     := earth.axes(camera.position)
	above    := max(location.height - ground_height(ground, camera.position), 0)

	// The shadow maps are around the ground below the camera. Higher up we see further, and less detail.
	shadows := graphics.tree_shadows && linalg.dot(sun, axes.up) > 0.01 && above < reach
	right   := linalg.normalize(linalg.cross(sun, [3]f64{0, 0, 1} if abs(sun.z) < 0.9 else {1, 0, 0}))
	upward  := linalg.cross(right, sun)
	if shadows {
		if jumped || linalg.distance(f.anchor, camera.position) > 10_000 { f.anchor = camera.position }
		data.forests.has_shadows = true
		data.forests.right, data.forests.up = vec3_f32(right), vec3_f32(upward)
		sizes := TREE_SHADOW_SIZES
		for sizes[0] < 600 && above > sizes[0] * 1.5 { sizes[0] *= 2 }
		for &place, i in f.shadows {
			// The large one moves so little on the screen that it doesn't need to be new in every frame.
			under := camera.position - axes.up * above
			if i == 0 || jumped || place.half_size == 0 || f.frame % 8 == 0 || linalg.distance(place.center, under) > 200 {
				data.new_shadows |= 1 << uint(i)
				pixel := sizes[i] * 2 / TREE_SHADOW_PIXELS
				from  := under - f.anchor
				place.half_size = sizes[i]
				place.center    = f.anchor + sun * linalg.dot(from, sun) + // in whole pixels, or they would shimmer when we move
					right * math.round(linalg.dot(from, right) / pixel) * pixel + upward * math.round(linalg.dot(from, upward) / pixel) * pixel
			}
			data.forests.shadows[i] = {vec3_f32(place.center - camera.position), f32(place.half_size), gpu.texture_index(f.device, f.shadow_maps[i])}
		}
	} else {
		f.shadows = {}
	}

	// Which parts of the ground?
	blocks := 0
	planes := view_planes(camera, aspect_ratio(frame.size))
	draws: for draw in ground.draws {
		// Tiles with more detail only say how high the ground is, and the larger tile that they are a part of where the trees are: then
		// trees stay the same when we get closer.
		drawn := ground.slots[draw.slot].tile
		if drawn.level < UNIT_LEVEL || draw.distance - ground.slots[draw.slot].quadrants[draw.quadrant].radius > max(reach, TREE_SHADOW_DEPTH * 1.5) { continue }
		levels := uint(drawn.level - UNIT_LEVEL)
		size   := 1 << levels // of a quad of the larger one, in quads of `drawn`
		tile   := terrain.Tile{drawn.face, UNIT_LEVEL, drawn.x >> levels, drawn.y >> levels}
		slot   := &ground.slots[ground.loaded[tile] or_continue] // always there, as we came from it
		drawn_corner := [2]int{int(drawn.x), int(drawn.y)} * terrain.QUADS - [2]int{int(tile.x), int(tile.y)} * terrain.QUADS * size
		part         := drawn_corner + [2]int{draw.quadrant % 2, draw.quadrant / 2} * QUADRANT_QUADS
		for i in 0..<4 * QUADRANT_BLOCKS {
			corner := block_corner(i)
			inside := corner * size - part
			if inside.x < 0 || inside.y < 0 || inside.x >= QUADRANT_QUADS || inside.y >= QUADRANT_QUADS { continue }
			TALLEST :: 25 // m, as these are only around the ground
			around := slot.blocks[i]
			around.radius += TALLEST
			needed := linalg.distance(around.center, camera.position) - around.radius < reach && visible(around, camera.position, planes)
			for place, s in f.shadows {
				if data.new_shadows & (1 << uint(s)) == 0 { continue }
				from := around.center - place.center
				size := place.half_size + around.radius
				needed ||= abs(linalg.dot(from, right)) < size && abs(linalg.dot(from, upward)) < size && abs(linalg.dot(from, sun)) < TREE_SHADOW_DEPTH
			}
			if !needed { continue }
			if blocks == MAX_BLOCKS { break draws } // the closest ones come first
			memory.blocks[blocks] = {
				tile   = tile_address(ground, ground.loaded[tile]),
				center = vec3_f32(slot.center - camera.position),
				corner = {i32(corner.x), i32(corner.y)},
				origin = {i32(int(slot.tile.x) * terrain.QUADS % UNIT_PERIOD), i32(int(slot.tile.y) * terrain.QUADS % UNIT_PERIOD)},
				drawn        = tile_address(ground, draw.slot),
				drawn_corner = {i32(drawn_corner.x), i32(drawn_corner.y)},
				drawn_scale  = f32(size),
				roads        = roads_address(ground, ground.loaded[tile]),
			}
			blocks += 1
		}
	}
	if blocks > 0 && reach > 0 { forest_areas(f, models, &data, location) }
	wanted := forest_wanted(&data) if blocks > 0 && reach > 0 else 0
	data.ready = forest_load(f, models, cmd, wanted, memory, address + gpu.Address(offset_of(Forest_Memory, shapes)))
	if data.ready == 0 {
		data.forests.has_shadows = false
		f.shadows = {} // they are old when we get to a forest
		return address
	}
	f.drawn = true

	for r in ground.airports.runways {
		FREE :: [2]f64{250, 50} // m, next to the ends and the sides: planes fly low there
		if data.runway_count == MAX_RUNWAYS { break }
		if linalg.distance(r.center, camera.position) > max(reach, TREE_SHADOW_DEPTH * 1.5) + r.shape.length { continue }
		memory.runways[data.runway_count] = {
			center    = vec3_f32(r.center - camera.position),
			along     = vec3_f32(r.shape.along),
			across    = vec3_f32(r.shape.across),
			half_size = {f32(r.shape.length / 2 + FREE.x), f32(r.shape.half_width + FREE.y)},
		}
		data.runway_count += 1
	}

	data.frame       = frame_address
	data.blocks      = address + gpu.Address(offset_of(Forest_Memory, blocks))
	data.runways     = address + gpu.Address(offset_of(Forest_Memory, runways))
	data.shapes      = address + gpu.Address(offset_of(Forest_Memory, shapes))
	data.drafts      = address + gpu.Address(offset_of(Forest_Memory, drafts))
	data.draft_lists = address + gpu.Address(offset_of(Forest_Memory, draft_lists))
	data.trees       = gpu.buffer_address(f.device, f.trees)
	data.lights      = gpu.buffer_address(f.device, f.lights)
	data.counts      = gpu.buffer_address(f.device, f.counts)
	data.commands    = gpu.buffer_address(f.device, f.commands)
	for d, i in FOREST_VERSIONS { data.versions[i] = f32(d * graphics.forests) }
	data.all     = f32(FOREST_ALL * graphics.forests)
	first := 0
	for &list, i in data.lists {
		most := MOST_SHADOWS
		capacity := MOST_NEAR if i < IMPOSTORS else MOST_IMPOSTORS if i == IMPOSTORS else most[i - SHADOWS]
		list   = {u32(first), u32(capacity)}
		first += capacity
	}

	// First the squares, and then everything of the models, in the same order as `forests_draw`.
	add :: proc(memory: ^Forest_Memory, data: ^Forest_Data, list, first_index, index_count: int) {
		memory.drafts[data.command_count]      = {index_count = u32(index_count), first_index = u32(first_index)}
		memory.draft_lists[data.command_count] = u32(list)
		data.command_count += 1
	}
	for list in IMPOSTORS..<LISTS { add(memory, &data, list, 0, 6) }
	for kind, k in f.kinds {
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
	gpu.cmd_dispatch(cmd, {GROUPS, blocks, 1})
	gpu.cmd_set_pipeline(cmd, f.finish_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {(int(data.command_count) + 63) / 64, 1, 1})

	for shadow_map, i in f.shadow_maps {
		if data.new_shadows & (1 << uint(i)) == 0 { continue }
		constants.shadow = u32(i)
		gpu.cmd_begin_rendering(cmd, TREE_SHADOW_PIXELS, {}, gpu.Depth_Target{texture = shadow_map, load_op = .Clear})
		gpu.cmd_set_pipeline(cmd, f.shadow_pipeline)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw_indexed_indirect(cmd, f.square, f.commands, (1 + i) * size_of(gpu.Indirect_Draw))
		gpu.cmd_end_rendering(cmd)
	}
	return address
}

forests_draw :: proc(f: ^Forest_Renderer, models: ^Models, cmd: ^gpu.Command_Buffer, frame: gpu.Address, index: int) {
	if !f.drawn { return }
	trees  := gpu.buffer_address(f.device, f.trees)
	lights := gpu.buffer_address(f.device, f.lights)

	gpu.cmd_set_pipeline(cmd, f.tree_pipeline)
	command := LISTS - IMPOSTORS
	for kind, k in f.kinds {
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
				constants.color, constants.normal, constants.cut = part_material(models, model, v, i)
				gpu.cmd_push_constants(cmd, &constants)
				gpu.cmd_draw_indexed_indirect(cmd, model.index_buffer, f.commands, command * size_of(gpu.Indirect_Draw))
				command += 1
			}
		}
	}

	constants := Forest_Constants{data = gpu.buffer_address(f.device, f.buffers[index]), shadow = 2}
	gpu.cmd_set_pipeline(cmd, f.impostor_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw_indexed_indirect(cmd, f.square, f.commands, 0)
}

// A tree from all directions, next to each other in one texture. Only once, as they never change.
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
			constants.color, _, constants.cut   = part_material(models, model, 0, j)
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw_indexed(cmd, model.index_buffer, int(part.first_index), int(part.index_count))
		}
	}
	gpu.cmd_end_rendering(cmd)
	gpu.cmd_make_mipmaps(cmd, kind.color)
	gpu.cmd_make_mipmaps(cmd, kind.normal)
}
