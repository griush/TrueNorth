package fsim

import "core:log"
import "forge:gpu"
import "pack"

// Close-range ground materials, in the order of ground_material.slang. Resolved by name from the packs.
Ground_Kind :: enum { Grass, Shrubs, Rock, Soil, Stones, Sand, Snow, Asphalt, Asphalt_New, Asphalt_Worn, Asphalt_Old }

Ground_Materials :: struct {
	list:       [Ground_Kind]Maybe(Pack_Material), // nil if no pack contains it
	grey, flat: u32, // fallback textures for non-resident materials
	buffers:    [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // [Ground_Kind]Ground_Material
}

Pack_Material :: struct {
	using material: pack.Material,
	textures:       [2]int, // color and normal, indices into Models.textures
}

// Must match Material in shaders/common/frame.slang.
Ground_Material :: struct {
	average: [3]f32,
	color:   u32, // texture index
	normal:  u32,
	repeats: f32, // see pack.Material
	largest: f32,
	_:       u32,
}

// Missing or corrupt packs degrade to untextured ground colors.
materials_create :: proc(m: ^Ground_Materials, device: ^gpu.Device, models: ^Models) -> gpu.Error {
	// BC block with constant gray and medium height, and one with a flat normal.
	GREY :: [?]u8{128, 128, 0, 0, 0, 0, 0, 0, 0x10, 0x84, 0x10, 0x84, 0, 0, 0, 0}
	FLAT :: [?]u8{128, 128, 0, 0, 0, 0, 0, 0, 128, 128, 0, 0, 0, 0, 0, 0}
	grey, flat := GREY, FLAT
	no_color  := gpu.texture_create(device, {size = 4, format = .BC3_Srgb,  pixels = grey[:]}) or_return
	no_normal := gpu.texture_create(device, {size = 4, format = .BC5_Unorm, pixels = flat[:]}) or_return
	m.grey, m.flat = gpu.texture_index(device, no_color), gpu.texture_index(device, no_normal)
	for &buffer in m.buffers { buffer = gpu.buffer_create(device, size_of([Ground_Kind]Ground_Material)) or_return }
	materials_find(m, models)
	return nil
}

// Call again when the packs change.
materials_find :: proc(m: ^Ground_Materials, models: ^Models) {
	m.list = {}
	missing: bit_set[Ground_Kind]
	for &material, kind in m.list {
		found, err := material_find(models, kind)
		switch {
		case err == nil:                             material = found
		case err == pack.Error(pack.Pack_Error.Not_Found): missing += {kind}
		case: log.errorf("Ground material %v is unusable, using flat colors: %v", kind, err)
		}
	}
	if missing != {} { log.warnf("Ground materials missing from data/packs, using flat colors: %v", missing) }
}

@(private="file")
material_find :: proc(models: ^Models, kind: Ground_Kind) -> (m: Pack_Material, err: pack.Error) {
	names := [Ground_Kind]string{
		.Grass = "Grass", .Shrubs = "Shrubs", .Rock = "Rock", .Soil = "Soil", .Stones = "Stones", .Sand = "Sand", .Snow = "Snow", .Asphalt = "Asphalt",
		.Asphalt_New = "Asphalt new", .Asphalt_Worn = "Asphalt worn", .Asphalt_Old = "Asphalt old",
	}
	for p in models.packs {
		id   := pack.find(p.pack, .Material, names[kind]) or_continue
		from := pack.read_material(p.pack, id) or_return
		if from.repeats <= 0 { continue } // a material of a model, such as "Rock"
		color, has_color   := p.textures[from.color]
		normal, has_normal := p.textures[from.normal]
		if !has_color || !has_normal { return m, .Corrupt }
		return {from, {color, normal}}, nil
	}
	return m, .Not_Found
}

// Returns the GPU address for this frame. Materials are flat colors until their textures are resident.
materials_update :: proc(m: ^Ground_Materials, models: ^Models, frame: gpu.Frame, height: f64) -> gpu.Address {
	VISIBLE_BELOW :: 60_000 // m. Above this only flat colors are visible, so the textures are evicted.
	table: [Ground_Kind]Ground_Material
	for &out, kind in table {
		out = {average = 0.2234, color = m.grey, normal = m.flat, repeats = 1} // value of GREY
		from := m.list[kind].? or_continue
		if height > VISIBLE_BELOW { continue }
		color, normal := texture_use(models, from.textures[0]), texture_use(models, from.textures[1])
		if color != .Ready || normal != .Ready { continue }
		out = {
			average = from.average,
			color   = models.textures[from.textures[0]].index,
			normal  = models.textures[from.textures[1]].index,
			repeats = from.repeats,
			largest = from.largest,
		}
	}
	buffer := m.buffers[frame.index]
	(^[Ground_Kind]Ground_Material)(raw_data(gpu.buffer_bytes(models.device, buffer)))^ = table
	return gpu.buffer_address(models.device, buffer)
}
