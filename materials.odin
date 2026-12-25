package fsim

import "core:log"
import "forge:gpu"
import "pack"

// What the ground is made of, up close. In the order of ground_material.slang. They come from the packs, where they have these names.
Ground_Kind :: enum { Grass, Shrubs, Rock, Soil, Stones, Sand, Snow, Asphalt }

// Must match Material in shaders/common/frame.slang.
Ground_Material :: struct {
	average: [3]f32,
	color:   u32, // textures
	normal:  u32,
	repeats: f32, // see pack.Material
	largest: f32,
	_:       u32,
}

// If a pack isn't there or is broken, the ground only has colors.
materials_create :: proc(device: ^gpu.Device, models: ^Models) -> (buffer: gpu.Buffer, err: gpu.Error) {
	// One block of 4 x 4 pixels of a grey that is half as high as possible, and one that faces up.
	GREY :: [?]u8{128, 128, 0, 0, 0, 0, 0, 0, 0x10, 0x84, 0x10, 0x84, 0, 0, 0, 0}
	FLAT :: [?]u8{128, 128, 0, 0, 0, 0, 0, 0, 128, 128, 0, 0, 0, 0, 0, 0}
	grey, flat := GREY, FLAT
	no_color  := gpu.texture_create(device, {size = 4, format = .BC3_Srgb,  pixels = grey[:]}) or_return
	no_normal := gpu.texture_create(device, {size = 4, format = .BC5_Unorm, pixels = flat[:]}) or_return

	missing: bit_set[Ground_Kind]
	table: [Ground_Kind]Ground_Material
	for &m, kind in table {
		m = {average = 0.2234, color = gpu.texture_index(device, no_color), normal = gpu.texture_index(device, no_normal), repeats = 1} // of GREY
		loaded, load_err := ground_material_load(models, kind)
		if load_err == pack.Error(pack.Pack_Error.Not_Found) {
			missing += {kind}
			continue
		}
		if load_err != nil {
			log.errorf("The ground looks simple, as the packs have no usable material %v: %v", kind, load_err)
			continue
		}
		m = loaded
	}
	if missing != {} { log.warnf("The ground looks simple, as no pack in data/packs has these materials: %v", missing) }
	return gpu.buffer_create_from(device, ([^]Ground_Material)(&table)[:len(table)])
}

@(private="file")
ground_material_load :: proc(models: ^Models, kind: Ground_Kind) -> (m: Ground_Material, err: Load_Error) {
	names := [Ground_Kind]string{
		.Grass = "Grass", .Shrubs = "Shrubs", .Rock = "Rock", .Soil = "Soil", .Stones = "Stones", .Sand = "Sand", .Snow = "Snow", .Asphalt = "Asphalt",
	}
	for &p in models.packs {
		id, found := pack.find(p.pack, .Material, names[kind])
		if !found { continue }
		from := pack.read_material(p.pack, id) or_return
		if from.repeats <= 0 || from.normal == 0 { return m, pack.Error(pack.Pack_Error.Corrupt) }
		return {
			average = from.average,
			color   = texture_load(models.device, &p, from.color) or_return,
			normal  = texture_load(models.device, &p, from.normal) or_return,
			repeats = from.repeats,
			largest = from.largest,
		}, nil
	}
	return m, pack.Error(pack.Pack_Error.Not_Found)
}
