package truenorth

import "core:log"
import "core:strings"
import "forge:gpu"
import "pack"
import "vegetation"

// Close-range materials of the ground and of buildings, in the order of ground_material.slang. Resolved by tags from the packs.
Ground_Kind :: enum { Grass, Shrubs, Rock, Soil, Stones, Sand, Snow, Asphalt, Asphalt_New, Asphalt_Worn, Asphalt_Old, Rock_Volcanic, Sand_Desert,
	// Of buildings, see facade.slang.
	Roof_Tiles, Roof_Slate, Roof_Bitumen, Wall_Brick, Wall_Plaster, Wall_Concrete, Wall_Metal,
}

// The first tag is the purpose, and the others are the variant.
@(private="file", rodata)
TAGS := [Ground_Kind]string{
	.Grass = "grass", .Shrubs = "shrubs", .Rock = "rock", .Soil = "soil", .Stones = "stones", .Sand = "sand", .Snow = "snow", .Asphalt = "asphalt",
	.Asphalt_New = "asphalt new", .Asphalt_Worn = "asphalt worn", .Asphalt_Old = "asphalt old", .Rock_Volcanic = "rock volcanic",
	.Sand_Desert = "sand desert", .Roof_Tiles = "roof tiles", .Roof_Slate = "roof slate", .Roof_Bitumen = "roof bitumen", .Wall_Brick = "wall brick",
	.Wall_Plaster = "wall plaster", .Wall_Concrete = "wall concrete", .Wall_Metal = "wall metal",
}

Ground_Materials :: struct {
	list:       [Ground_Kind]Maybe(Pack_Material), // nil if no pack contains it
	grey, flat: u32, // fallback textures for non-resident materials
	buffers:    [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // [Ground_Kind]Ground_Material
}

Pack_Material :: struct {
	using material: pack.Material,
	textures:       [3]int, // color, normal and ORM, indices into Models.textures. The last one is -1 if the values are constant.
}

// Must match Material in shaders/common/frame.slang.
Ground_Material :: struct {
	average: [3]f32,
	color:   u32, // texture index
	normal:  u32,
	repeats: f32, // see pack.Material
	largest: f32,
	orm:     u32, // texture index, or NO_TEXTURE
	average_orm: [3]f32,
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

// Call again when the packs change. A missing variant is replaced by the general material with the same purpose.
materials_find :: proc(m: ^Ground_Materials, models: ^Models) {
	m.list = {}
	missing: bit_set[Ground_Kind]
	for &material, kind in m.list {
		found, err := material_find(models, TAGS[kind])
		if err == pack.Error(pack.Pack_Error.Not_Found) {
			missing += {kind}
			purpose, _, _ := strings.partition(TAGS[kind], " ")
			found, err = material_find(models, purpose)
		}
		switch {
		case err == nil:                                   material = found
		case err == pack.Error(pack.Pack_Error.Not_Found): // logged below
		case: log.errorf("Ground material %v is unusable, using flat colors: %v", kind, err)
		}
	}
	if missing != {} { log.warnf("Ground materials missing from data/packs, using a general one or flat colors: %v", missing) }
}

// The material that has all of these tags, and the fewest others.
@(private="file")
material_find :: proc(models: ^Models, wanted: string) -> (m: Pack_Material, err: pack.Error) {
	fewest := max(int)
	for p in models.packs {
		search: for e in p.entries {
			if e.kind != .Material { continue }
			tags := pack.text(p.pack, e.tags)
			rest := wanted
			for tag in strings.fields_iterator(&rest) { if !vegetation.has_tag(tags, tag) { continue search } }
			count := len(strings.fields(tags, context.temp_allocator))
			if count >= fewest { continue }
			from := pack.read_material(p.pack, e.id) or_return
			if from.repeats <= 0 { continue } // a material of a model
			color, has_color   := p.textures[from.color]
			normal, has_normal := p.textures[from.normal]
			if !has_color || !has_normal { return {}, .Corrupt }
			orm := -1
			if from.orm != 0 {
				has_orm: bool
				if orm, has_orm = p.textures[from.orm]; !has_orm { return {}, .Corrupt }
			}
			m, fewest = {from, {color, normal, orm}}, count
		}
	}
	return m, nil if fewest < max(int) else .Not_Found
}

// Returns the GPU address for this frame. Materials are flat colors until their textures are resident.
materials_update :: proc(m: ^Ground_Materials, models: ^Models, frame: gpu.Frame, height: f64) -> gpu.Address {
	VISIBLE_BELOW :: 60_000 // m. Above this only flat colors are visible, so the textures are evicted.
	table: [Ground_Kind]Ground_Material
	for &out, kind in table {
		out = {average = 0.2234, color = m.grey, normal = m.flat, repeats = 1, orm = NO_TEXTURE, average_orm = pack.DEFAULT_ORM} // value of GREY
		from := m.list[kind].? or_continue
		if height > VISIBLE_BELOW { continue }
		color, normal := texture_use(models, from.textures[0]), texture_use(models, from.textures[1])
		has_orm := from.textures[2] >= 0
		orm     := texture_use(models, from.textures[2]) if has_orm else .Ready
		if color != .Ready || normal != .Ready || orm != .Ready { continue }
		out = {
			average = from.average,
			color   = models.textures[from.textures[0]].index,
			normal  = models.textures[from.textures[1]].index,
			repeats = from.repeats,
			largest = from.largest,
			orm     = models.textures[from.textures[2]].index if has_orm else NO_TEXTURE,
			average_orm = from.average_orm,
		}
	}
	buffer := m.buffers[frame.index]
	(^[Ground_Kind]Ground_Material)(raw_data(gpu.buffer_bytes(models.device, buffer)))^ = table
	return gpu.buffer_address(models.device, buffer)
}
