package terrain_tool

import "../../pack"
import "../../terrain"
import "core:fmt"
import "core:image/jpeg"
import "core:os"
import "core:time"

/*
The lights of cities, from NASA's Black Marble: photos of a whole year by the satellite Suomi NPP, without clouds, moonlight and fires. The
version in gray only has what people turn on, so everything else is black.
*/
LIGHTS_FILE  :: "assets/earth/world_lights.bin"
LIGHTS_CACHE :: "black-marble"
LIGHTS_URL   :: "https://assets.science.nasa.gov/content/dam/science/esd/eo/images/imagerecords/144000/144897/BlackMarble_2016_3km_gray.jpg"

generate_world_lights :: proc() -> (ok: bool) {
	start := time.tick_now()
	fmt.println("Getting the satellite image, 3 MB...")
	path := cached(LIGHTS_CACHE + "/2016.jpg")
	if !download(LIGHTS_URL, path) { return }
	file, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil { print_broken(path); return }
	defer delete(file)
	image, image_err := jpeg.load_from_bytes(file)
	if image_err != nil { fmt.eprintln(image_err) }
	if image_err != nil || image.width * image.height != terrain.WORLD_LIGHTS_SIZE.x * terrain.WORLD_LIGHTS_SIZE.y { print_broken(path); return }
	defer jpeg.destroy(image)

	level := make([][3]f32, image.width * image.height)
	defer delete(level)
	for &light, i in level { light = f32(image.pixels[i * image.channels]) / 255 }

	blocks := make([dynamic]u8, 0, terrain.world_lights_bytes())
	defer delete(blocks)
	for mip in 0..<terrain.WORLD_LIGHTS_MIPS {
		size := terrain.world_lights_size(mip)
		if mip > 0 { pack.halve(level, terrain.world_lights_size(mip - 1), size) }
		append_bc1(&blocks, level, size)
	}
	compressed, err := terrain.world_colors_compress(blocks[:])
	defer delete(compressed)
	if err != nil { return }
	if write_err := os.write_entire_file(LIGHTS_FILE, compressed); write_err != nil {
		fmt.eprintfln("cannot write %s: %v", LIGHTS_FILE, write_err)
		return
	}
	fmt.printfln("%s: %.1f MB, in %.0f s", LIGHTS_FILE, f64(len(compressed)) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}
