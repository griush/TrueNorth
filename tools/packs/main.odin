package packs_tool

import "../../pack"
import "core:fmt"
import "core:os"
import "core:time"

/*
Makes assets/packs/trees.pack from the models in assets/models, until the game can add models to packs by itself: ./build.sh packs

All the work is in package pack. This is only the list of what goes in.
*/
@(rodata)
TREES := []Source{
	{"assets/models/vegetation/fir_tree_01/fir_tree_01.gltf",       "tree cold"},
	{"assets/models/vegetation/pine_tree_01/pine_tree_01.gltf",     "tree mediterranean temperate"},
	{"assets/models/vegetation/jacaranda_tree/jacaranda_tree.gltf", "tree yungas gardens"},
}

Source :: struct {
	path: string,
	tags: string, // for plants, those in assets/earth/plants.txt
}

main :: proc() {
	if !make_pack("assets/packs/trees.pack", TREES) { os.exit(1) }
}

make_pack :: proc(path: string, sources: []Source) -> (ok: bool) {
	b := pack.builder_create()
	defer pack.builder_destroy(&b)
	for source in sources {
		start := time.tick_now()
		if problem := pack.add_gltf(&b, source.path, source.tags); problem != nil {
			fmt.eprintfln("%s: %s", source.path, problem)
			return
		}
		fmt.printfln("%s, in %.0f s", source.path, time.duration_seconds(time.tick_since(start)))
		free_all(context.temp_allocator)
	}
	if err := pack.builder_write(&b, path); err != nil {
		fmt.eprintfln("cannot write %s: %v", path, err)
		return
	}
	size: i64
	if info, err := os.stat(path, context.temp_allocator); err == nil { size = info.size }
	fmt.printfln("%s: %.1f MB", path, f64(size) / 1e6)
	return true
}
