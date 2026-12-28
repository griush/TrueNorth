package fsim

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "earth"
import "folders"
import "terrain"

// Where ground.odin gets its tiles from: finding the region files, and reading tiles on other threads.

// The first region is always the whole world.
ground_open_regions :: proc(ground: ^Ground) {
	append(&ground.regions, ground_open_world(ground))

	for folder in folders.terrain() {
		files, err := os.read_all_directory_by_path(folder, context.temp_allocator)
		if err != nil { continue } // nobody generated any terrain, which is fine
		for file in files {
			if !strings.has_suffix(file.name, ".terrain") { continue }
			region, region_err := terrain.region_open(file.fullpath)
			if region_err != nil {
				log.errorf("Cannot use %s: %v", file.fullpath, region_err)
				continue
			}
			log.infof("Terrain: %s, %d tiles", file.name, len(region.tiles))
			if region.header.version < terrain.VERSION {
				log.warnf("%s is from an older version and lacks details, such as real colors. `terrain update %s` makes it again.", file.name, file.name)
			}
			append(&ground.regions, region)
		}
	}
}

// A height every 5 km. Made by `build/terrain world`. Without it, the planet is a smooth ball of water, with the detailed regions as islands.
@(private="file")
ground_open_world :: proc(ground: ^Ground) -> terrain.Region {
	path, found := asset_path("earth/world.terrain")
	if found {
		world, err := terrain.region_open(path)
		if err == nil && terrain.region_is_world(world) { return world }
		if err == nil { terrain.region_close(&world) }
		log.errorf("data/earth/world.terrain is broken: %v", err)
	} else {
		log.warn("There is no data/earth/world.terrain: outside of detailed terrain there is only sea")
	}
	world, sea, err := terrain.region_only_sea()
	assert(err == nil, "out of memory")
	ground.sea = sea
	return world
}

// Runs on the loader threads.
ground_load :: proc(owner: rawptr, index: int) {
	ground := (^Ground)(owner)
	slot   := &ground.slots[index]
	room   := &ground.rooms[slot.room]
	err    := ground_read_tile(ground, slot, &room.tile, &room.colors, colors_corner(index))
	if err != nil { log.errorf("Cannot load terrain tile %v: %v", slot.tile, err) }
	roads: []terrain.Road
	if err == nil { roads, err = ground_read_roads(ground, slot.tile) }
	if err == nil {
		room.roads = road_tile_make(slot.tile, roads, ground.airports.pavements[:])
		err        = ground_read_buildings(ground, slot, room, roads)
	}
	ground.heights[index] = room.tile.heights
	slot.height_offset, slot.height_scale, slot.colors = room.tile.height_offset, room.tile.height_scale, room.tile.colors
	load_done(&slot.state, err == nil)
}

ground_read_roads :: proc(ground: ^Ground, tile: terrain.Tile) -> (roads: []terrain.Road, err: terrain.Error) {
	if tile.level < terrain.ROADS_MIN_LEVEL { return }
	all := make([dynamic]terrain.Road, context.temp_allocator)
	for region in ground.regions {
		if !terrain.region_has(region, tile, .Roads) { continue }
		append(&all, ..(terrain.region_read_roads(region, tile, context.temp_allocator) or_return))
	}
	return all[:], nil
}

@(private="file")
ground_read_buildings :: proc(ground: ^Ground, slot: ^Slot, room: ^Loading_Room, roads: []terrain.Road) -> terrain.Error {
	if slot.tile.level < terrain.BUILDINGS_MIN_LEVEL { return nil }
	all := make([dynamic]terrain.Building, context.temp_allocator)
	for region in ground.regions {
		if !terrain.region_has(region, slot.tile, .Buildings) { continue }
		append(&all, ..(terrain.region_read_buildings(region, slot.tile, context.temp_allocator) or_return))
	}
	header := terrain.Header{height_offset = room.tile.height_offset, height_scale = room.tile.height_scale}
	lamps  := street_lamps(ground, slot.tile, roads, header, &room.tile.heights) or_return
	lamps   = airport_lights_in_tile(ground.airports.pavements[:], slot.tile, header, &room.tile.heights, lamps)
	room.buildings, slot.building_blocks = building_tile_make(slot.tile, all[:], header, &room.tile.heights, &slot.blocks, lamps, ground.airports.pavements[:])
	return nil
}

@(private="file")
ground_read_tile :: proc(ground: ^Ground, slot: ^Slot, out: ^Terrain_Tile, colors: ^terrain.Tile_Colors, colors_corner: [2]int) -> terrain.Error {
	out.colors = -1
	// Not in any file? Then we make it out of the tile that it is a part of.
	source := slot.tile
	for !ground_has(ground, source) { source = terrain.tile_parent(source) }
	layers := new(terrain.Layers, context.temp_allocator)
	header := ground_read_layers(ground, source, layers, out, colors if source == slot.tile else nil, colors_corner) or_return
	spacing := terrain.level_spacing(slot.tile.level)

	shore := new([terrain.STRIDE * terrain.STRIDE]f32, context.temp_allocator) // m
	if source == slot.tile {
		out.heights, out.cover = layers.heights, layers.cover
		for s, i in layers.shore { shore[i] = f32(terrain.shore_to_meters(s, spacing)) }
	} else {
		header = terrain.refine(header, layers, source, slot.tile, &out.heights, shore, &out.cover)
	}
	out.shore_reach = f32(terrain.level_spacing(source.level) * SHORE_REACH)
	for s, i in shore { out.shore[i] = shore_store(s, out.shore_reach) }
	slot.coast = {}
	if slot.tile.level >= REFINE_FROM && slot.tile.level < REFINE_TO {
		for &coast, i in slot.coast {
			corner := [2]int{i % 2, i / 2} * QUADRANT_QUADS
			for y in corner.y..=corner.y + QUADRANT_QUADS {
				for s in shore[terrain.sample_index(corner.x, y):][:QUADRANT_QUADS + 1] { coast ||= abs(s) < f32(spacing) }
			}
		}
	}

	out.cliffs = 0
	near_coast := false
	for s in shore { near_coast ||= abs(s) < CLIFFS_REACH }
	if near_coast && slot.tile.level >= CLIFFS_LEVEL { ground_find_cliffs(ground, slot.tile, &out.cliffs) or_return }

	out.fine_blocks = 0
	for &detail, i in slot.details {
		detail = .Whole_Quadrant
		if source == slot.tile { continue }
		detail = .Half if slot.tile.level - source.level == 1 else .Quarter
		corner := block_corner(i)
		for y in corner.y..=corner.y + BLOCK_QUADS {
			for s in shore[terrain.sample_index(corner.x, y):][:BLOCK_QUADS + 1] { if abs(s) < COAST_DETAIL { detail = .Full } }
		}
		if detail == .Full {
			bit := corner.y / BLOCK_QUADS * 2 * BLOCK_ROW + corner.x / BLOCK_QUADS
			out.fine_blocks[bit / 32] |= 1 << uint(bit % 32)
		}
	}

	low, high := ground_heights(header, &out.heights, 0, terrain.QUADS)
	middle := terrain.tile_location(slot.tile, terrain.QUADS / 2)
	middle.height = (low + high) / 2
	slot.center = earth.position(middle)
	for y in 0..<TILE_POINTS {
		for x in 0..<TILE_POINTS {
			position := earth.position(terrain.tile_location(slot.tile, {f64(x), f64(y)} * QUADS_PER_CELL))
			up       := earth.axes(position).up
			i        := y * TILE_POINTS + x
			out.positions[i] = vec3_f32(position - slot.center)
			out.ups[i]       = vec3_f32(up)
			// The colors change gradually at the edge of a region too. The rest of the world has no details at all.
			out.detail[i]    = 0
			if slot.tile.level > terrain.WORLD_MAX_LEVEL {
				place := terrain.tile_location(slot.tile, {f64(x), f64(y)} * QUADS_PER_CELL)
				out.detail[i] = f32(math.smoothstep(0.0, 1.0, ground_edge_distance(ground, place) / terrain.BLEND_DISTANCE))
			}
		}
	}

	out.height_offset = header.height_offset
	out.height_scale  = header.height_scale
	out.spacing       = f32(spacing)
	out.skirt         = f32(spacing * 2) // enough for slopes of 45 degrees, next to a tile that is one level coarser

	for &quadrant, i in slot.quadrants {
		quadrant = ground_sphere(header, slot.tile, &out.heights, [2]int{i % 2, i / 2} * QUADRANT_QUADS, QUADRANT_QUADS)
	}
	for &block, i in slot.blocks { block = ground_sphere(header, slot.tile, &out.heights, block_corner(i), BLOCK_QUADS) }
	return nil
}

/*
Is the coast around here a beach or a cliff? That depends on how high the land is within some 150 m. We take that from a larger tile, with a
height every 76 m, so that tiles next to each other agree. 0 is a beach and 1 is rock, with water that is deep at once.
*/
@(private="file") CLIFFS_LEVEL :: 9
@(private="file") CLIFFS_REACH :: 200 // m

@(private="file")
ground_find_cliffs :: proc(ground: ^Ground, tile: terrain.Tile, cliffs: ^[TILE_POINTS * TILE_POINTS]f32) -> terrain.Error {
	levels := tile.level - CLIFFS_LEVEL
	large  := terrain.Tile{tile.face, CLIFFS_LEVEL, tile.x >> levels, tile.y >> levels}
	if !ground_has(ground, large) { return nil }
	layers := new(terrain.Layers, context.temp_allocator)
	header := ground_read_layers(ground, large, layers, nil, nil, 0) or_return
	corner := [2]f64{f64(tile.x - (large.x << levels)), f64(tile.y - (large.y << levels))} * terrain.QUADS
	for &cliff, i in cliffs {
		at   := (corner + [2]f64{f64(i % TILE_POINTS), f64(i / TILE_POINTS)} * QUADS_PER_CELL) / f64(u32(1) << levels)
		cell := [2]int{min(int(at.x), terrain.QUADS - 1), min(int(at.y), terrain.QUADS - 1)}
		sum, weights: f64
		for y in cell.y - 1..=cell.y + 2 {
			for x in cell.x - 1..=cell.x + 2 {
				if x > terrain.QUADS + terrain.BORDER || y > terrain.QUADS + terrain.BORDER { continue }
				n := terrain.sample_index(x, y)
				if layers.shore[n] < 0 || layers.heights[n] == terrain.NO_DATA { continue }
				away   := [2]f64{f64(x), f64(y)} - at
				weight := math.pow(max(1 - linalg.dot(away, away) / 4, 0), 2)
				sum     += terrain.sample_to_height(header, layers.heights[n]) * weight
				weights += weight
			}
		}
		if weights > 0 { cliff = f32(math.smoothstep(4.0, 22.0, sum / weights)) }
	}
	return nil
}

// What the files have for a tile. If `colors` is not nil, those go there and into `room`.
@(private="file")
ground_read_layers :: proc(
	ground: ^Ground, tile: terrain.Tile, out: ^terrain.Layers, room: ^Terrain_Tile, colors: ^terrain.Tile_Colors, colors_corner: [2]int,
) -> (header: terrain.Header, err: terrain.Error) {
	// Large tiles can be in several regions, each with another part of them.
	parts := 0
	for region in ground.regions {
		if tile not_in region.tiles { continue }
		if parts == 0 {
			header = region.header
			terrain.region_read_tile(region, tile, &out.heights) or_return
			ground_read_shore(region, tile, &out.heights, &out.shore) or_return
		} else {
			other := new(terrain.Heights, context.temp_allocator)
			terrain.region_read_tile(region, tile, other) or_return
			other_shore := new(terrain.Shore, context.temp_allocator)
			ground_read_shore(region, tile, other, other_shore) or_return
			for &h, i in out.heights {
				if h == terrain.NO_DATA {
					out.shore[i] = other_shore[i]
					h = terrain.height_to_sample(header, terrain.sample_to_height(region.header, other[i]))
				}
			}
		}
		parts += 1

		if colors != nil && terrain.region_has(region, tile, .Colors) {
			other := new(terrain.Tile_Colors, context.temp_allocator)
			terrain.region_read_colors(region, tile, other) or_return
			if room.colors.x < 0 {
				colors^    = other^
				room.colors = {f32(colors_corner.x), f32(colors_corner.y)}
			} else {
				// Fill in the blocks that the others know nothing about, which are all 0.
				blocks := slice.reinterpret([]u64, colors[:])
				for block, i in slice.reinterpret([]u64, other[:]) { if blocks[i] == 0 { blocks[i] = block } }
			}
		}
		if !terrain.region_has(region, tile, .Cover) { continue }
		cover := new(terrain.Cover_Map, context.temp_allocator)
		terrain.region_read_cover(region, tile, cover) or_return
		for &type, i in out.cover {
			if type == .Unknown { type = cover[i] }
		}
	}
	if tile.level > terrain.WORLD_MAX_LEVEL {
		ground_blend_with_world(ground, header, tile, &out.heights, &out.shore) or_return
	}
	return
}

SHORE_REACH :: 16 // in samples, see terrain/shore.odin

/*
How far the coast is, for the shaders. In a file all steps are equally large, but in tiles with more detail we need small ones at the coast, and
still know the depth of the sea hundreds of meters further. So the steps grow with the distance: we store its square root. See tile.slang.
*/
@(private="file")
shore_store :: proc(meters, reach: f32) -> i8 {
	return i8(clamp(math.floor(math.sign(meters) * math.sqrt(abs(meters) / reach) * 128), -128, 127))
}

// The lowest and highest point of a part of a tile: `size` quads from `corner`.
@(private="file")
ground_heights :: proc(header: terrain.Header, heights: ^terrain.Heights, corner: [2]int, size: int) -> (low, high: f64) {
	lowest, highest := terrain.NO_DATA, u16(0)
	for y in corner.y..=corner.y + size {
		for h in heights[terrain.sample_index(corner.x, y):][:size + 1] {
			if h != terrain.NO_DATA { lowest, highest = min(lowest, h), max(highest, h) }
		}
	}
	if lowest > highest { return 0, 0 }
	return terrain.sample_to_height(header, lowest), terrain.sample_to_height(header, highest)
}

// Around the same part, with everything that is drawn there.
@(private="file")
ground_sphere :: proc(header: terrain.Header, tile: terrain.Tile, heights: ^terrain.Heights, corner: [2]int, size: int) -> (s: Sphere) {
	low, high := ground_heights(header, heights, corner, size)
	from   := [2]f64{f64(corner.x), f64(corner.y)}
	middle := terrain.tile_location(tile, from + f64(size) / 2)
	middle.height = (low + high) / 2
	s.center = earth.position(middle)

	STEPS :: 8
	for y in 0..=STEPS {
		for x in 0..=STEPS {
			position := earth.position(terrain.tile_location(tile, from + [2]f64{f64(x), f64(y)} * f64(size) / STEPS))
			up       := earth.axes(position).up
			s.radius  = max(s.radius, linalg.distance(position + up * low, s.center), linalg.distance(position + up * high, s.center))
		}
	}
	// For the skirts, and for the bottom of the sea.
	s.radius += terrain.level_spacing(tile.level) * 2 + 13
	return
}

@(private="file")
ground_read_shore :: proc(region: terrain.Region, tile: terrain.Tile, heights: ^terrain.Heights, shore: ^terrain.Shore) -> terrain.Error {
	if terrain.region_has(region, tile, .Shore) { return terrain.region_read_shore(region, tile, shore) }
	terrain.shore_from_heights(region.header, heights, shore)
	return nil
}

/*
Regions end somewhere, and the world outside of them is much coarser: without this there would be cliffs all
around them. So over the last terrain.BLEND_DISTANCE before the edge, the region changes gradually into the world.
Where the region has no data at all, it's only the world.
*/
@(private="file")
ground_blend_with_world :: proc(
	ground: ^Ground, header: terrain.Header, tile: terrain.Tile,
	heights: ^terrain.Heights, shore: ^terrain.Shore,
) -> terrain.Error {
	// Most tiles are not near an edge. Checking that at some points is enough, as areas are rectangles.
	needed := slice.contains(heights[:], terrain.NO_DATA)
	STEP :: terrain.QUADS / 8
	for y := 0; y <= terrain.QUADS && !needed; y += STEP {
		for x := 0; x <= terrain.QUADS && !needed; x += STEP {
			needed = ground_edge_distance(ground, terrain.tile_location(tile, {f64(x), f64(y)})) < terrain.BLEND_DISTANCE
		}
	}
	if !needed { return nil }

	levels := tile.level - terrain.WORLD_MAX_LEVEL
	parent := terrain.Tile{tile.face, terrain.WORLD_MAX_LEVEL, tile.x >> levels, tile.y >> levels}
	corner := [2]f64{f64(tile.x - (parent.x << levels)), f64(tile.y - (parent.y << levels))} * terrain.QUADS
	size   := f64(u32(1) << levels) // of a sample of the parent, in our samples
	spacing := terrain.level_spacing(tile.level)

	world         := ground.regions[0]
	world_heights := new(terrain.Heights, context.temp_allocator)
	terrain.region_read_tile(world, parent, world_heights) or_return
	// 1 for land and 0 for sea. In between, the coast is where it's a half.
	land := new(terrain.Heights, context.temp_allocator)
	for &l, i in land { l = 1 if terrain.sample_to_height(world.header, world_heights[i]) != 0 else 0 }
	LAND :: terrain.Header{height_offset = 0, height_scale = 1}

	for y in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
		for x in -terrain.BORDER..=terrain.QUADS + terrain.BORDER {
			sample := &heights[terrain.sample_index(x, y)]
			coast  := &shore[terrain.sample_index(x, y)]
			here   := [2]f64{f64(x), f64(y)}
			amount := 0.0 // of the region
			if sample^ != terrain.NO_DATA {
				amount = math.smoothstep(0.0, 1.0, ground_edge_distance(ground, terrain.tile_location(tile, here)) / terrain.BLEND_DISTANCE)
				if amount == 1 { continue }
			}

			// At the coast this goes down to 0, or it would be a cliff.
			in_parent    := (corner + here) / size
			is_land      := terrain.height_in_tile(LAND, land, in_parent) * 2 - 1
			above_coast  := clamp(is_land, 0, 1)
			world_height := terrain.height_in_tile(world.header, world_heights, in_parent) * above_coast
			height       := world_height
			REACH        :: 16 // in samples, as in `terrain.Shore`
			from_coast   := clamp(is_land / 2 * size, -REACH, REACH) * spacing
			if amount > 0 {
				region_height := terrain.sample_to_height(header, sample^)
				height = math.lerp(world_height, region_height, amount)
				from_coast = math.lerp(from_coast, terrain.shore_to_meters(coast^, spacing), amount) // the coast moves gradually too
			}
			coast^ = terrain.shore_from_meters(from_coast, spacing)
			height = 0 if coast^ < 0 else math.sign(height) * max(abs(height), 0.2) if height != 0 else 0.2
			sample^ = terrain.height_to_sample(header, height)
		}
	}
	return nil
}

// How far a place is from the nearest edge of the regions, in meters. 0 if it's not in any. Where two regions touch,
// there is no edge.
ground_edge_distance :: proc(ground: ^Ground, place: earth.Location) -> f64 {
	here  := [2]f64{math.to_degrees(place.longitude), math.to_degrees(place.latitude)}
	scale := earth.meters_per_degree(place.latitude)

	nearest := math.inf_f64(1)
	for axis in 0..<2 {
		for side in ([2]f64{-1, 1}) {
			// Go in this direction until we leave all areas.
			at := here
			for {
				further := false
				for region in ground.regions[1:] {
					a := region.header.area
					low, high := [2]f64{a.west, a.south}, [2]f64{a.east, a.north}
					if at.x < low.x || at.y < low.y || at.x > high.x || at.y > high.y { continue }
					edge := high[axis] if side > 0 else low[axis]
					if (edge - at[axis]) * side > 0 {
						at[axis] = edge
						further  = true
					}
				}
				if !further || abs(at[axis] - here[axis]) * scale[axis] >= terrain.BLEND_DISTANCE { break }
			}
			nearest = min(nearest, abs(at[axis] - here[axis]) * scale[axis])
		}
	}
	return nearest
}
