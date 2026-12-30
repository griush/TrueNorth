/*
Terrain generator: creates region files from public geodata. Implements `truenorth terrain`, see `USAGE`.

The game runs it as a child process: it requires several GB of memory, which are only released on exit, reports progress on the standard output, and can
be terminated independently.
*/
package generator

import "../airports"
import "../earth"
import "../folders"
import "../terrain"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

USAGE :: `Generates terrain regions from Copernicus elevation data, ESA WorldCover land cover and Sentinel-2 imagery, and OpenStreetMap coastlines, runways,
roads, buildings and parking lots. The source data is downloaded and cached.

	truenorth terrain <south> <west> <north> <east> <file> [level]
		Generates a region file. The area is in degrees, and is covered entirely at full detail: an additional margin of 10 km is used for the
		transition to the global terrain. Each LOD level doubles the resolution, for up to 4 times the size. The default is 11, a sample spacing
		of 20 m. A file name without a directory is written to the terrain directory of the game.
		Catalonia: truenorth terrain 40.5 0.15 42.9 3.35 catalonia.terrain

	truenorth terrain check <file>
		Checks whether coastlines, airports, roads or buildings in the region have changed in OpenStreetMap since it was generated.

	truenorth terrain update <file>
		Regenerates the region if there are changes, or if it has an older format version.

	truenorth terrain world
		Generates earth/world.terrain and world_colors.bin, the global terrain. Requires TRUENORTH_ESSENTIALS, see below.

	truenorth terrain lights
		Generates earth/world_lights.bin, the global night lights. Requires TRUENORTH_ESSENTIALS, see below.

	truenorth terrain airports
		Generates earth/airports.txt, the global airport list. Requires TRUENORTH_ESSENTIALS, see below.

	truenorth terrain materials
		Regenerates the ground materials in packs/default.pack, and preserves its other entries. Requires TRUENORTH_ESSENTIALS, see below.

	truenorth terrain plants
	truenorth terrain props
		Likewise for the models of shrubs and herbs, and for those of roof equipment.

	truenorth terrain info <file> [<latitude> <longitude>]
		Prints the contents of a region file, and optionally elevation and land cover at a location.

TRUENORTH_ESSENTIALS is the path of a checkout of the essentials repository, which world, lights, airports, materials, plants and props modify.
`

CACHE         :: "copernicus-30m"
DEFAULT_LEVEL :: 11

// Coarser levels are part of the global terrain.
MIN_LEVEL :: terrain.WORLD_MAX_LEVEL + 1
MAX_LEVEL :: 13

// Root of the download cache. The CACHE constants are subdirectories.
cache_folder: string

// Checkout of the essentials repository, or "".
essentials_folder: string

// `args` are the arguments after `truenorth terrain`. The process must exit afterwards, as resources are not released.
command :: proc(args: []string) -> (ok: bool) {
	folder, found := folders.cache()
	if !found {
		fmt.eprintfln("No cache directory: HOME is not set, or %s is not a directory.", folders.VARIABLE)
		return false
	}
	cache_folder = strings.clone(folder)
	if len(args) == 1 {
		switch args[0] {
		case "world", "lights", "airports", "materials", "plants", "props":
			essentials, has_essentials := folders.essentials()
			if !has_essentials {
				fmt.eprintln(folders.essentials_problem())
				return false
			}
			essentials_folder = strings.clone(essentials)
		}
	}
	understood: bool
	ok, understood = run(args)
	if !understood { fmt.eprint(USAGE) }
	return ok
}

@(private="file")
run :: proc(args: []string) -> (ok, understood: bool) {
	switch {
	case (len(args) == 2 || len(args) == 4) && args[0] == "info":
		ok = info(args[1] if os.exists(args[1]) else region_path(args[1]), args[2:])
		return ok, ok
	case len(args) == 2 && (args[0] == "check" || args[0] == "update"):
		// Persistent allocation, as generation clears the temporary allocator.
		return check(strings.clone(args[1] if os.exists(args[1]) else region_path(args[1])), args[0] == "update"), true
	case len(args) == 1 && args[0] == "world":
		return generate_world(), true
	case len(args) == 1 && args[0] == "lights":
		return generate_world_lights(), true
	case len(args) == 1 && args[0] == "materials":
		return generate_materials(), true
	case len(args) == 1 && args[0] == "plants":
		return generate_plants(), true
	case len(args) == 1 && args[0] == "props":
		return generate_props(), true
	case len(args) == 1 && args[0] == "airports":
		return generate_world_airports(), true
	case len(args) == 5 || len(args) == 6:
		area: [4]f64
		for &value, i in area { value = strconv.parse_f64(args[i]) or_else math.nan_f64() } // NaN, which fails all comparisons below
		a     := terrain.Area{area[0], area[1], area[2], area[3]}
		level := DEFAULT_LEVEL
		if len(args) == 6 { level = strconv.parse_int(args[5]) or_else -1 }
		if !(a.south >= -90 && a.south < a.north && a.north <= 90 && a.west >= -180 && a.west < a.east && a.east <= 180) ||
		   level < MIN_LEVEL || level > MAX_LEVEL {
			fmt.eprintln("Invalid area or level.\n")
			return
		}
		// Persistent allocation, as generation clears the temporary allocator.
		path := strings.clone(region_path(args[4]))
		larger := terrain.area_with_blend(a)
		fmt.printfln("Including the transition margin of %d km: %v to %v north, %v to %v east",
			terrain.BLEND_DISTANCE / 1000, larger.south, larger.north, larger.west, larger.east)
		return make_folder_for(path) && generate(larger, path, u8(level)), true
	}
	return
}

// Path of a file in the cache.
cached :: proc(name: string) -> string {
	return fmt.tprintf("%s/%s", cache_folder, name)
}

// Path of a file in the essentials repository. Persistent allocation, as generation clears the temporary allocator.
essential :: proc(name: string) -> string {
	return fmt.aprintf("%s/%s", essentials_folder, name)
}

// Bare file names refer to the terrain directory.
region_path :: proc(path: string) -> string {
	if strings.contains_any(path, "/\\") { return path }
	folder, ok := folders.terrain_new()
	return fmt.tprintf("%s/%s", folder, path) if ok else path
}

// Parallel for: calls `work` for 0 to count - 1 on several threads, and waits for completion.
parallel :: proc(count, threads: int, data: ^$T, work: proc(data: ^T, index: int)) {
	Shared :: struct {
		data:  ^T,
		work:  proc(data: ^T, index: int),
		next:  int,
		count: int,
	}
	shared := Shared{data, work, 0, count}
	pool := make([]^thread.Thread, threads)
	defer delete(pool)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(&shared, proc(shared: ^Shared) {
			for {
				index := sync.atomic_add(&shared.next, 1)
				if index >= shared.count { break }
				shared.work(shared.data, index)
				free_all(context.temp_allocator)
			}
		}, context)
	}
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
}

generate :: proc(area: terrain.Area, path: string, level: u8) -> (ok: bool) {
	start := time.tick_now()
	tiles := tiles_in(area, level)
	defer delete(tiles)

	// Persists until the process exits.
	source := Region_Source{
		heights = {new([180][360]Square)}, cover = {new([60][120]Cover_Square)}, satellite = {new([180][360]Satellite_Square)},
	}
	list := osm_airports(area) or_return // first, as it is fast and the most likely to fail
	load(source.heights, area, level) or_return
	source.coast = coast_load(area) or_return
	cover_load(source.cover, area, level) or_return
	satellite_load(source.satellite, area, level) or_return

	files := osm_files_load(area, source.heights) or_return
	beacons: []airports.Beacon
	source.areas, beacons = airports_details(list, area, files) or_return
	airports_find_grass(source.areas, source.satellite, source.cover)
	taxiways: []Taxi_Line
	ways: Road_Ways
	source.roads, taxiways, ways = roads_load(area, files, source.areas, level) or_return
	airports_add_taxiways(list, source.areas, taxiways)
	marks := airport_marks_load(files) or_return
	airports_connect_aprons(list, source.areas, marks.leads)
	source.rocks = rocks_load(area, files, source.satellite, source.cover, source.heights) or_return
	outlines := outlines_load(area, files) or_return
	source.parking = parking_load(area, files, ways, outlines, level) or_return
	for &file in files { osm_close(&file) }
	bare_ground(source.heights, outlines)
	airports_smooth_ground(source.areas, source.heights)
	airports_sort_buildings(list, source.areas, outlines) // after `bare_ground`, which requires them
	airports_add_marks(list, source.areas, marks, outlines)
	source.runways   = runways_fit(source.heights, list)
	source.buildings = buildings_load(outlines, source.satellite, level)

	text_level := min(level, terrain.AIRPORTS_LEVEL)
	texts      := airports_by_tile(list, text_level)
	beacons_by_tile(&texts, beacons, text_level)
	return write_region(path, {
		min_level     = MIN_LEVEL,
		max_level     = u32(level),
		// Range up to 11,237 m with a step of 19 cm, which is below the measurement error. Exactly representable in f32, including 0, which is sea
		// level.
		height_offset = -1050,
		height_scale  = 0.1875,
		height_zero   = .EGM2008,
		area          = area,
		osm_time      = osm_oldest,
	}, tiles, NOTICE + "\n" + COVER_NOTICE + "\n" + SATELLITE_NOTICE + "\n" + OSM_NOTICE, &source, region_tile, start, texts)
}

// See USAGE.
check :: proc(path: string, update: bool) -> (ok: bool) {
	region, err := terrain.region_open(path)
	if err != nil {
		fmt.eprintfln("cannot open %s: %v", path, err)
		return
	}
	header := region.header
	defer terrain.region_close(&region)

	fmt.printfln("%s: OpenStreetMap data of %s.", path, osm_date(header.osm_time))
	changed := osm_has_changed(header.area, header.osm_time) or_return
	changed_files := osm_file_changes(region, path) or_return
	terrain.region_close(&region) // open files can't be replaced on Windows
	changed ||= changed_files
	is_old  := header.version < terrain.VERSION
	if is_old { fmt.println("The file has an older format version, without some data layers.") }
	switch {
	case !changed && !is_old: fmt.println("No changes.")
	case !update:             fmt.printfln("Changes found. To regenerate it: truenorth terrain update %s", path)
	case:
		osm_again = changed
		return generate(header.area, path, u8(header.max_level))
	}
	return true
}

Region_Source :: struct {
	heights:   Source,
	cover:     Cover_Source,
	satellite: Satellite_Source,
	runways:   []airports.Shape,
	areas:     []Airport_Area,
	coast:     Coast,
	rocks:     Rocks,
	roads:     Roads,
	buildings: Buildings,
	parking:   Parking,
}

Tile_Layers :: struct {
	heights:    terrain.Heights,
	cover:      terrain.Cover_Map,
	has_cover:  bool,
	shore:      terrain.Shore,
	has_shore:  bool,
	colors:     terrain.Tile_Colors,
	has_colors: bool,
	roads:      []terrain.Road,
	buildings:  []terrain.Building,
	parking:    []terrain.Parking_Lot,
}

region_tile :: proc(source: ^Region_Source, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) -> (has_data: bool) {
	tile_heights(&source.heights, header, tile, &out.heights) or_return
	out.has_cover  = tile_cover(source.cover, tile, &out.cover)
	out.has_colors = tile_colors(source.satellite, source.cover, source.areas, tile, &out.colors)
	coast_into_tile(&source.coast, header, tile, out)
	roads_into_ground(source, header, tile, out)
	airports_into_tile(source.areas, header, tile, out)
	runways_into_tile(source.runways, header, tile, out)
	rocks_into_tile(source.rocks, tile, out)
	if tile in source.roads { out.roads = source.roads[tile][:] }
	if tile in source.buildings { out.buildings = buildings_sorted(source.buildings[tile][:]) }
	if tile in source.parking { out.parking = source.parking[tile][:] }
	// Runway on a pier.
	sea := terrain.height_to_sample(header, 0)
	for &s, i in out.shore { if out.heights[i] != sea { s = max(s, 0) } }
	out.has_shore = true
	return true
}

// Missing layers remain nil.
layers_compress :: proc(layers: ^Tile_Layers) -> (compressed: [terrain.Layer][]u8, err: terrain.Error) {
	compressed[.Heights] = terrain.heights_compress(&layers.heights, context.temp_allocator) or_return
	if layers.has_cover { compressed[.Cover] = terrain.cover_compress(&layers.cover, context.temp_allocator) or_return }
	if layers.has_shore { compressed[.Shore] = terrain.shore_compress(&layers.shore, context.temp_allocator) or_return }
	if len(layers.roads) > 0 { compressed[.Roads] = terrain.roads_compress(layers.roads, context.temp_allocator) or_return }
	if len(layers.buildings) > 0 { compressed[.Buildings] = terrain.buildings_compress(layers.buildings, context.temp_allocator) or_return }
	if len(layers.parking) > 0 { compressed[.Parking] = terrain.parking_compress(layers.parking, context.temp_allocator) or_return }
	if layers.has_colors { compressed[.Colors] = terrain.tile_colors_compress(&layers.colors, context.temp_allocator) or_return }
	return
}

// Generates all tiles in parallel and writes them to a file. `make_tile` returns false if there is no data.
write_region :: proc(
	path: string, header: terrain.Header, tiles: []terrain.Tile, notice: string, source: ^$Source_Type,
	make_tile: proc(source: ^Source_Type, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) -> bool,
	start: time.Tick, texts: map[terrain.Tile]string = nil, // contents of the Airports layer
) -> (ok: bool) {
	fmt.printfln("Generating %d tiles...", len(tiles))
	Job :: struct {
		source:    ^Source_Type,
		make_tile: proc(source: ^Source_Type, header: terrain.Header, tile: terrain.Tile, out: ^Tile_Layers) -> bool,
		tiles:     []terrain.Tile,
		writer:    terrain.Writer,
		mutex:     sync.Mutex, // protects the fields below, and `writer`
		done:      int,
		err:       terrain.Error,
	}
	job := Job{source = source, make_tile = make_tile, tiles = tiles}
	open_err: terrain.Error
	job.writer, open_err = terrain.writer_open(path, header)
	defer terrain.writer_destroy(&job.writer)
	if open_err != nil {
		fmt.eprintfln("cannot write %s: %v", path, open_err)
		return
	}

	parallel(len(tiles), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		layers := new(Tile_Layers, context.temp_allocator)
		compressed: [terrain.Layer][]u8
		err: terrain.Error
		if job.make_tile(job.source, job.writer.header, job.tiles[index], layers) { compressed, err = layers_compress(layers) }

		sync.guard(&job.mutex)
		for bytes, layer in compressed {
			if err == nil && bytes != nil { err = terrain.writer_add(&job.writer, job.tiles[index], layer, bytes) }
		}
		if err != nil { job.err = err }
		job.done += 1
		if job.done % 500 == 0 { fmt.printfln("  %d", job.done) }
	})
	for tile, text in texts {
		if job.err == nil { job.err = terrain.writer_add(&job.writer, tile, .Airports, transmute([]u8)text) }
	}
	if job.err == nil { job.err = terrain.writer_finish(&job.writer, notice) }
	if job.err != nil {
		fmt.eprintfln("cannot write %s: %v", path, job.err)
		return
	}
	fmt.printfln("%s: %.1f MB, in %.0f s", path, f64(job.writer.offset) / 1e6, time.duration_seconds(time.tick_since(start)))
	return true
}

// All tiles of all levels that intersect the area, coarsest first.
tiles_in :: proc(area: terrain.Area, max_level: u8) -> []terrain.Tile {
	found: map[terrain.Tile]struct{}
	defer delete(found)

	// Samples the area at a spacing much smaller than a tile.
	step := terrain.level_spacing(max_level) * terrain.QUADS / earth.METERS_PER_DEGREE / 8 // degrees
	rows := int(math.ceil((area.north - area.south) / step))
	for row in 0..=rows {
		latitude := math.lerp(area.south, area.north, f64(row) / f64(rows))
		width    := (area.east - area.west) * max(math.cos(math.to_radians(latitude)), 0.001)
		columns  := int(math.ceil(width / step))
		for column in 0..=columns {
			longitude := math.lerp(area.west, area.east, f64(column) / f64(columns))
			tile, _ := terrain.tile_at(earth.location_degrees(latitude, longitude, 0), max_level)
			for (tile not_in found) {
				found[tile] = {}
				if tile.level == MIN_LEVEL { break }
				tile = terrain.tile_parent(tile)
			}
		}
	}

	tiles := make([]terrain.Tile, len(found))
	i := 0
	for tile in found {
		tiles[i] = tile
		i += 1
	}
	slice.sort_by(tiles, proc(a, b: terrain.Tile) -> bool {
		if a.level != b.level { return a.level < b.level }
		if a.face  != b.face  { return a.face  < b.face }
		return a.y < b.y if a.y != b.y else a.x < b.x
	})
	return tiles
}

// Downloads and loads all cells of the area.
load :: proc(source: Source, area: terrain.Area, level: u8) -> (ok: bool) {
	download(SERVER   + "/tileList.txt", cached(CACHE + "/list.txt"))     or_return
	download(SERVER90 + "/tileList.txt", cached(CACHE + "/list-90m.txt")) or_return
	list, list_err     := os.read_entire_file(cached(CACHE + "/list.txt"), context.allocator)
	list90, list90_err := os.read_entire_file(cached(CACHE + "/list-90m.txt"), context.allocator)
	if list_err != nil || list90_err != nil { return }
	defer { delete(list); delete(list90) }

	margin       := margin_around(area, level)
	first_row    := clamp(int(math.floor(90 - area.north - margin.y)), 0, 179)
	last_row     := clamp(int(math.floor(90 - area.south + margin.y)), 0, 179)
	first_column := int(math.floor(area.west + 180 - margin.x))
	last_column  := int(math.floor(area.east + 180 + margin.x))

	Job :: struct {
		source: Source,
		wanted: [dynamic][2]int, // row, column
		failed: bool,
	}
	job := Job{source = source}
	defer delete(job.wanted)
	for row in first_row..=last_row {
		for c in first_column..=last_column {
			column := c %% 360
			square := &source.squares[row][column]
			switch {
			case square.kind != .Not_Loaded: // duplicate, for areas that span all longitudes
			case strings.contains(string(list), square_name(row, column, 10)):
				if !slice.contains(job.wanted[:], [2]int{row, column}) { append(&job.wanted, [2]int{row, column}) }
			case strings.contains(string(list90), square_name(row, column, 30)):
				square.kind = .Missing
				fmt.printfln("Warning: %s is not public, so this area has no data.", square_name(row, column, 10))
			case:
				square.kind = .Sea
			}
		}
	}

	fmt.printfln("Fetching %d elevation cells, about 40 MB each and 70 MB in memory...", len(job.wanted))
	path :: proc(square: [2]int) -> string {
		return cached(fmt.tprintf(CACHE + "/%s.tif", square_name(square[0], square[1], 10)))
	}
	parallel(len(job.wanted), 4, &job, proc(job: ^Job, index: int) {
		square := job.wanted[index]
		name := square_name(square[0], square[1], 10)
		if !download(fmt.tprintf(SERVER + "/%s/%s.tif", name, name), path(square)) {
			sync.atomic_store(&job.failed, true)
		}
	})
	if job.failed { return }
	parallel(len(job.wanted), min(os.get_processor_core_count(), 8), &job, proc(job: ^Job, index: int) {
		square := job.wanted[index]
		if !square_load(&job.source.squares[square[0]][square[1]], path(square), columns(square[0])) {
			print_broken(path(square))
			sync.atomic_store(&job.failed, true)
		}
	})
	return !job.failed
}

info :: proc(path: string, place: []string) -> (ok: bool) {
	region, err := terrain.region_open(path)
	if err != nil {
		fmt.eprintfln("cannot open %s: %v", path, err)
		os.exit(1)
	}
	defer terrain.region_close(&region)
	h := region.header

	if len(place) == 0 {
		fmt.printfln("Area: %v to %v north, %v to %v east", h.area.south, h.area.north, h.area.west, h.area.east)
		fmt.printfln("OpenStreetMap data of %s", osm_date(h.osm_time))
		for level in h.min_level..=h.max_level {
			count: int
			size:  [terrain.Layer]int
			for tile, parts in region.tiles {
				if u32(tile.level) == level {
					count += 1
					for part, layer in parts { size[layer] += int(part.size) }
				}
			}
			fmt.printfln("Level %2d: spacing %6.0f m, %5d tiles, heights %6.1f MB, land cover %6.1f MB, shore %5.1f MB, colors %6.1f MB, roads %5.1f MB, buildings %5.1f MB", level,
				terrain.level_spacing(u8(level)), count, f64(size[.Heights]) / 1e6, f64(size[.Cover]) / 1e6, f64(size[.Shore]) / 1e6, f64(size[.Colors]) / 1e6, f64(size[.Roads]) / 1e6, f64(size[.Buildings]) / 1e6)
		}
		for tile, parts in region.tiles {
			if parts[.Airports].size == 0 { continue }
			text, _ := terrain.region_read_airports(region, tile)
			for a in airports.parse(text) {
				fmt.printf("%s %s:", a.code, a.name)
				for r in a.runways {
					low, high, _ := slice.min_max(r.heights)
					fmt.printf(" %s/%s %.0f x %.0f m %v, elevation %.0f to %.0f m.", r.ends[0].name, r.ends[1].name, airports.runway_length(r), r.width, r.surface, low, high)
				}
				fmt.println()
			}
		}
		fmt.println(region.notice)
		return true
	}

	latitude  := strconv.parse_f64(place[0]) or_return
	longitude := strconv.parse_f64(place[1]) or_return
	heights := new(terrain.Heights)
	defer free(heights)
	cover := new(terrain.Cover_Map)
	defer free(cover)
	shore := new(terrain.Shore)
	defer free(shore)
	for level := int(h.max_level); level >= int(h.min_level); level -= 1 {
		tile, sample := terrain.tile_at(earth.location_degrees(latitude, longitude, 0), u8(level))
		if terrain.region_read_tile(region, tile, heights) != nil { continue }
		type: terrain.Cover
		if terrain.region_read_cover(region, tile, cover) == nil {
			type = cover[terrain.cover_index(int(math.round(sample.x * 2)), int(math.round(sample.y * 2)))].type
		}
		fmt.printf("Level %2d: %.1f m, %v", level, terrain.height_in_tile(h, heights, sample), type)
		if terrain.region_read_shore(region, tile, shore) == nil {
			step := shore[terrain.sample_index(int(math.round(sample.x)), int(math.round(sample.y)))]
			fmt.printf(", %.0f m from the coastline", terrain.shore_to_meters(step, terrain.level_spacing(tile.level)))
		}
		fmt.println()
	}
	return true
}
