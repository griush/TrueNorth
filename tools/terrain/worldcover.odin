package terrain_tool

import "../../terrain"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:sync"

/*
Ground cover from ESA WorldCover: what was at each place in 2021, every 10 m, worked out from satellite images.

There is a file for every square of 3 by 3 degrees with land in it. Rows go from north to south.
*/
COVER_SERVER :: "https://esa-worldcover.s3.eu-central-1.amazonaws.com"
COVER_CACHE  :: "data/cache/worldcover"

// The licence, CC BY 4.0, requires saying who made it.
COVER_NOTICE :: `© ESA WorldCover project / Contains modified Copernicus Sentinel data (2021) processed by ESA WorldCover consortium.`

COVER_PER_DEGREE :: 12_000
COVER_SQUARE     :: 3 * COVER_PER_DEGREE // pixels per side
COVER_BLOCK      :: 1024
COVER_ACROSS     :: (COVER_SQUARE + COVER_BLOCK - 1) / COVER_BLOCK

// A whole square is 1.3 GB, so we only read the blocks that we need. The others are nil.
Cover_Square :: struct {
	blocks: [][]u8,
}

// By 3 degrees from the north pole and from longitude -180.
Cover_Source :: struct {
	squares: ^[60][120]Cover_Square,
}

cover_square_name :: proc(row, column: int) -> string {
	south, west := 87 - row * 3, column * 3 - 180
	return fmt.tprintf("%s%02d%s%03d", "N" if south >= 0 else "S", abs(south), "E" if west >= 0 else "W", abs(west))
}

// Their numbers for each type.
cover_from_code :: proc(code: u8) -> terrain.Cover {
	switch code {
	case 10:  return .Trees
	case 20:  return .Shrubs
	case 30:  return .Grass
	case 40:  return .Crops
	case 50:  return .Town
	case 60:  return .Bare
	case 70:  return .Snow
	case 80:  return .Water
	case 90:  return .Wetland
	case 95:  return .Mangroves
	case 100: return .Moss
	}
	return .Unknown
}

// Downloads all squares of the area, and reads the part of them that is in it.
cover_load :: proc(source: Cover_Source, area: terrain.Area, level: u8) -> (ok: bool) {
	if err := os.make_directory_all(COVER_CACHE); err != nil && err != .Exist {
		fmt.eprintfln("cannot make the folder %s: %v", COVER_CACHE, err)
		return
	}
	LIST :: COVER_CACHE + "/list.geojson"
	download(COVER_SERVER + "/esa_worldcover_grid.geojson", LIST) or_return
	list, list_err := os.read_entire_file(LIST, context.allocator)
	if list_err != nil { return }
	defer delete(list)

	// In pixels from the north pole and longitude -180. As for heights, go a bit further than the edge.
	margin := terrain.level_spacing(level) * terrain.QUADS * 1.5 / 111_200 // degrees
	margin_east := margin / max(math.cos(math.to_radians(max(abs(area.south), abs(area.north)))), 0.05)
	Range :: struct { first, last: [2]int } // column and row
	needed := Range{
		{int((area.west + 180 - margin_east) * COVER_PER_DEGREE), max(int((90 - area.north - margin) * COVER_PER_DEGREE), 0)},
		{int((area.east + 180 + margin_east) * COVER_PER_DEGREE), min(int((90 - area.south + margin) * COVER_PER_DEGREE), 180 * COVER_PER_DEGREE - 1)},
	}

	Wanted :: struct {
		square: ^Cover_Square,
		name:   string,
		file:   []u8,
		tiff:   Tiff,
	}
	Block :: struct { wanted, index: int }
	Job :: struct {
		wanted: [dynamic]Wanted,
		blocks: [dynamic]Block,
		failed: bool,
	}
	job: Job
	defer {
		for w in job.wanted { delete(w.name); delete(w.file) }
		delete(job.wanted)
		delete(job.blocks)
	}
	floor_div :: proc(a, b: int) -> int { return int(math.floor(f64(a) / f64(b))) }
	for row in needed.first.y / COVER_SQUARE..=needed.last.y / COVER_SQUARE {
		for c in floor_div(needed.first.x, COVER_SQUARE)..=floor_div(needed.last.x, COVER_SQUARE) {
			column := c %% 120
			name   := cover_square_name(row, column)
			if !strings.contains(string(list), fmt.tprintf("\"%s\"", name)) { continue } // only sea
			square := &source.squares[row][column]
			index  := -1
			for w, i in job.wanted { if w.square == square { index = i } } // twice, when going around the whole Earth
			if index < 0 {
				index = len(job.wanted)
				square.blocks = make([][]u8, COVER_ACROSS * COVER_ACROSS)
				append(&job.wanted, Wanted{square = square, name = strings.clone(name)})
			}
			for block in 0..<COVER_ACROSS * COVER_ACROSS {
				left := c   * COVER_SQUARE + block % COVER_ACROSS * COVER_BLOCK
				top  := row * COVER_SQUARE + block / COVER_ACROSS * COVER_BLOCK
				if left > needed.last.x || left + COVER_BLOCK <= needed.first.x { continue }
				if top  > needed.last.y || top  + COVER_BLOCK <= needed.first.y { continue }
				append(&job.blocks, Block{index, block})
			}
		}
	}

	fmt.printfln("Getting %d squares of ground cover, up to 120 MB each and %.1f GB in memory...", len(job.wanted), f64(len(job.blocks)) * COVER_BLOCK * COVER_BLOCK / 1e9)
	parallel(len(job.wanted), 4, &job, proc(job: ^Job, index: int) {
		w    := &job.wanted[index]
		path := fmt.tprintf(COVER_CACHE + "/%s.tif", w.name)
		if download(fmt.tprintf(COVER_SERVER + "/v200/2021/map/ESA_WorldCover_10m_2021_v200_%s_Map.tif", w.name), path) {
			err:  os.Error
			good: bool
			w.file, err = os.read_entire_file(path, context.allocator)
			if err == nil { w.tiff, good = tiff_open(w.file, COVER_SQUARE, COVER_SQUARE, COVER_BLOCK, .Bytes) }
			if good { return }
			fmt.eprintfln("cannot read %s. If you delete it, it will be downloaded again.", path)
		}
		sync.atomic_store(&job.failed, true)
	})
	if job.failed { return }
	parallel(len(job.blocks), os.get_processor_core_count(), &job, proc(job: ^Job, index: int) {
		block := job.blocks[index]
		w     := &job.wanted[block.wanted]
		if w.square.blocks[block.index] != nil { return }
		bytes: [dynamic]u8
		if !tiff_block(w.tiff, block.index, &bytes) {
			fmt.eprintfln("%s.tif is damaged. If you delete it, it will be downloaded again.", w.name)
			sync.atomic_store(&job.failed, true)
			return
		}
		w.square.blocks[block.index] = bytes[:]
	})
	return !job.failed
}

source_cover :: proc(source: Cover_Source, latitude, longitude: f64) -> terrain.Cover {
	row    := clamp(int((90 - latitude) * COVER_PER_DEGREE), 0, 180 * COVER_PER_DEGREE - 1)
	column := int(math.floor((longitude + 180) * COVER_PER_DEGREE)) %% (360 * COVER_PER_DEGREE)
	square := &source.squares[row / COVER_SQUARE][column / COVER_SQUARE]
	if square.blocks == nil { return .Unknown }
	x, y  := column % COVER_SQUARE, row % COVER_SQUARE
	block := square.blocks[y / COVER_BLOCK * COVER_ACROSS + x / COVER_BLOCK]
	if block == nil { return .Unknown }
	return cover_from_code(block[y % COVER_BLOCK * COVER_BLOCK + x % COVER_BLOCK])
}

// Types can't be averaged like heights: halfway between forest and water is not a town. So where a point covers
// several pixels of the source, it gets the most common type.
tile_cover :: proc(source: Cover_Source, tile: terrain.Tile, cover: ^terrain.Cover_Map) -> (has_data: bool) {
	SOURCE_SPACING :: 111_200.0 / COVER_PER_DEGREE
	spacing := terrain.level_spacing(tile.level) / 2
	count   := clamp(int(math.round(spacing / SOURCE_SPACING)), 1, 8)

	for y in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
		for x in -terrain.COVER_BORDER..=terrain.COVER_QUADS + terrain.COVER_BORDER {
			place     := terrain.tile_location(tile, {f64(x), f64(y)} / 2)
			latitude  := math.to_degrees(place.latitude)
			longitude := math.to_degrees(place.longitude)
			size      := [2]f64{spacing / 111_200 / max(math.cos(place.latitude), 0.01), spacing / 111_200} // degrees

			votes: [terrain.Cover]int
			for i in 0..<count * count {
				offset := (([2]f64{f64(i % count), f64(i / count)} + 0.5) / f64(count) - 0.5) * size
				votes[source_cover(source, latitude + offset.y, longitude + offset.x)] += 1
			}
			best: terrain.Cover
			for v, type in votes { if v > votes[best] { best = type } }
			cover[terrain.cover_index(x, y)] = best
			if best != .Unknown { has_data = true }
		}
	}
	return
}
