package generator

import "../pack"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

/*
Generates the shrub and herb models in default.pack from glTF files by Poly Haven. The files have JPEG textures, so the opacity of the leaves is a
separate download.
*/
DEFAULT_PACK  :: "packs/default.pack"
PLANTS_CACHE  :: "plants"
PLANTS_SERVER :: "https://dl.polyhaven.org/file/ph-assets/Models"

Plant :: struct {
	source:  string,
	nodes:   []string, // the variants to include, as suffixes of `source`
	tags:    string,   // the layer in forests.odin of the game, followed by the genus and native biome, see earth/plants.txt of the essentials repository
	details: [3]pack.Detail,
	scale:   f32,
}

@(private="file") SHRUB :: [3]pack.Detail{{9_000, 2_500}, {4_000, 900}, {1_000, 250}}
@(private="file") HERB  :: [3]pack.Detail{{5_000, 0}, {1_500, 0}, {300, 0}}

@(rodata)
PLANTS := []Plant{
	{"searsia_lucida",      {"_a_LOD0", "_c_LOD0", "_e_LOD0"}, "shrub searsia fynbos",    SHRUB, 1},
	{"searsia_burchellii",  {"_medium_LOD0", "_small_LOD0"},   "shrub searsia karoo",     SHRUB, 1},
	{"othonna_cerarioides", {"_a", "_c", "_e"},                "shrub othonna karoo",     SHRUB, 1},
	{"wild_rooibos_bush",   {"_a", "_b"},                      "shrub aspalathus fynbos", SHRUB, 1},
	{"shrub_02",            {"_a", "_c"},                      "shrub undergrowth",       SHRUB, 1}, // unidentified species

	{"dandelion_01",        {"_a_LOD0", "_b_LOD0", "_c_LOD0"}, "herb dandelion",          HERB,  1},
	{"fern_02",             {"_b", "_c", "_a"},                "herb fern",               HERB,  1},
	{"nettle_plant",        {"_tall_a_LOD0", "_tall_b_LOD0"},  "herb nettle",             HERB,  4}, // the source is 22 cm tall
	{"weed_plant_02",       {"_a_LOD0", "_b_LOD0"},            "herb ruderal",            HERB,  1}, // unidentified species
	{"shrub_03",            {"_a", "_b"},                      "herb ruderal",            HERB,  1}, // likewise
	{"grass_medium_02",     {"_d", "_e"},                      "herb grass",              HERB,  1.6}, // tussock grasses are taller than the source
	{"anthurium_botany_01", {"_a", "_c"},                      "herb anthurium",          HERB,  1},
}

generate_plants :: proc() -> (ok: bool) {
	start := time.tick_now()
	names: [dynamic]string
	defer delete(names)
	for p in PLANTS { for node in p.nodes { append(&names, fmt.aprintf("%s%s", p.source, node)) } }
	b := default_pack_without(.Model, names[:]) or_return
	defer pack.builder_destroy(&b)

	Files :: struct { gltf, opacity: string, ok: bool }
	files := make([]Files, len(PLANTS))
	defer delete(files)
	parallel(len(PLANTS), 6, &files, proc(files: ^[]Files, index: int) {
		gltf, opacity, ok := plant_files(PLANTS[index].source)
		files[index] = {strings.clone(gltf), strings.clone(opacity), ok}
	})

	first := 0
	for p, i in PLANTS {
		if !files[i].ok { return } // the error has already been reported
		options := pack.Import_Options{
			details       = p.details,
			pixels        = 512,
			leaves_pixels = 1024,
			scale         = p.scale,
			foliage       = true,
			low           = true,
			packed_occlusion = true,
			author        = fmt.tprintf("%s by Poly Haven (polyhaven.com/a/%s), CC0", p.source, p.source),
			nodes         = names[first:][:len(p.nodes)],
			opacity       = files[i].opacity,
		}
		first += len(p.nodes)
		if problem, failed := pack.add_gltf(&b, files[i].gltf, p.tags, options).?; failed {
			fmt.eprintfln("cannot import %s: %s", files[i].gltf, problem)
			return
		}
		fmt.printfln("%s: %d models", p.source, len(p.nodes))
	}
	return default_pack_write(&b, start)
}

// Downloads the files that the importer uses. The folder structure is the one of the references in the glTF file.
@(private="file")
plant_files :: proc(name: string) -> (gltf, opacity: string, ok: bool) {
	file :: proc(name, local, remote: string) -> (path: string, ok: bool) {
		path = cached(fmt.tprintf(PLANTS_CACHE + "/%s/%s", name, local))
		return path, download(fmt.tprintf("%s/%s", PLANTS_SERVER, remote), path)
	}
	gltf = file(name, fmt.tprintf("%s.gltf", name), fmt.tprintf("gltf/1k/%s/%s_1k.gltf", name, name)) or_return
	file(name, fmt.tprintf("%s.bin", name), fmt.tprintf("gltf/1k/%s/%s.bin", name, name)) or_return
	for kind in ([]string{"diff", "nor_gl", "arm"}) {
		file(name, fmt.tprintf("textures/%s_%s_1k.jpg", name, kind), fmt.tprintf("jpg/1k/%s/%s_%s_1k.jpg", name, name, kind)) or_return
	}
	opacity = file(name, fmt.tprintf("textures/%s_alpha_1k.png", name), fmt.tprintf("png/1k/%s/%s_alpha_1k.png", name, name)) or_return
	return gltf, opacity, true
}

// The contents of default.pack, without the entries that are about to be replaced.
default_pack_without :: proc(kind: pack.Kind, names: []string) -> (b: pack.Builder, ok: bool) {
	b = pack.builder_create()
	defer if !ok { pack.builder_destroy(&b) }
	if !os.exists(essential(DEFAULT_PACK)) { return b, true }
	old, err := pack.open(essential(DEFAULT_PACK))
	if err == nil { err = pack.builder_add_pack(&b, old) }
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", essential(DEFAULT_PACK), err)
		return
	}
	defer pack.close(&old)
	ids := make([dynamic]u32, context.temp_allocator)
	for name in names { append(&ids, pack.find(old, kind, name) or_continue) }
	if problem, failed := pack.builder_remove(&b, old, ..ids[:]).?; failed {
		fmt.eprintfln("cannot replace the entries of %s: %s", essential(DEFAULT_PACK), problem)
		return
	}
	return b, true
}

default_pack_write :: proc(b: ^pack.Builder, start: time.Tick) -> (ok: bool) {
	if err := pack.builder_write(b, essential(DEFAULT_PACK)); err != nil {
		fmt.eprintfln("cannot write %s: %v", essential(DEFAULT_PACK), err)
		return
	}
	size: i64
	if info, err := os.stat(essential(DEFAULT_PACK), context.temp_allocator); err == nil { size = info.size }
	fmt.printfln("%s: %.1f MB, in %.0f s", essential(DEFAULT_PACK), f64(size) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}
