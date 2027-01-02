package truenorth

import "core:log"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "earth"
import "folders"
import "forge:gpu"
import "pack"

/*
Models of all packs in data/packs. Opening a pack only reads its directory. Models and textures are streamed on demand, and evicted after a period
without use. See loader.odin.
*/
Models :: struct {
	device:    ^gpu.Device,
	loader:    ^Loader,
	pipeline:  gpu.Pipeline,
	glass:     gpu.Pipeline,
	blurred:   gpu.Pipeline, // for propellers
	packs:     [dynamic]Loaded_Pack,
	list:      [dynamic]Model,          // across all packs. This and `textures` are only resized in `models_open`, as loader threads access them.
	textures:  [dynamic]Loaded_Texture, // see `list`
	placed:    [dynamic]Placed_Model,
	triangles: int,                     // drawn in the last frame
	now:       f64,                     // s, only for `last_used`
	frame:     int,
	props:     Prop_Catalogue,
	uploads:   [dynamic]Texture_Upload, // staging buffers of uploads in flight
}

KEEP_UNUSED      :: 30.0      // s
UPLOAD_PER_FRAME :: 6_000_000 // bytes of textures, or a single larger one. Bounds the frame time.

Loaded_Pack :: struct {
	using pack: pack.Pack,
	name:       string, // file name
	textures:   map[u32]int, // from entry ID to index in `Models.textures`
}

Loaded_Texture :: struct {
	name:      string,
	source:    int, // index into `Models.packs`
	id:        u32,
	state:     Load_State, // atomic
	last_used: f64,

	content:   pack.Texture, // header only, after the upload
	texture:   gpu.Texture,
	index:     u32, // bindless descriptor index
}

Texture_Upload :: struct {
	buffer: gpu.Buffer,
	frame:  int,
}

NO_TEXTURE :: max(u32)

Model :: struct {
	name, tags:    string,
	source:        int, // index into `Models.packs`
	id:            u32,
	state:         Load_State, // atomic
	last_used:     f64,

	// Valid when loaded.
	using content: pack.Model, // after the upload, without vertices and indices, as those are in:
	vertex_buffer: gpu.Buffer,
	index_buffer:  gpu.Buffer, // for solid models, their clusters followed by the triangles
	materials:     []Model_Material, // per mesh part
	radius:        f32, // m, bounding cylinder
}

Model_Material :: struct {
	color, normal, orm: int, // indices into `Models.textures`. The last two are -1 if there is none.
	average_orm:   [3]f32,
	cut:           f32,
	surface:       pack.Surface,
}

Placed_Model :: struct {
	model:    int,
	position: [3]f64,
}

// Must match model.slang.
Model_Constants :: struct {
	frame:           gpu.Address,
	vertices:        gpu.Address,
	rotation:        [4]f32,
	position:        [3]f32, // camera-relative
	low, size:       [3]f32,
	uv_low, uv_size: [2]f32,
	color, normal:   u32,
	cut:             f32,
	trees, lights:   gpu.Address, // instance data of forests, replacing `rotation` and `position`
	surface:         pack.Surface,
	orm:             u32,
	average_orm:     [4]u8, // unorm, due to the size limit of push constants
	tint:            [4]u8, // sRGB, multiplies the color texture, if there is one
}

models_create :: proc(models: ^Models, device: ^gpu.Device, loader: ^Loader) -> gpu.Error {
	models.device   = device
	models.loader   = loader
	desc := gpu.Pipeline_Desc{
		shader        = #load("build/shaders/model.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
	}
	models.pipeline = gpu.pipeline_create(device, desc) or_return
	desc.fragment_entry, desc.depth_write, desc.blend = "glass_fragment", false, .Alpha
	models.glass = gpu.pipeline_create(device, desc) or_return
	desc.fragment_entry = "blurred_fragment"
	models.blurred = gpu.pipeline_create(device, desc) or_return
	models_open(models)
	return nil
}

@(private="file")
models_open :: proc(models: ^Models) {
	data, found := folders.data()
	if !found { return }
	files, err := os.read_all_directory_by_path(strings.concatenate({data, "/packs"}, context.temp_allocator), context.temp_allocator)
	if err != nil { return }
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for file in files {
		if !strings.has_suffix(file.name, ".pack") { continue }
		opened, pack_err := pack.open(file.fullpath)
		if pack_err != nil {
			log.errorf("Cannot use %s: %v", file.fullpath, pack_err)
			continue
		}
		count := len(models.list)
		textures: map[u32]int
		for e in opened.entries {
			name := pack.text(opened, e.name)
			#partial switch e.kind {
			case .Model:
				append(&models.list, Model{name = name, tags = pack.text(opened, e.tags), source = len(models.packs), id = e.id})
			case .Texture:
				textures[e.id] = len(models.textures)
				append(&models.textures, Loaded_Texture{name = name, source = len(models.packs), id = e.id})
			}
		}
		log.infof("Pack: %s, %d models", file.name, len(models.list) - count)
		append(&models.packs, Loaded_Pack{pack = opened, name = strings.clone(file.name), textures = textures})
	}
	props_find(models)
}

// No loader thread and no GPU work may reference the models anymore.
@(private="file")
models_close :: proc(models: ^Models) {
	for &model in models.list {
		if model.state == .Ready {
			gpu.buffer_destroy(models.device, model.vertex_buffer)
			gpu.buffer_destroy(models.device, model.index_buffer)
		}
		model_forget(&model)
	}
	for texture in models.textures {
		if texture.state == .Ready { gpu.texture_destroy(models.device, texture.texture) }
		delete(texture.content.data)
	}
	for &p in models.packs {
		pack.close(&p.pack)
		delete(p.name)
		delete(p.textures)
	}
	clear(&models.packs)
	clear(&models.list)
	clear(&models.textures)
}

/*
Closes all packs, calls `change` with `data`, and opens the resulting packs. Invalidates all model and texture indices. Not during command
recording.
*/
models_reload :: proc(models: ^Models, data: $T, change: proc(data: T)) {
	Place :: struct { name: string, id: u32, position: [3]f64 }
	placed := make([dynamic]Place, context.temp_allocator)
	for p in models.placed {
		model := models.list[p.model]
		append(&placed, Place{strings.clone(models.packs[model.source].name, context.temp_allocator), model.id, p.position})
	}
	loader_forget(models.loader, models)
	gpu.device_wait_idle(models.device)
	models_close(models)
	change(data)
	models_open(models)

	clear(&models.placed)
	for p in placed {
		if index, found := models_find(models, p.name, p.id); found { append(&models.placed, Placed_Model{index, p.position}) }
	}
}

// Atomically replaces a pack file, or adds it if it doesn't exist.
models_replace_pack :: proc(models: ^Models, file, path: string) -> (err: os.Error) {
	Change :: struct { file, path: string, err: ^os.Error }
	models_reload(models, Change{file, path, &err}, proc(c: Change) {
		c.err^ = os.rename(c.file, c.path) // fails on Windows while the target is open
	})
	return
}

// `source` is the file name of the pack.
models_find :: proc(models: ^Models, source: string, id: u32) -> (index: int, found: bool) {
	for m, i in models.list { if m.id == id && models.packs[m.source].name == source { return i, true } }
	return
}

// Call after the loader stopped and the GPU is idle.
models_destroy :: proc(models: ^Models) {
	models_close(models)
	delete(models.packs)
	delete(models.list)
	delete(models.textures)
	delete(models.placed)
	delete(models.uploads)
	props_forget(&models.props)
}

@(private="file")
model_forget :: proc(model: ^Model) {
	// Views into `data`, until the upload.
	if model.data == nil {
		delete(model.versions)
		delete(model.parts)
	}
	delete(model.data)
	delete(model.materials)
	model.content, model.materials = {}, nil
}

// Requests a model. Call in every frame that uses it. It may only be drawn if this returns .Ready.
model_use :: proc(models: ^Models, index: int) -> Load_State {
	model := &models.list[index]
	model.last_used = models.now
	switch load_state(&model.state) {
	case .Empty:
		model.state = .Loading
		loader_add(models.loader, {run = model_read, owner = models, index = index})
		return .Loading
	case .Loading, .Loaded: return .Loading
	case .Failed:           return .Failed
	case .Ready:
	}
	result := Load_State.Ready
	for m in model.materials {
		for texture in ([3]int{m.color, m.normal, m.orm}) {
			if texture < 0 { continue }
			state := texture_use(models, texture)
			if state == .Failed { return .Failed }
			if state != .Ready  { result = .Loading }
		}
	}
	return result
}

// Likewise for a texture, by its index in `Models.textures`.
texture_use :: proc(models: ^Models, index: int) -> Load_State {
	texture := &models.textures[index]
	texture.last_used = models.now
	state := load_state(&texture.state)
	if state == .Empty {
		texture.state = .Loading
		loader_add(models.loader, {run = texture_read, owner = models, index = index})
	}
	return state if state == .Ready || state == .Failed else .Loading
}

@(private="file")
texture_read :: proc(owner: rawptr, index: int) {
	models  := (^Models)(owner)
	texture := &models.textures[index]
	err: pack.Error
	texture.content, err = pack.read_texture(models.packs[texture.source].pack, texture.id)
	if err != nil { log.errorf("Cannot load the texture %s: %v", texture.name, err) }
	load_done(&texture.state, err == nil)
}

@(private="file")
model_read :: proc(owner: rawptr, index: int) {
	read :: proc(models: ^Models, model: ^Model) -> pack.Error {
		p := models.packs[model.source]
		model.content   = pack.read_model(p.pack, model.id) or_return
		model.materials = make([]Model_Material, len(model.parts)) or_return
		if len(model.indices) == 0 && len(model.clusters) == 0 { return .Corrupt }
		for part, i in model.parts {
			material := pack.read_material(p.pack, part.material) or_return
			color, found := p.textures[material.color]
			if !found { return .Not_Found }
			normal := -1
			if material.normal != 0 {
				if normal, found = p.textures[material.normal]; !found { return .Not_Found }
			}
			orm := -1
			if material.orm != 0 {
				if orm, found = p.textures[material.orm]; !found { return .Not_Found }
			}
			model.materials[i] = {color, normal, orm, material.average_orm, material.cut, material.surface}
		}
		model.radius = 0
		for v in model.vertices {
			from := ([2]f32{f32(v.position.x), f32(v.position.y)} / 65535 - 0.5) * model.size.xy
			model.radius = max(model.radius, linalg.length(from))
		}
		return nil
	}
	models := (^Models)(owner)
	model  := &models.list[index]
	err    := read(models, model)
	if err != nil { log.errorf("Cannot load the model %s: %v", model.name, err) }
	load_done(&model.state, err == nil)
}

// Uploads loaded resources and evicts unused ones. Call every frame, before any use.
models_update :: proc(models: ^Models, cmd: ^gpu.Command_Buffer, dt: f64) {
	models.now   += min(dt, 0.1) // clamped, so that a stall doesn't evict resources still referenced by frames in flight
	models.frame += 1
	for i := 0; i < len(models.uploads); {
		if models.frame - models.uploads[i].frame < gpu.FRAMES_IN_FLIGHT {
			i += 1
			continue
		}
		gpu.buffer_destroy(models.device, models.uploads[i].buffer)
		unordered_remove(&models.uploads, i)
	}

	sent := 0
	for &texture in models.textures {
		#partial switch load_state(&texture.state) {
		case .Loaded:
			size := len(texture.content.pixels)
			if sent > 0 && sent + size > UPLOAD_PER_FRAME { continue }
			sent += size
			err := texture_send(models, cmd, &texture)
			if err != nil { log.errorf("Cannot create the texture %s: %v", texture.name, err) }
			delete(texture.content.data)
			texture.content.data, texture.content.pixels = nil, nil
			texture.state = .Ready if err == nil else .Failed
		case .Ready:
			if models.now - texture.last_used < KEEP_UNUSED { continue }
			gpu.texture_destroy(models.device, texture.texture)
			texture.state = .Empty
		}
	}
	for &model in models.list {
		#partial switch load_state(&model.state) {
		case .Loaded:
			err := model_send(models, &model)
			if err != nil { log.errorf("Cannot create the model %s: %v", model.name, err) }
			model.state = .Ready if err == nil else .Failed
		case .Ready:
			if models.now - model.last_used < KEEP_UNUSED { continue }
			gpu.buffer_destroy(models.device, model.vertex_buffer)
			gpu.buffer_destroy(models.device, model.index_buffer)
			model_forget(&model)
			model.state = .Empty
		}
	}
}

@(private="file")
texture_send :: proc(models: ^Models, cmd: ^gpu.Command_Buffer, t: ^Loaded_Texture) -> gpu.Error {
	@(static, rodata)
	FORMATS := [pack.Texture_Format]gpu.Format{.BC1 = .BC1_Srgb, .BC3 = .BC3_Srgb, .BC5 = .BC5_Unorm, .BC1_Linear = .BC1_Unorm}
	buffer := gpu.buffer_create_from(models.device, t.content.pixels) or_return
	append(&models.uploads, Texture_Upload{buffer, models.frame})
	t.texture = gpu.texture_create(models.device, {
		size    = {int(t.content.width), int(t.content.height)},
		format  = FORMATS[t.content.format],
		mipmaps = int(t.content.mipmaps),
	}) or_return
	t.index = gpu.texture_index(models.device, t.texture)
	gpu.cmd_copy_to_texture(cmd, buffer, 0, t.texture, all_mipmaps = true)
	return nil
}

@(private="file")
model_send :: proc(models: ^Models, model: ^Model) -> gpu.Error {
	model.vertex_buffer = gpu.buffer_create_from(models.device, model.vertices) or_return
	if len(model.clusters) == 0 {
		model.index_buffer = gpu.buffer_create_from(models.device, model.indices) or_return
	} else {
		clusters, triangles := slice.to_bytes(model.clusters), slice.to_bytes(model.triangles)
		model.index_buffer = gpu.buffer_create(models.device, len(clusters) + len(triangles)) or_return
		bytes := gpu.buffer_bytes(models.device, model.index_buffer)
		copy(bytes, clusters)
		copy(bytes[len(clusters):], triangles)
	}
	model.versions = slice.clone(model.versions)
	model.parts    = slice.clone(model.parts)
	delete(model.data)
	model.data, model.vertices, model.indices, model.clusters, model.triangles = nil, nil, nil, nil, nil
	return nil
}

// Empty for solid models, which are drawn by props.odin.
version_parts :: proc(model: Model, version: int) -> []pack.Part {
	if len(model.versions) == 0 { return nil }
	v := model.versions[min(version, len(model.versions) - 1)]
	return model.parts[v.first_part:][:v.part_count]
}

// The material of a part returned by `version_parts`.
part_material :: proc(models: ^Models, model: Model, version, part: int, constants: ^Model_Constants) {
	v := model.versions[min(version, len(model.versions) - 1)]
	m := model.materials[int(v.first_part) + part]
	constants.color       = models.textures[m.color].index
	constants.normal      = texture_or_none(models, m.normal)
	constants.orm         = texture_or_none(models, m.orm)
	for n, i in m.average_orm { constants.average_orm[i] = u8(clamp(n, 0, 1) * 255 + 0.5) }
	constants.cut         = m.cut
	constants.surface     = m.surface
	constants.tint        = 255
}

// Descriptor index of a resident texture.
texture_or_none :: proc(models: ^Models, index: int) -> u32 { return models.textures[index].index if index >= 0 else NO_TEXTURE }

// `version` is the LOD, 0 is the most detailed. With `glass`, only the glass is drawn, which is blended and must follow all opaque geometry.
models_draw :: proc(models: ^Models, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, version: int, glass := false) {
	if !glass { models.triangles = 0 }
	if len(models.placed) == 0 { return }
	gpu.cmd_set_pipeline(cmd, models.glass if glass else models.pipeline)
	order := slice.clone(models.placed[:], context.temp_allocator)
	if glass { // back to front
		eye := camera.position
		context.user_ptr = &eye
		slice.sort_by(order, proc(a, b: Placed_Model) -> bool {
			eye := (^[3]f64)(context.user_ptr)^
			return linalg.distance(a.position, eye) > linalg.distance(b.position, eye)
		})
	}
	for placed in order {
		if model_use(models, placed.model) != .Ready { continue }
		model := models.list[placed.model]
		constants := Model_Constants{
			frame    = frame,
			vertices = gpu.buffer_address(models.device, model.vertex_buffer),
			rotation = quaternion_f32(earth.orientation(earth.axes(placed.position))),
			position = vec3_f32(placed.position - camera.position),
			low      = model.low,
			size     = model.size,
		}
		for part, i in version_parts(model, version) {
			constants.uv_low, constants.uv_size = part.uv_low, part.uv_size
			part_material(models, model, version, i, &constants)
			if (constants.surface == .Glass) != glass { continue }
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw_indexed(cmd, model.index_buffer, int(part.first_index), int(part.index_count))
			models.triangles += int(part.index_count) / 3
		}
	}
}
