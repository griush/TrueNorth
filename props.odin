package truenorth

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "core:sync"
import "earth"
import "forge:gpu"
import "pack"
import "vegetation"

/*
Solid 3D models with continuous LOD, see pack/clusters.odin and shaders/props.slang.

Instances are stored on the GPU with the tile that contains them. Every frame, the CPU only selects the visible terrain blocks. Compute shaders then cull
the instances and their clusters, select the detail, and write a single index buffer per view, so all models and materials are drawn by one command. The
triangle count depends on the covered pixels instead of the number of instances.

The shadow cascades are additional views with their own selection.
*/
Prop_Renderer :: struct {
	device:          ^gpu.Device,
	cull_pipeline:   gpu.Pipeline,
	finish_pipeline: gpu.Pipeline,
	emit_pipeline:   gpu.Pipeline,
	pipeline:        gpu.Pipeline,
	shadow_pipeline: gpu.Pipeline,
	clusters:        gpu.Buffer, // Prop_Cluster of all views
	indices:         gpu.Buffer, // likewise, 3 per triangle
	commands:        gpu.Buffer, // Prop_Command per view
	coarser:         gpu.Buffer, // f32 per view, factor of the allowed error. Increased by the shader when the capacity is exceeded.
	buffers:         [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Prop_Memory
	drawn:           bool, // in this frame
}

PROP_SHADOWS   :: 2      // the nearest cascades of near_shadows.odin. The other one has a resolution of 6 m.
PROP_REACH     :: 6000.0 // m. Smaller props are culled earlier, by size.
PROP_ERROR     :: 0.6    // pixels, maximum error. Below 1, as thin parts such as distant ducts would otherwise break up.
PROP_SMALLEST  :: 2.0    // pixels, minimum diameter
@(private="file") VIEWS        :: 1 + PROP_SHADOWS
@(private="file") CAPACITY     :: [VIEWS]int{8192, 4096, 4096} // clusters
@(private="file") MOST_INDICES :: pack.MOST_TRIANGLES * 3      // per cluster
@(private="file") MAX_CHUNKS   :: 4096
@(private="file") CHUNK        :: 64 // instances, the size of a thread group
@(private="file") MAX_PROPS    :: 64 // models
@(private="file") MAX_PARTS    :: 128

// Known models, for placement on the loader threads. An index remains valid when the packs change, as tiles store it.
Prop_Catalogue :: struct {
	mutex: sync.Mutex,
	types: [dynamic]Prop_Type,
}

Prop_Type :: struct {
	name:      string,
	tags:      string, // both are owned
	low, size: [3]f32, // m
	model:     int,    // index into Models.list, or -1 if it no longer exists
}

// From here on, must match props.slang.
Prop :: struct {
	position: [3]f32, // relative to the center of the tile
	turned:   f32,    // radians, counterclockwise from east
	scale:    f32,
	type:     u32,    // index into Prop_Catalogue.types
}

Prop_Chunk :: struct {
	props:           gpu.Address,
	center:          [3]f32, // camera-relative
	east, north, up: [3]f32,
	count:           u32,
	views:           u32, // bitmask
}

Prop_Model :: struct {
	vertices, clusters, triangles: gpu.Address,
	low, size:                     [3]f32,
	radius:                        f32, // around the center of the bounding box
	cluster_count:                 u32, // 0 if it isn't loaded
	first_part:                    u32,
	_:                             u32,
}

Prop_Part :: struct {
	uv_low, uv_size: [2]f32,
	color, normal:   u32,
}

Prop_View :: struct {
	planes:              [4][3]f32, // camera only
	center:              [3]f32,    // the remaining ones are for shadow cascades only
	right, above, light: [3]f32,
	half_size:           f32,
	accuracy:            f32, // maximum error: per m of distance for the camera, and in m for shadow cascades
	smallest:            f32, // likewise for the diameter
	first, capacity:     u32, // clusters
}

Prop_Data :: struct {
	frame, chunks, models, parts, clusters, indices, commands, coarser: gpu.Address,
	views: [VIEWS]Prop_View,
}

@(private="file")
Prop_Command :: struct {
	draw:   gpu.Indirect_Draw,
	groups: [3]u32,
}

@(private="file")
Prop_Constants :: struct {
	data: gpu.Address,
	view: u32,
	_:    u32,
}

@(private="file")
Prop_Memory :: struct {
	data:     Prop_Data,
	commands: [VIEWS]Prop_Command, // initial state
	models:   [MAX_PROPS]Prop_Model,
	parts:    [MAX_PARTS]Prop_Part,
	chunks:   [MAX_CHUNKS]Prop_Chunk,
	placed:   [CHUNK]Prop,
}

props_create :: proc(p: ^Prop_Renderer, device: ^gpu.Device) -> gpu.Error {
	p.device = device
	shader  := #load("build/shaders/props.spv", []u32)
	p.cull_pipeline   = gpu.compute_pipeline_create(device, shader, "cull_main")   or_return
	p.finish_pipeline = gpu.compute_pipeline_create(device, shader, "finish_main") or_return
	p.emit_pipeline   = gpu.compute_pipeline_create(device, shader, "emit_main")   or_return
	desc := gpu.Pipeline_Desc{
		shader        = shader,
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
		one_sided     = true,
	}
	p.pipeline = gpu.pipeline_create(device, desc) or_return
	desc.vertex_entry, desc.fragment_entry, desc.color_formats, desc.one_sided = "shadow_vertex", "shadow_fragment", {}, false
	p.shadow_pipeline = gpu.pipeline_create(device, desc) or_return

	total := 0
	for n in CAPACITY { total += n }
	p.clusters = gpu.buffer_create(device, total * size_of([4]u32), gpu_only = true) or_return
	p.indices  = gpu.buffer_create(device, total * MOST_INDICES * size_of(u32), gpu_only = true) or_return
	p.commands = gpu.buffer_create(device, size_of([VIEWS]Prop_Command), gpu_only = true) or_return
	p.coarser  = gpu.buffer_create_from(device, []f32{1, 1, 1}) or_return
	for &buffer in p.buffers { buffer = gpu.buffer_create(device, size_of(Prop_Memory)) or_return }
	return nil
}

// Updates the catalogue from the open packs. Reads only the models with the tag "prop".
props_find :: proc(models: ^Models) {
	catalogue := &models.props
	sync.guard(&catalogue.mutex)
	for &type in catalogue.types { type.model = -1 }
	for m, i in models.list {
		if !vegetation.has_tag(m.tags, "prop") { continue }
		content, err := pack.read_model(models.packs[m.source].pack, m.id, context.temp_allocator)
		if err != nil || len(content.clusters) == 0 {
			log.errorf("The model %s cannot be used as a prop: %v", m.name, err)
			continue
		}
		at := -1
		for type, t in catalogue.types { if type.name == m.name { at = t } }
		if at < 0 {
			if len(catalogue.types) == MAX_PROPS - 1 { // the last one is for placed models
				log.warnf("At most %d props are supported", MAX_PROPS - 1)
				break
			}
			at = len(catalogue.types)
			append(&catalogue.types, Prop_Type{name = strings.clone(m.name)})
		}
		type := &catalogue.types[at]
		delete(type.tags)
		type.tags, type.low, type.size, type.model = strings.clone(m.tags), content.low, content.size, i
	}
}

props_forget :: proc(catalogue: ^Prop_Catalogue) {
	for type in catalogue.types { delete(type.name); delete(type.tags) }
	delete(catalogue.types)
}

// Selects the visible props for `props_draw` and `props_draw_shadow`.
props_update :: proc(p: ^Prop_Renderer, models: ^Models, ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address, camera: Camera, shadows: ^Near_Shadow_Maps) {
	p.drawn = false
	buffer  := p.buffers[frame.index]
	address := gpu.buffer_address(p.device, buffer)
	memory  := (^Prop_Memory)(raw_data(gpu.buffer_bytes(p.device, buffer)))
	aspect  := aspect_ratio(frame.size)
	planes  := view_planes(camera, aspect)

	// Blocks with props, front to back.
	count := 0
	add :: proc(memory: ^Prop_Memory, count: ^int, chunk: Prop_Chunk, total: int) {
		for first := 0; first < total && count^ < MAX_CHUNKS; first += CHUNK {
			memory.chunks[count^]        = chunk
			memory.chunks[count^].props += gpu.Address(first * size_of(Prop))
			memory.chunks[count^].count  = u32(min(total - first, CHUNK))
			count^ += 1
		}
	}
	for draw in ground.draws {
		quadrant := ground.slots[draw.slot].quadrants[draw.quadrant]
		if draw.distance - quadrant.radius > PROP_REACH { break } // sorted by distance
		index, from, blocks := building_blocks(ground, draw)
		if index < 0 { continue }
		slot := &ground.slots[index]
		axes := earth.axes(slot.center)
		for i in 0..<blocks * blocks {
			block := building_block(ground, index, from, blocks, i)
			if block.prop_count == 0 { continue }
			views := u32(visible(block.around, camera.position, planes))
			for s in shadows.redraw { if s < PROP_SHADOWS && near_shadows_reach(shadows, s, block.around) { views |= 2 << uint(s) } }
			if views == 0 { continue }
			start := gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(slot.buildings.offset + slot.building_blocks.props)
			add(memory, &count, {
				props  = start + gpu.Address(block.first_prop * size_of(Prop)),
				center = vec3_f32(slot.center - camera.position),
				east   = vec3_f32(axes.east), north = vec3_f32(axes.north), up = vec3_f32(axes.up),
				views  = views,
			}, block.prop_count)
		}
	}

	parts := 0
	ready := false
	load :: proc(p: ^Prop_Renderer, models: ^Models, memory: ^Prop_Memory, slot, model: int, parts: ^int) -> bool {
		memory.models[slot] = {}
		if model < 0 || model_use(models, model) != .Ready { return false }
		m := &models.list[model]
		if m.cluster_count == 0 || parts^ + len(m.parts) > MAX_PARTS { return false }
		clusters := gpu.buffer_address(p.device, m.index_buffer)
		memory.models[slot] = {
			vertices      = gpu.buffer_address(p.device, m.vertex_buffer),
			clusters      = clusters,
			triangles     = clusters + gpu.Address(m.cluster_count * size_of(pack.Cluster)),
			low           = m.low,
			size          = m.size,
			radius        = linalg.length(m.size) / 2,
			cluster_count = m.cluster_count,
			first_part    = u32(parts^),
		}
		for part, i in m.parts {
			material := m.materials[i]
			memory.parts[parts^] = {part.uv_low, part.uv_size, models.textures[material.color].index, models.textures[material.normal].index if material.normal >= 0 else NO_TEXTURE}
			parts^ += 1
		}
		return true
	}
	if count > 0 { for type, i in models.props.types { ready = load(p, models, memory, i, type.model, &parts) || ready } }

	// Models placed with the F7 panel, up to the capacity of the table.
	first := len(models.props.types)
	for placed, i in models.placed[:min(len(models.placed), CHUNK)] {
		model, slot := placed.model, -1
		for type, t in models.props.types { if type.model == model && memory.models[t].cluster_count > 0 && count > 0 { slot = t } }
		if slot < 0 {
			if first == MAX_PROPS || !load(p, models, memory, first, model, &parts) { continue }
			slot   = first
			first += 1
		}
		axes := earth.axes(placed.position)
		memory.placed[i] = {scale = 1, type = u32(slot)}
		add(memory, &count, {
			props  = address + gpu.Address(offset_of(Prop_Memory, placed) + uintptr(i * size_of(Prop))),
			center = vec3_f32(placed.position - camera.position),
			east   = vec3_f32(axes.east), north = vec3_f32(axes.north), up = vec3_f32(axes.up),
			views  = 1 << VIEWS - 1,
		}, 1)
		ready = true
	}
	if !ready || count == 0 { return }
	p.drawn = true

	data := Prop_Data{
		frame    = frame_address,
		chunks   = address + gpu.Address(offset_of(Prop_Memory, chunks)),
		models   = address + gpu.Address(offset_of(Prop_Memory, models)),
		parts    = address + gpu.Address(offset_of(Prop_Memory, parts)),
		clusters = gpu.buffer_address(p.device, p.clusters),
		indices  = gpu.buffer_address(p.device, p.indices),
		commands = gpu.buffer_address(p.device, p.commands),
		coarser  = gpu.buffer_address(p.device, p.coarser),
	}
	total := 0
	for capacity, i in CAPACITY {
		v := &data.views[i]
		v.first, v.capacity = u32(total), u32(capacity)
		memory.commands[i]  = {draw = {instance_count = 1, first_index = u32(total * MOST_INDICES)}, groups = {0, 1, 1}}
		total += capacity
	}
	pixel := 2 * camera_extent(camera, aspect).y / f64(frame.size.y) // m, at a distance of 1 m
	data.views[0].accuracy = f32(pixel * PROP_ERROR)
	data.views[0].smallest = f32(pixel * PROP_SMALLEST)
	for plane, i in planes { data.views[0].planes[i] = vec3_f32(plane) }
	used: bit_set[0..<VIEWS] = {0}
	#assert(VIEWS == 3) // initial contents of `coarser`
	for s in shadows.redraw {
		if s >= PROP_SHADOWS { continue }
		used += {s + 1}
		v     := &data.views[s + 1]
		place := shadows.places[s]
		texel := place.half_size * 2 / NEAR_SHADOW_PIXELS
		v.center = vec3_f32(place.center - camera.position)
		v.right, v.above, v.light = vec3_f32(shadows.right), vec3_f32(shadows.up), vec3_f32(shadows.sun)
		v.half_size = f32(place.half_size)
		v.accuracy  = f32(texel * PROP_ERROR)
		v.smallest  = f32(texel * PROP_SMALLEST)
	}
	mem.copy_non_overlapping(&memory.data, &data, size_of(data))

	cmd := frame.cmd
	gpu.cmd_copy_buffer(cmd, buffer, int(offset_of(Prop_Memory, commands)), p.commands, 0, size_of(memory.commands))
	constants := Prop_Constants{data = address}
	gpu.cmd_set_pipeline(cmd, p.cull_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, {count, 1, 1})
	gpu.cmd_set_pipeline(cmd, p.finish_pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_dispatch(cmd, 1)
	gpu.cmd_set_pipeline(cmd, p.emit_pipeline)
	for view in used {
		constants.view = u32(view)
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_dispatch_indirect(cmd, p.commands, view * size_of(Prop_Command) + int(offset_of(Prop_Command, groups)))
	}
}

props_draw :: proc(p: ^Prop_Renderer, cmd: ^gpu.Command_Buffer, frame: int) { if p.drawn { draw_view(p, cmd, frame, p.pipeline, 0) } }

// Renders to one of the cascades of near_shadows.odin.
props_draw_shadow :: proc(p: ^Prop_Renderer, cmd: ^gpu.Command_Buffer, frame, index: int) {
	if p.drawn { draw_view(p, cmd, frame, p.shadow_pipeline, index + 1) }
}

@(private="file")
draw_view :: proc(p: ^Prop_Renderer, cmd: ^gpu.Command_Buffer, frame: int, pipeline: gpu.Pipeline, view: int) {
	constants := Prop_Constants{data = gpu.buffer_address(p.device, p.buffers[frame]), view = u32(view)}
	gpu.cmd_set_pipeline(cmd, pipeline)
	gpu.cmd_push_constants(cmd, &constants)
	gpu.cmd_draw_indexed_indirect(cmd, p.indices, p.commands, view * size_of(Prop_Command))
}

// Radius of the horizontal extent around the origin of the model.
prop_reach :: proc(type: Prop_Type) -> f64 {
	far := linalg.max(linalg.abs(type.low.xy), linalg.abs(type.low.xy + type.size.xy))
	return math.sqrt(f64(far.x * far.x + far.y * far.y))
}
