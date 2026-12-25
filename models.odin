package fsim

import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "earth"
import "folders"
import "forge:gpu"
import "pack"

// The models of all packs in data/packs. One only takes memory once something draws it.
Models :: struct {
	device:    ^gpu.Device,
	pipeline:  gpu.Pipeline,
	packs:     [dynamic]Loaded_Pack,
	list:      [dynamic]Model, // of all packs
	placed:    [dynamic]Placed_Model,
	triangles: int,            // in the last frame
}

Loaded_Pack :: struct {
	using pack: pack.Pack,
	name:       string, // of its file
	materials:  map[u32]Model_Material, // by id, those that are in memory
	textures:   map[u32]Loaded_Texture, // the same
}

Loaded_Texture :: struct {
	using header: pack.Texture_Header,
	index:        u32, // where shaders find it
}

Model_Material :: struct {
	color, normal: u32, // textures. `normal` is NO_TEXTURE if it has none.
	cut:           f32,
}

NO_TEXTURE :: max(u32)

Model :: struct {
	name, tags:        string,
	source:            int, // in `Models.packs`
	id:                u32,
	is_loaded, broken: bool,

	// Only when loaded.
	using content:     pack.Model, // without its vertices and indices, as those are here:
	vertex_buffer:     gpu.Buffer,
	index_buffer:      gpu.Buffer,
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
	position:        [3]f32, // relative to the camera
	low, size:       [3]f32,
	uv_low, uv_size: [2]f32,
	color, normal:   u32,
	cut:             f32,
	trees, lights:   gpu.Address, // only for forests, instead of `rotation` and `position`
}

models_create :: proc(models: ^Models, device: ^gpu.Device) -> gpu.Error {
	models.device   = device
	models.pipeline = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/model.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		depth_write   = true,
	}) or_return

	data, found := folders.data()
	if !found { return nil }
	files, err := os.read_all_directory_by_path(strings.concatenate({data, "/packs"}, context.temp_allocator), context.temp_allocator)
	if err != nil { return nil }
	slice.sort_by(files, proc(a, b: os.File_Info) -> bool { return a.name < b.name })
	for file in files {
		if !strings.has_suffix(file.name, ".pack") { continue }
		opened, pack_err := pack.open(file.fullpath)
		if pack_err != nil {
			log.errorf("Cannot use %s: %v", file.fullpath, pack_err)
			continue
		}
		count := len(models.list)
		for e in opened.entries {
			if e.kind != .Model { continue }
			append(&models.list, Model{name = pack.text(opened, e.name), tags = pack.text(opened, e.tags), source = len(models.packs), id = e.id})
		}
		log.infof("Pack: %s, %d models", file.name, len(models.list) - count)
		append(&models.packs, Loaded_Pack{pack = opened, name = strings.clone(file.name)})
	}
	return nil
}

// Destroying the device takes care of what is on the graphics card.
models_destroy :: proc(models: ^Models) {
	for model in models.list { delete(model.data) }
	for &p in models.packs {
		pack.close(&p.pack)
		delete(p.name)
		delete(p.materials)
		delete(p.textures)
	}
	delete(models.packs)
	delete(models.list)
	delete(models.placed)
}

// Reads it from the disk the first time. False if it can't be used.
model_load :: proc(models: ^Models, index: int) -> (ok: bool) {
	model := &models.list[index]
	if model.is_loaded || model.broken { return model.is_loaded }

	load :: proc(models: ^Models, model: ^Model) -> (err: Load_Error) {
		p := &models.packs[model.source]
		data, read_err := pack.read_model(p.pack, model.id)
		if read_err != nil { return read_err }
		model.content = data
		for part in data.parts {
			if part.material in p.materials { continue }
			material, material_err := pack.read_material(p.pack, part.material)
			if material_err != nil { return material_err }
			loaded := Model_Material{normal = NO_TEXTURE, cut = material.cut}
			loaded.color = texture_load(models.device, p, material.color) or_return
			if material.normal != 0 { loaded.normal = texture_load(models.device, p, material.normal) or_return }
			p.materials[part.material] = loaded
		}
		if len(data.indices) == 0 { return pack.Error(pack.Pack_Error.Corrupt) }
		vertices, vertex_err := gpu.buffer_create_from(models.device, data.vertices)
		if vertex_err != nil { return vertex_err }
		indices, index_err := gpu.buffer_create_from(models.device, data.indices)
		if index_err != nil { return index_err }
		model.vertex_buffer, model.index_buffer = vertices, indices
		return nil
	}
	if err := load(models, model); err != nil {
		log.errorf("Cannot use the model %s: %v", model.name, err)
		model.broken = true
		return false
	}
	model.is_loaded = true
	return true
}

Load_Error :: union #shared_nil { pack.Error, gpu.Error }

texture_load :: proc(device: ^gpu.Device, p: ^Loaded_Pack, id: u32) -> (index: u32, err: Load_Error) {
	if known, found := p.textures[id]; found { return known.index, nil }
	texture, read_err := pack.read_texture(p.pack, id)
	if read_err != nil { return 0, read_err }
	defer delete(texture.data)

	@(static, rodata)
	FORMATS := [pack.Texture_Format]gpu.Format{.BC1 = .BC1_Srgb, .BC3 = .BC3_Srgb, .BC5 = .BC5_Unorm}
	created, create_err := gpu.texture_create(device, {
		size    = {int(texture.width), int(texture.height)},
		format  = FORMATS[texture.format],
		pixels  = texture.pixels,
		mipmaps = int(texture.mipmaps),
	})
	if create_err != nil { return 0, create_err }
	index = gpu.texture_index(device, created)
	p.textures[id] = {texture.header, index}
	return index, nil
}

version_parts :: proc(model: Model, version: int) -> []pack.Part {
	v := model.versions[min(version, len(model.versions) - 1)]
	return model.parts[v.first_part:][:v.part_count]
}

// `version` is 0 for the most detailed one.
models_draw :: proc(models: ^Models, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, version: int) {
	models.triangles = 0
	if len(models.placed) == 0 { return }
	gpu.cmd_set_pipeline(cmd, models.pipeline)
	for placed in models.placed {
		if !model_load(models, placed.model) { continue }
		model := models.list[placed.model]
		p     := models.packs[model.source]
		constants := Model_Constants{
			frame    = frame,
			vertices = gpu.buffer_address(models.device, model.vertex_buffer),
			rotation = quaternion_f32(earth.orientation(earth.axes(placed.position))),
			position = vec3_f32(placed.position - camera.position),
			low      = model.low,
			size     = model.size,
		}
		for part in version_parts(model, version) {
			material := p.materials[part.material]
			constants.uv_low, constants.uv_size = part.uv_low, part.uv_size
			constants.color, constants.normal, constants.cut = material.color, material.normal, material.cut
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw_indexed(cmd, model.index_buffer, int(part.first_index), int(part.index_count))
			models.triangles += int(part.index_count) / 3
		}
	}
}
