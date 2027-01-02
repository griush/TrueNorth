package truenorth

import "core:log"
import "core:mem/virtual"
import "forge:gpu"
import "gltf"
import "pack"

/*
Textures of an aircraft, read from its .glb and compressed on the threads of the loader. Until they are ready, the aircraft is drawn with the plain
colors of its materials.
*/
Aircraft_Texture :: struct {
	kind:     Aircraft_Texture_Kind,
	path:     string, // of the .glb
	material: int, // in that: the first one that uses it
	state:    Load_State, // atomic
	blocks:   []u8, // with all mipmaps, until the upload
	size:     [2]int,
	texture:  gpu.Texture,
	index:    u32, // bindless descriptor index
	upload:   gpu.Buffer, // while the GPU copies it
	frames:   int, // since then
}

Aircraft_Texture_Kind :: enum { Color, Normal, Orm }

MOST_AIRCRAFT_PIXELS :: 4096 // per side. Larger textures are reduced.

// Indices of the textures of each material, or -1. Materials can share them: the color of the material tints its texture.
aircraft_textures_find :: proc(model: ^Aircraft_Model, files: []Aircraft_File) {
	allocator := virtual.arena_allocator(&model.arena)
	all       := make([dynamic][Aircraft_Texture_Kind]int, allocator)
	textures  := make([dynamic]Aircraft_Texture, allocator)
	for file in files {
		own := len(textures) // the first one of this file
		for m, i in file.scene.materials {
			found: [Aircraft_Texture_Kind]int
			for &number, kind in found {
				number = -1
				if !has_map(m, kind) { continue }
				for t, n in textures[own:] { if t.kind == kind && same_map(file.scene.materials[t.material], m, kind) { number = own + n } }
				if number >= 0 { continue }
				number = len(textures)
				append(&textures, Aircraft_Texture{kind = kind, path = file.path, material = i})
			}
			append(&all, found)
		}
	}
	model.materials, model.textures = all[:], textures[:]

	has_map :: proc(m: gltf.Scene_Material, kind: Aircraft_Texture_Kind) -> bool {
		switch kind {
		case .Color:  return m.color_map >= 0
		case .Normal: return m.normal_map >= 0
		case .Orm:    return m.rough_map >= 0 || m.open_map >= 0
		}
		return false
	}
	same_map :: proc(a, b: gltf.Scene_Material, kind: Aircraft_Texture_Kind) -> bool {
		switch kind {
		case .Color:  return a.color_map == b.color_map
		case .Normal: return a.normal_map == b.normal_map
		case .Orm: // also depends on the normal map, see `pack.append_orm_mipmaps`
			return a.rough_map == b.rough_map && a.open_map == b.open_map && a.normal_map == b.normal_map && a.roughness == b.roughness && a.metalness == b.metalness
		}
		return false
	}
}

// Starts loading them. The model must not move afterwards, and `aircraft_model_destroy` waits for the threads.
aircraft_textures_load :: proc(model: ^Aircraft_Model, loader: ^Loader) {
	model.loader = loader
	for &texture, i in model.textures {
		texture.state = .Loading
		loader_add(loader, {run = aircraft_texture_read, owner = model, index = i, slow = true})
	}
}

@(private="file")
aircraft_texture_read :: proc(owner: rawptr, index: int) {
	model   := (^Aircraft_Model)(owner)
	texture := &model.textures[index]
	problem := read(texture.path, texture)
	if text, failed := problem.?; failed { log.errorf("%s: cannot load a texture: %s", texture.path, text) }
	load_done(&texture.state, problem == nil)

	read :: proc(path: string, texture: ^Aircraft_Texture) -> (problem: gltf.Problem) {
		result := make([dynamic]u8) // outlives the arena
		work: virtual.Arena
		defer virtual.arena_destroy(&work)
		context.allocator = virtual.arena_allocator(&work)
		defer if problem != nil { delete(result) }

		source   := gltf.open(path) or_return
		material := source.materials[texture.material]
		normal:  gltf.Image
		if bumps, has := material.normalTexture.?; has && texture.kind != .Color {
			normal = gltf.read_image(source, bumps) or_return
			for &p in normal.pixels { p = p * 2 - 1 }
		}
		switch texture.kind {
		case .Color:
			color := gltf.read_image(source, material.pbrMetallicRoughness.baseColorTexture.?) or_return
			for &p in color.pixels { for c in 0..<3 { p[c] = pack.to_linear(p[c]) } }
			color = pack.resize(color, MOST_AIRCRAFT_PIXELS)
			pack.append_mipmaps(&result, color.pixels, color.size, .BC1)
			texture.size = color.size
		case .Normal:
			normal = pack.resize(normal, MOST_AIRCRAFT_PIXELS)
			pack.append_mipmaps(&result, normal.pixels, normal.size, .BC5)
			texture.size = normal.size
		case .Orm:
			orm, _ := pack.read_orm(source, material, MOST_AIRCRAFT_PIXELS) or_return
			if normal.size != {} { normal = pack.resize(normal, max(orm.size.x, orm.size.y)) }
			pack.append_orm_mipmaps(&result, orm.pixels, normal.pixels if normal.size == orm.size else nil, orm.size)
			texture.size = orm.size
		}
		texture.blocks = result[:]
		return nil
	}
}

// Call every frame, before drawing the model.
aircraft_textures_upload :: proc(model: ^Aircraft_Model, device: ^gpu.Device, cmd: ^gpu.Command_Buffer) {
	sent := false // one per frame, as they are large
	for &texture in model.textures {
		#partial switch load_state(&texture.state) {
		case .Loaded:
			if sent { continue }
			sent = true
			err := send(&texture, device, cmd)
			if err != nil { log.errorf("%s: cannot create a texture: %v", texture.path, err) }
			delete(texture.blocks)
			texture.blocks = nil
			texture.state  = .Ready if err == nil else .Failed
		case .Ready:
			if texture.upload == {} { continue }
			texture.frames += 1
			if texture.frames <= gpu.FRAMES_IN_FLIGHT { continue }
			gpu.buffer_destroy(device, texture.upload)
			texture.upload = {}
		}
	}

	send :: proc(texture: ^Aircraft_Texture, device: ^gpu.Device, cmd: ^gpu.Command_Buffer) -> gpu.Error {
		@(static, rodata)
		FORMATS := [Aircraft_Texture_Kind]gpu.Format{.Color = .BC1_Srgb, .Normal = .BC5_Unorm, .Orm = .BC1_Unorm}
		texture.upload  = gpu.buffer_create_from(device, texture.blocks) or_return
		texture.texture = gpu.texture_create(device, {size = texture.size, format = FORMATS[texture.kind], mipmaps = pack.mipmap_count(texture.size)}) or_return
		texture.index   = gpu.texture_index(device, texture.texture)
		gpu.cmd_copy_to_texture(cmd, texture.upload, 0, texture.texture, all_mipmaps = true)
		return nil
	}
}

// `model` can be nil.
aircraft_textures_loading :: proc(model: ^Aircraft_Model) -> bool {
	if model == nil { return false }
	for &texture in model.textures {
		state := load_state(&texture.state)
		if state == .Loading || state == .Loaded { return true }
	}
	return false
}

// Descriptor index of a texture of this material, or NO_TEXTURE.
aircraft_texture :: proc(model: ^Aircraft_Model, material: int, kind: Aircraft_Texture_Kind) -> u32 {
	number := model.materials[material][kind]
	if number < 0 || load_state(&model.textures[number].state) != .Ready { return NO_TEXTURE }
	return model.textures[number].index
}

// The GPU must be done with them.
aircraft_textures_destroy :: proc(model: ^Aircraft_Model, device: ^gpu.Device) {
	if model.loader != nil { loader_forget(model.loader, model) }
	for texture in model.textures {
		delete(texture.blocks)
		if texture.texture != {} { gpu.texture_destroy(device, texture.texture) }
		if texture.upload  != {} { gpu.buffer_destroy(device, texture.upload) }
	}
}
