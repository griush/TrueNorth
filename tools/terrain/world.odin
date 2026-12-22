package terrain_tool

import "../../terrain"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:time"

/*
The whole Earth with little detail, which is built into the game. Regions fill in the detail.

Heights are from ETOPO 2022, by NOAA: land, ice and sea floor, one for every arcminute, or 1.9 km. It doesn't
say what is sea, as some land is lower than that. So coastlines come from Natural Earth, a map of the world.
*/
WORLD_FILE      :: "assets/world.terrain"
WORLD_MAX_LEVEL :: terrain.WORLD_MAX_LEVEL
WORLD_HEIGHTS   :: "data/cache/etopo-2022/ETOPO_2022_v1_60s_N90W180_surface.tif"
WORLD_COASTS    :: "data/cache/natural-earth/ne_10m_land.zip"

WORLD_HEIGHTS_URL :: "https://www.ngdc.noaa.gov/mgg/global/relief/ETOPO2022/data/60s/60s_surface_elev_gtif/ETOPO_2022_v1_60s_N90W180_surface.tif"
WORLD_COASTS_URL  :: "https://naciscdn.org/naturalearth/10m/physical/ne_10m_land.zip"

// Both are free to use without any condition, but it's fair to say who made them.
WORLD_NOTICE :: `Whole Earth: ETOPO 2022 by NOAA National Centers for Environmental Information, and coastlines made with Natural Earth.`

WORLD_WIDTH  :: 360 * 60
WORLD_HEIGHT :: 180 * 60

// Row by row, from the north pole and longitude -180.
World :: struct {
	heights: []f32,
	land:    []bool,
}

generate_world :: proc() -> (ok: bool) {
	start := time.tick_now()
	for folder in ([]string{"data/cache/etopo-2022", "data/cache/natural-earth"}) {
		if err := os.make_directory_all(folder); err != nil && err != .Exist {
			fmt.eprintfln("cannot make the folder %s: %v", folder, err)
			return
		}
	}
	fmt.println("Getting the source data, 470 MB...")
	download(WORLD_HEIGHTS_URL, WORLD_HEIGHTS) or_return
	download(WORLD_COASTS_URL,  WORLD_COASTS)  or_return

	world := World{
		heights = make([]f32,  WORLD_WIDTH * WORLD_HEIGHT),
		land    = make([]bool, WORLD_WIDTH * WORLD_HEIGHT),
	}
	defer { delete(world.heights); delete(world.land) }
	if !world_load(world) {
		fmt.eprintln("cannot read the source data. If you delete it, it will be downloaded again.")
		return
	}

	generate_world_colors(world.land) or_return

	tiles := make([dynamic]terrain.Tile)
	defer delete(tiles)
	for level in u8(0)..=WORLD_MAX_LEVEL {
		for face in terrain.Face {
			for y in 0..<u32(1) << level {
				for x in 0..<u32(1) << level { append(&tiles, terrain.Tile{face, level, x, y}) }
			}
		}
	}
	return write_region(WORLD_FILE, {
		min_level     = 0,
		max_level     = WORLD_MAX_LEVEL,
		// In steps of 3 m, as the file must stay small. Like for other regions, height 0 is exact.
		height_offset = -1050,
		height_scale  = 3,
		height_zero   = .EGM2008,
		area          = {-90, -180, 90, 180},
	}, tiles[:], WORLD_NOTICE, &world, world_tile_heights, start)
}

world_load :: proc(world: World) -> (ok: bool) {
	{
		file, err := os.read_entire_file(WORLD_HEIGHTS, context.allocator)
		if err != nil { return }
		defer delete(file)
		tiff_decode(file, WORLD_WIDTH, WORLD_HEIGHT, 256, world.heights) or_return
	}

	// Needs the program `unzip`.
	state, shapes, _, err := os.process_exec({command = {"unzip", "-p", WORLD_COASTS, "ne_10m_land.shp"}}, context.allocator)
	defer delete(shapes)
	if err != nil || state.exit_code != 0 { return }
	draw_land(shapes, world.land) or_return

	for &land, i in world.land {
		// Ice floating around Antarctica and tiny islands are not on the map.
		land ||= world.heights[i] > 0
	}

	// The two sources don't agree exactly on where coasts are, so some land has the depth of the sea next to it.
	// Real land that is lower than the sea is either further away from it, or only a few meters lower.
	for row in 0..<WORLD_HEIGHT {
		for column in 0..<WORLD_WIDTH {
			height := &world.heights[row * WORLD_WIDTH + column]
			if !world.land[row * WORLD_WIDTH + column] || height^ >= -10 { continue }
			search: for y in max(row - 4, 0)..=min(row + 4, WORLD_HEIGHT - 1) {
				for x in column - 4..=column + 4 {
					if !world.land[y * WORLD_WIDTH + x %% WORLD_WIDTH] {
						height^ = 1
						break search
					}
				}
			}
		}
	}
	return true
}

/*
Fills in what is land, from a file in the "shapefile" format: outlines of land, and of water inside it, as long
lists of points. A place is on land when a line from there to the west crosses an odd number of outlines. So for
each row we collect all crossings, sort them, and everything from the 1st to the 2nd is land, 3rd to 4th, etc.
*/
draw_land :: proc(file: []u8, land: []bool) -> (ok: bool) {
	number :: proc(file: []u8, at: int, $T: typeid) -> (value: T, ok: bool) {
		if at < 0 || at + size_of(T) > len(file) { return }
		return slice.to_type(file[at:], T)
	}

	crossings := make([][dynamic]f32, WORLD_HEIGHT)
	defer {
		for row in crossings { delete(row) }
		delete(crossings)
	}
	for at := 100; at < len(file); {
		shape := at + 8
		size  := int(number(file, at + 4, i32be) or_return) * 2
		if size < 44 || (number(file, shape, i32le) or_return) != 5 { return } // 5 = polygons
		outline_count := int(number(file, shape + 36, i32le) or_return)
		point_count   := int(number(file, shape + 40, i32le) or_return)
		points        := shape + 44 + outline_count * 4
		for outline in 0..<outline_count {
			first := int(number(file, shape + 44 + outline * 4, i32le) or_return)
			end   := point_count
			if outline + 1 < outline_count { end = int(number(file, shape + 48 + outline * 4, i32le) or_return) }

			previous: [2]f64
			for i in first..<end {
				p := [2]f64{
					f64(number(file, points + i * 16,     f64le) or_return),
					f64(number(file, points + i * 16 + 8, f64le) or_return),
				}
				p = {p.x + 180, 90 - p.y} * 60 // now in pixels
				defer previous = p
				if i == first { continue }
				top, bottom := min(p.y, previous.y), max(p.y, previous.y)
				for row in max(int(math.ceil(top - 0.5)), 0)..<min(int(math.ceil(bottom - 0.5)), WORLD_HEIGHT) {
					t := (f64(row) + 0.5 - previous.y) / (p.y - previous.y)
					append(&crossings[row], f32(math.lerp(previous.x, p.x, t)))
				}
			}
		}
		at = shape + size
	}

	for row, y in crossings {
		if len(row) % 2 != 0 { return }
		slice.sort(row[:])
		for i := 0; i < len(row); i += 2 {
			for x in max(int(math.ceil(row[i] - 0.5)), 0)..<min(int(math.ceil(row[i + 1] - 0.5)), WORLD_WIDTH) {
				land[y * WORLD_WIDTH + x] = true
			}
		}
	}
	return true
}

world_tile_heights :: proc(world: ^World, header: terrain.Header, tile: terrain.Tile, heights: ^terrain.Heights) -> (has_data: bool) {
	SOURCE_SPACING :: 1853
	spacing := terrain.level_spacing(tile.level)
	count   := max(int(math.round(spacing / SOURCE_SPACING)), 1)

	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			place     := terrain.tile_location(tile, {f64(x), f64(y)})
			latitude  := math.to_degrees(place.latitude)
			longitude := math.to_degrees(place.longitude)
			size      := [2]f64{spacing / 111_200 / max(math.cos(place.latitude), 0.01), spacing / 111_200} // degrees

			// The average height of all land around it, but it's sea if most of it is.
			sum: f64
			land: int
			for j in 0..<count {
				for i in 0..<count {
					offset := (([2]f64{f64(i), f64(j)} + 0.5) / f64(count) - 0.5) * size
					row    := clamp(int(math.floor((90 - latitude - offset.y) * 60)), 0, WORLD_HEIGHT - 1)
					column := int(math.floor((longitude + offset.x + 180) * 60)) %% WORLD_WIDTH
					if world.land[row * WORLD_WIDTH + column] {
						sum  += f64(world.heights[row * WORLD_WIDTH + column])
						land += 1
					}
				}
			}
			height := 0.0
			if land * 2 > count * count {
				height = sum / f64(land)
				if height == 0 { height = 0.1 } // exactly 0 means sea
			}
			heights[terrain.sample_index(x, y)] = terrain.height_to_sample(header, height)
		}
	}
	return true
}
