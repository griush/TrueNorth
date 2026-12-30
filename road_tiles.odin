package truenorth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "forge:gpu"
import "roads"
import "terrain"

/*
GPU data for roads. Roads have no geometry: the terrain shader evaluates them analytically per pixel, see shaders/common/road_surface.slang. A tile
can contain up to 19,000 arcs (Manhattan), so each tile has a uniform grid that lists the arcs near each cell, about 3 on average.
*/
ROAD_GRID     :: 128      // cells per side of a tile: 38 m at the finest level
ROAD_SIDES    :: 6.0      // m beside a road that it can affect. Must match the shader.
TAXIWAY_SIDES :: 40.0   // likewise for taxiways: includes shoulders, and paved gaps to aprons
TAXIWAY_SHOULDER :: 5.0 // must match the shader
TAXIWAY_CORNER   :: 15.0
TAXIWAY_GAP      :: 1.5 // maximum width of a paved gap, relative to the taxiway width

// Must match shaders/common/road_surface.slang. Road_Tile is followed by its arcs, and then by its lists.
Road_Tile :: struct {
	arcs:        gpu.Address, // relative offsets until the upload
	lists:       gpu.Address,
	aprons:      gpu.Address, // Apron_Grid, or 0 if there are none
	markings:    gpu.Address, // Markings_Grid, or 0 if there is none
	to_meters:   [4]f32, // column-major, from quads to east and north
	parent_until: u32,   // the parent omits classes from this one on
	starts:      [ROAD_GRID * ROAD_GRID + 1]u32, // prefix sum: offset of each cell in the lists
}

Road_Arc :: struct {
	from, to:  [2]f32, // m, same axes
	kind:      u32,    // class: 4 bits, surface: 3, lanes: 5, width in units of 0.25 m: 8, flags: 8, condition: 3
	along:     f32,    // m, arc length from the start of the road to `from`
	bend:      i16,    // as in roads.Knot, scaled by terrain.ROAD_BENDS
	road:      u16,    // road index, to associate its arcs
	junctions: [2]u16, // distance along the road from each end to the nearest junction, in units of 0.1 m
}

// A road or taxiway centerline, in the 2D projection, in meters.
Road_Line :: struct {
	kind:      terrain.Road_Kind,
	start:     f64,          // m, accumulated arc length
	arcs:      []roads.Arc,
	junctions: []bool,       // at the start of each arc, and at the end of the last one. For taxiways only at open ends.
}

// Contents of a map. Later lines are drawn on top.
Road_Map :: struct {
	to_meters:    matrix[2, 2]f64, // from quads. The extent is always terrain.QUADS.
	parent_until: terrain.Road_Class,
	extra:        f64,         // m, additional margin for large pixel footprints
	lines:        [dynamic]Road_Line,
	aprons:       [dynamic]Apron_Outline,
	markings:     [dynamic]Flat_Marking,
	marked:       bool, // include markings, which are not discernible at a distance
}

// Runs on loader threads. Returns the serialized data of a tile, or nil if it is empty. `all` are its roads, and `lots` its parking lots.
road_tile_make :: proc(tile: terrain.Tile, all: []terrain.Road, lots: []terrain.Parking_Lot, pavements: []Pavement, allocator := context.allocator) -> []u8 {
	if tile.level < terrain.ROADS_MIN_LEVEL || tile.level > terrain.ROADS_LEVEL { return nil } // finer levels use the data of their ancestor
	steps := terrain.road_axes(tile)
	m     := Road_Map{to_meters = steps * (terrain.ROAD_STEPS / terrain.QUADS)}
	m.lines.allocator, m.aprons.allocator, m.markings.allocator = context.temp_allocator, context.temp_allocator, context.temp_allocator
	m.marked = tile.level == terrain.ROADS_LEVEL
	if tile.level > terrain.ROADS_MIN_LEVEL { m.parent_until = terrain.ROADS_UNTIL[tile.level - 1] }
	if tile.level < terrain.ROADS_LEVEL { m.extra = terrain.level_spacing(tile.level) * terrain.QUADS / ROAD_GRID / 4 }

	list := make([dynamic]terrain.Road, context.temp_allocator)
	for road in all { if .Tunnel not_in road.flags && len(road.points) >= 2 { append(&list, road) } }
	// Draw order: by layer, then by class, with links below the roads that they join.
	slice.stable_sort_by(list[:], proc(a, b: terrain.Road) -> bool { 
		if a.layer != b.layer { return a.layer < b.layer }
		return a.class > b.class if a.class != b.class else .Link in a.flags && .Link not_in b.flags
	})
	for road in list {
		line := Road_Line{
			kind      = road.kind,
			start     = f64(road.start),
			arcs      = make([]roads.Arc, len(road.points) - 1, context.temp_allocator),
			junctions = make([]bool, len(road.points), context.temp_allocator),
		}
		for p, i in road.points {
			line.junctions[i] = p.junction
			if i < len(line.arcs) { line.arcs[i] = {steps * linalg.array_cast(p.at, f64), steps * linalg.array_cast(road.points[i + 1].at, f64), f64(p.bend) / terrain.ROAD_BENDS} }
		}
		append(&m.lines, line)
	}
	parking_into_tile(lots, steps, &m)
	pavement_into_tile(pavements, tile, &m)
	return road_map_pack(m, allocator)
}

road_map_pack :: proc(m: Road_Map, allocator := context.allocator) -> []u8 {
	if len(m.lines) == 0 && len(m.aprons) == 0 { return nil }
	context.allocator = context.temp_allocator
	arcs      := make([dynamic]Road_Arc)
	entries   := make([dynamic]Grid_Entry)
	// For taxiways: distance from each cell center to the nearest edge, per cell and per item in `entries`, and the maximum gap width.
	close     := make([]f32, ROAD_GRID * ROAD_GRID)
	for &c in close { c = max(f32) }
	distances := make([dynamic]f32)
	widest    := 0.0
	from_square := m.to_meters * (terrain.QUADS / ROAD_GRID)
	to_square   := linalg.inverse(from_square)
	size        := max(linalg.length(from_square[0]), linalg.length(from_square[1])) // m, cell size

	for line, r in m.lines {
		if len(arcs) + len(line.arcs) > int(max(u16)) { break } // index limit, 3 times the maximum found on Earth
		kind  := line.kind
		first := len(arcs)
		along := line.start
		reach := f64(kind.width) / 8 + (TAXIWAY_SIDES if kind.class == .Taxiway else ROAD_SIDES) + m.extra
		for arc, i in line.arcs {
			append(&arcs, Road_Arc{
				from      = linalg.array_cast(arc.from, f32),
				to        = linalg.array_cast(arc.to, f32),
				along     = f32(along),
				bend      = i16(math.round(arc.bend * terrain.ROAD_BENDS)),
				kind      = u32(kind.class) | u32(kind.surface) << 4 | u32(min(kind.lanes, 31)) << 7 | u32(kind.width) << 12 | u32(transmute(u8)kind.flags) << 20 | u32(kind.condition) << 28,
				road      = u16(r),
				junctions = {0 if line.junctions[i] else max(u16), 0 if line.junctions[i + 1] else max(u16)},
			})
			along += roads.arc_length(arc)

			// The sagitta of the arc is bend * length / 2.
			from, to := to_square * arc.from, to_square * arc.to
			around := (reach + abs(arc.bend) * linalg.distance(arc.from, arc.to) / 2) / size * 1.1 + 0.01 // cells can be slightly skewed
			low    := linalg.min(from, to) - around
			high   := linalg.max(from, to) + around
			for y in max(int(math.floor(low.y)), 0)..=min(int(math.floor(high.y)), ROAD_GRID - 1) {
				for x in max(int(math.floor(low.x)), 0)..=min(int(math.floor(high.x)), ROAD_GRID - 1) {
					center := from_square * ([2]f64{f64(x), f64(y)} + 0.5)
					away   := roads.arc_distance(arc, center)
					if away >= reach + size * 0.75 { continue }
					square := u32(y * ROAD_GRID + x)
					append(&entries, Grid_Entry{square, u16(first + i)})
					if kind.class == .Taxiway {
						edge := f32(away - f64(kind.width) / 8 - TAXIWAY_SHOULDER)
						close[square] = min(close[square], edge)
						append(&distances, edge)
						widest = max(widest, f64(kind.width) / 4)
					} else {
						append(&distances, 0)
					}
				}
			}
		}
		// Forward and backward passes over the distance to the nearest junction.
		here := arcs[first:]
		for &a, i in here {
			if i > 0 { a.junctions[0] = min(a.junctions[0], here[i - 1].junctions[1]) }
			a.junctions[1] = road_further(a.junctions, linalg.distance(a.from, a.to))
		}
		#reverse for &a, i in here {
			if i + 1 < len(here) { a.junctions[1] = min(a.junctions[1], here[i + 1].junctions[0]) }
			a.junctions[0] = road_further(a.junctions.yx, linalg.distance(a.from, a.to))
		}
	}
	aprons, to_apron := apron_grid_make(m, to_square, size, close, f32(widest) * TAXIWAY_GAP)

	// Shading cost is proportional to the list length, so more distant taxiways are only kept if a gap to an apron is possible.
	count := 0
	for e, i in entries {
		gap := max(distances[i] - f32(size) * 0.75, 0) + max((to_apron[e.square] if to_apron != nil else max(f32)) - f32(size) * 0.75, 0)
		if distances[i] > f32(TAXIWAY_CORNER + m.extra + size * 0.75) && gap > f32(widest) * TAXIWAY_GAP { continue }
		entries[count] = e
		count += 1
	}
	resize(&entries, count)

	before_aprons := mem.align_forward_int(size_of(Road_Tile) + len(arcs) * size_of(Road_Arc) + len(entries) * size_of(u16), 8)
	markings      := markings_grid_make(m.markings[:], to_square, size)
	bytes := make([]u8, before_aprons + len(aprons) + len(markings), allocator)
	out   := (^Road_Tile)(raw_data(bytes))
	out.arcs = size_of(Road_Tile)
	out.lists = out.arcs + gpu.Address(len(arcs) * size_of(Road_Arc))
	if len(aprons) > 0 { out.aprons = gpu.Address(before_aprons) }
	if len(markings) > 0 { out.markings = gpu.Address(before_aprons + len(aprons)) }
	copy(bytes[before_aprons:], aprons)
	copy(bytes[before_aprons + len(aprons):], markings)
	out.to_meters    = {f32(m.to_meters[0, 0]), f32(m.to_meters[0, 1]), f32(m.to_meters[1, 0]), f32(m.to_meters[1, 1])}
	out.parent_until = u32(m.parent_until)
	copy(bytes[out.arcs:], slice.to_bytes(arcs[:]))

	grid_lists(entries[:], out.starts[:], slice.reinterpret([]u16, bytes[out.lists:][:len(entries) * size_of(u16)]))
	return bytes
}

// An item near a cell.
Grid_Entry :: struct { square: u32, index: u16 }

// Counting sort of the items by cell, stable. `starts` must be zeroed.
grid_lists :: proc(entries: []Grid_Entry, starts: []u32, lists: []u16) {
	for e in entries { starts[e.square + 1] += 1 }
	for i in 1..<len(starts) { starts[i] += starts[i - 1] }
	used := make([]u32, len(starts), context.temp_allocator)
	for e in entries {
		lists[starts[e.square] + used[e.square]] = e.index
		used[e.square] += 1
	}
}

// Rebases the addresses to the final GPU address.
road_tile_place :: proc(bytes: []u8, address: gpu.Address) {
	tile := (^Road_Tile)(raw_data(bytes))
	if tile.aprons != 0 {
		grid := (^Apron_Grid)(raw_data(bytes[tile.aprons:]))
		grid.borders += address + tile.aprons
		grid.lists   += address + tile.aprons
		tile.aprons  += address
	}
	if tile.markings != 0 {
		grid := (^Markings_Grid)(raw_data(bytes[tile.markings:]))
		grid.markings += address + tile.markings
		grid.lists    += address + tile.markings
		tile.markings += address
	}
	tile.arcs  += address
	tile.lists += address
}

// Distance from the second end of an arc to the nearest junction, given the distances of both ends without this arc.
@(private="file")
road_further :: proc(junctions: [2]u16, length: f32) -> u16 {
	return u16(min(f32(junctions[1]), f32(junctions[0]) + length * 10, f32(max(u16))))
}
