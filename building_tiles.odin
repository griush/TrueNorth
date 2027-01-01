package truenorth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "buildings"
import "roads"
import "terrain"

/*
Builds the meshes of the buildings of a tile, on the loader threads. Each building is an extruded footprint that extends slightly below the
ground. Roof geometry isn't mapped, so it is procedural: small rectangular buildings get a pitched roof, and large flat ones a penthouse for stairs and
elevator machinery.

Buildings are binned into the same blocks as the terrain, and sorted by descending size in each block, so distant blocks only draw a prefix.
*/
Building_Blocks :: struct {
	covered, buildings, corners, boxes, indices, lights: int, // offsets into the uploaded data. `covered` is -1 if there is none.
	props:  int, // likewise, Prop. See roofs.odin.
	count:  int, // number of buildings. Can be 0 if the tile only has lamps.
	blocks: [4 * QUADRANT_BLOCKS]Building_Block,
}

Building_Block :: struct {
	around: Sphere,
	first:  int,                  // first index
	first_light, light_count: int, // Light_Point
	first_prop, prop_count:   int, // Prop
	first_box:  int, // Building_Box, the small parts of the roofs
	box_count, edge_count: int, // those visible from afar, followed by the others
	ends:   [BUILDING_SIZES]int,  // end offset of the buildings of at least `building_size(i)`
}

BUILDING_SIZES :: 24
building_size :: proc(i: int) -> f64 { return 2 * math.pow(1.25, f64(i)) } // m, up to 340

// The largest size class not exceeding this size.
building_size_below :: proc(size: f64) -> int {
	return clamp(int(math.log2(max(size, 1) / 2) / math.log2(f64(1.25))), 0, BUILDING_SIZES - 1)
}

// Must match buildings.slang.
Building_Data :: struct {
	center:      [2]f32, // tile coordinates, in quads
	floor, roof: f32,    // m MSL
	size:        f32,    // m, maximum of the height and the square root of the footprint area
	color:       u32,    // roof albedo, in the encoding of terrain.Building, plus 8 random bits
	use:         u32,    // terrain.Building_Use in 8 bits, followed by the result of `hangar_doors` for hangars, and the direction of the longest wall
	                     // for the others: 8 bits. Bit 16 marks parts that start above the ground.
	look:        u32,    // wall albedo, terrain.Building_Walls in 3 bits, a bit for hangars, and terrain.Building_Cover in 4 bits. See `hangar_colors`.
}

Building_Corner :: struct {
	from_center: [2]i16, // units of BUILDING_STEP quads
	building:    u32, // see `corner_code`
}
BUILDING_STEP :: 1.0 / 256 // same quantization as the region files

// Building number in 17 bits, its part in 6, and the height above the roof in 9, in units of 10 cm.
corner_code :: proc(building: u32, part: Building_Part, rise: f64) -> u32 {
	return building | u32(part) << 17 | u32(clamp(math.round(rise * 10), 0, 511)) << RISE_SHIFT
}
MAX_BUILDINGS :: 1 << 17 // per tile
@(private="file") RISE_SHIFT :: 23

// Bitmask of building footprints, row-major, for tree placement. Must match forest.slang.
COVERED      :: 1024 // cells per side of the tile, 4.8 m each
COVERED_FREE :: 2.5  // m, clearance around buildings

// `around_tile` are the buildings of adjacent tiles that extend into this one. `bytes` is nil if the tile has no buildings.
building_tile_make :: proc(
	tile: terrain.Tile, all, around_tile: []terrain.Building, streets: []terrain.Road, header: terrain.Header, heights: ^terrain.Heights, around: ^[4 * QUADRANT_BLOCKS]Sphere,
	lamps: []Block_Light, pavements: []Pavement, catalogue: ^Prop_Catalogue, center: [3]f64, allocator := context.allocator,
) -> (bytes: []u8, out: ^Building_Blocks) {
	if len(all) == 0 && len(lamps) == 0 { return }
	context.allocator = context.temp_allocator
	QUADS_PER_STEP :: f64(terrain.QUADS) / terrain.ROAD_STEPS
	axes    := terrain.road_axes(tile) // quantized units to meters
	spacing := terrain.level_spacing(tile.level)

	// First pass: compute the sort keys.
	Item :: struct { index, block: int, center: [2]f64, size, radius: f64 }
	items := make([dynamic]Item, 0, len(all))
	corner_count, index_count := 0, 0
	for b, i in all[:min(len(all), MAX_BUILDINGS)] {
		outline := make([]buildings.Point, b.ends[0])
		for &p, j in outline { p = linalg.array_cast(b.corners[j], f64) }
		item := Item{index = i, center = buildings.point_inside(outline) * QUADS_PER_STEP}
		item.block = block_at(item.center)
		item.size  = max(math.sqrt(abs(buildings.area(outline) * linalg.determinant(axes))), f64(b.height) / 10)
		for p in outline { item.radius = max(item.radius, linalg.length(axes * (p - item.center / QUADS_PER_STEP))) }
		item.radius += f64(b.height) / 10
		append(&items, item)
		corner_count += len(b.corners)
		index_count  += 9 * len(b.corners) + 6 * len(b.ends) + 30
	}
	slice.sort_by(items[:], proc(a, b: Item) -> bool { return a.block < b.block if a.block != b.block else a.size > b.size if a.size != b.size else a.index < b.index })

	out = new(Building_Blocks, allocator)
	out.count = len(items)
	data    := make([]Building_Data, len(items))
	corners := make([dynamic]Building_Corner, 0, corner_count + 4 * len(items))
	indices := make([dynamic]u32, 0, index_count)
	boxes   := make([dynamic]Building_Box)
	edges   := make([dynamic]Building_Box) // of the current block, stored after its boxes
	finish_block :: proc(b: ^Building_Block, boxes, edges: ^[dynamic]Building_Box) {
		b.box_count, b.edge_count = len(boxes) - b.first_box, len(edges)
		append(boxes, ..edges[:])
		clear(edges)
	}
	from_quads := axes * (matrix[2, 2]f64)(1 / QUADS_PER_STEP) // to meters
	to_quads   := linalg.inverse(from_quads)
	taken      := make([dynamic][3]f64)
	roof_props := roof_props_begin(catalogue, tile, center)
	street_map := street_map_make(streets)
	outline := make([dynamic][2]f64) // m, relative to the center of the building
	lights  := make([dynamic]Block_Light)
	append(&lights, ..lamps)
	covered: []u8
	if tile.level == UNIT_LEVEL && len(all) > 0 { covered = make([]u8, COVERED * COVERED / 8) }

	if covered != nil { for b in around_tile { building_cover(covered, b, axes) } }

	paved: Road_Map // pavement near hangars
	for b in all {
		if b.use != .Hangar { continue }
		paved.to_meters = axes * (terrain.ROAD_STEPS / terrain.QUADS)
		pavement_into_tile(pavements, tile, &paved)
		break
	}

	sizes: [BUILDING_SIZES]f64
	for &s, i in sizes { s = building_size(i) }
	block := -1
	for item, i in items {
		for block < item.block {
			if block >= 0 { finish_block(&out.blocks[block], &boxes, &edges) }
			block += 1
			out.blocks[block] = {around = around[block], first = len(indices), ends = len(indices), first_box = len(boxes)}
		}
		b     := all[item.index]
		here  := &out.blocks[block]
		here.around.radius = max(here.around.radius, around[block].radius + item.radius)

		// The floor is the minimum terrain height under the footprint. On slopes, the uphill side must still rise above the terrain.
		low, high := math.inf_f64(1), math.inf_f64(-1)
		first := u32(len(corners))
		for c in b.corners {
			at := linalg.array_cast(c, f64) * QUADS_PER_STEP
			height := terrain.height_in_tile(header, heights, linalg.clamp(at, 0, terrain.QUADS))
			if !math.is_nan(height) { low, high = min(low, height), max(high, height) }
			from := linalg.clamp((at - item.center) / BUILDING_STEP, f64(min(i16)), f64(max(i16)))
			append(&corners, Building_Corner{{i16(math.round(from.x)), i16(math.round(from.y))}, u32(i)})
		}
		if low > high { low, high = 0, 0 }
		LEAST_ABOVE :: 2.5 // m
		clear(&outline)
		wall: [2]f64 // the longest
		for c in b.corners { append(&outline, from_quads * (linalg.array_cast(c, f64) * QUADS_PER_STEP - item.center)) }
		for p, k in outline[:b.ends[0]] { if step := outline[(k + 1) % int(b.ends[0])] - p; linalg.length(step) > linalg.length(wall) { wall = step } }
		along  := linalg.normalize0(wall)
		size   := abs(buildings.area(outline[:b.ends[0]]))
		height := f64(b.height) / 10
		// Independent of the level of detail, for which the center is approximately the same.
		levels := uint(terrain.BUILDINGS_LEVEL - tile.level)
		place  := linalg.array_cast(linalg.floor(([2]f64{f64(tile.x), f64(tile.y)} * terrain.QUADS + item.center) * f64(int(1) << levels)), u32)
		seed   := (place.x * 0x8DA6B343) ~ (place.y * 0xD8163841) ~ (u32(b.height) * 0xCB1AB31F)
		look   := building_look(b, height, size, seed)
		encode :: proc(c: [3]f32) -> (bits: u32) {
			for v, k in c { bits |= u32(clamp(math.sqrt(max(v, 0)) * 255, 0, 255)) << uint(8 * k) }
			return
		}
		random := look.random
		is_hangar := b.use == .Hangar && b.lowest == 0 // parts above the ground have no doors
		turned := linalg.normalize0(to_quads * along)
		data[i] = {
			center = linalg.array_cast(item.center, f32),
			floor  = f32(low - spacing * 0.15) if b.lowest == 0 else f32(low + f64(b.lowest) / 10),
			roof   = f32(max(low + height, high + LEAST_ABOVE)),
			size   = f32(item.size),
			color  = encode(look.roof_color) | random & 0xFF000000,
			use    = u32(terrain.Building_Use.Industry if b.use == .Hangar && !is_hangar else b.use),
			look   = encode(look.wall_color) | u32(look.walls) << 24 | u32(look.cover) << 28,
		}
		if !is_hangar {
			data[i].use |= u32(int(math.round(math.atan2(turned.y, turned.x) / math.TAU * 256)) & 255) << 8
			if b.lowest > 0 { data[i].use |= 1 << 16 }
		} else {
			roof_color, wall_color, is_exact := hangar_colors(b, look)
			data[i].color = encode(roof_color) | random & 0xFF000000
			data[i].look  = encode(wall_color) | u32(b.walls) << 24 | u32(is_exact) << 27 | u32(b.cover) << 28
		}

		// Two vertices per corner: floor, then roof.
		builder := Roof_Builder{&corners, &indices, u32(i), to_quads * (matrix[2, 2]f64)(1.0 / BUILDING_STEP), &boxes, &edges, &taken}
		clear(&taken)
		start := u32(0)
		if b.use == .Ruins {
			// Only the remains, see below.
		} else if look.is_house {
			street := street_nearest(street_map, item.center / QUADS_PER_STEP)
			house_walls(builder, outline[:], b.ends, linalg.normalize0(axes * street))
		} else {
			for end in b.ends {
				for c in start..<end {
					a, n := (first + c) * 2, (first + (c + 1 if c + 1 < end else start)) * 2
					append(&indices, a, n, a + 1, a + 1, n, n + 1)
				}
				start = end
			}
		}
		switch {
		case is_hangar:
			doors, wall := hangar_doors(b, axes, paved)
			data[i].use |= doors
			rise: f64
			#partial switch b.shape {
			case .Flat:
			case .Unknown, .Pitched, .Gabled, .Round:
				if wall >= 0 {
					above, higher := hangar_roof(&corners, &indices, first, axes, wall, b, random, doors >> 16 & 1 != 0)
					rise = f64(above)
					data[i].use |= u32(clamp(higher / 0.4, 0, 15)) << 28
					break
				}
				if b.shape == .Unknown { break }
				fallthrough
			case:
				if len(b.ends) > 1 { break } // the shape of roofs around courtyards is not known
				shaped := look
				shaped.shape = b.shape if b.shape != .Pitched else .Hipped
				rise = roof_shaped(builder, b, shaped, outline[:], along, size, min(height * 0.45, 12), wall >= 0)
			}
			if rise > 0 {
				data[i].roof -= f32(min(rise, max(height - 2.2, 0))) // the height includes the roof
			} else {
				for c in buildings.triangulate(b.corners, b.ends) { append(&indices, (first + c) * 2 + 1) }
			}
		case:
			if b.use == .Ruins {
				data[i].roof = f32(low)
				data[i].color = data[i].look & 0xFFFFFF | random & 0xFF000000
				if tile.level == terrain.BUILDINGS_LEVEL { roof_ruins(builder, look, outline[:], b.ends, height) }
				break
			}
			rise: f64
			if look.pitched {
				// Terminals have high ceilings, while the mapped height is often that of the entrance.
				highest := 4.0 if look.class == .Regional else min(height * 0.55, 7)
				rise = roof_shaped(builder, b, look, outline[:], along, size, highest, building_is_rectangle(b, axes))
			}
			if b.lowest > 0 { // the underside
				tops := buildings.triangulate(b.corners, b.ends)
				#reverse for c in tops { append(&indices, (first + c) * 2) }
			}
			if rise > 0 {
				data[i].roof -= f32(min(rise, max(height - 2.2, 0))) // the mapped height includes the roof
				if look.class == .Regional { data[i].roof = f32(low + 3.5 + height / 2) } // preserves the order of adjacent halls
			} else {
				for c in buildings.triangulate(b.corners, b.ends) { append(&indices, (first + c) * 2 + 1) }
			}
			if tile.level == terrain.BUILDINGS_LEVEL && !look.is_plain {
				if rise > 0 {
					roof_chimneys(builder, look, outline[:], along, rise, size)
				} else {
					if size > 45 {
						ring_start := u32(0)
						for end in b.ends { roof_parapet(builder, outline[ring_start:end], PARAPET_HEIGHT); ring_start = end }
					}
					roof_details(builder, look, outline[:], b.ends, along, height, size)
					roof_props_add(&roof_props, builder, look, outline[:], b.ends, along, item.center, to_quads, f64(data[i].roof), size, item.block)
				}
			}
		}
		for &end, s in here.ends { if s == 0 || item.size >= sizes[s] { end = len(indices) } }

		if covered != nil { building_cover(covered, b, axes) }

		// Towers can consist of several stacked building parts. Only the highest one gets an obstruction light.
		if b.height >= TOWER_HEIGHT * 10 {
			highest := true
			for other in items {
				h := all[other.index].height
				if h < b.height || h == b.height && other.index >= item.index { continue }
				if linalg.length(axes * ((other.center - item.center) / QUADS_PER_STEP)) < 50 { highest = false; break }
			}
			if highest {
				ABOVE :: 7 // m, above the roof and its structures
				append(&lights, Block_Light{{data[i].center, data[i].roof + ABOVE, u32(Light_Kind.Tower) | random >> 24 << 8}, block})
			}
		}
	}
	if block >= 0 { finish_block(&out.blocks[block], &boxes, &edges) }
	for block + 1 < len(out.blocks) {
		block += 1
		out.blocks[block] = {around = around[block], first = len(indices), ends = len(indices), first_box = len(boxes)}
	}

	slice.stable_sort_by(lights[:], proc(a, b: Block_Light) -> bool { return a.block < b.block })
	points := make([]Light_Point, len(lights))
	for light, i in lights {
		points[i] = light
		b := &out.blocks[light.block]
		if b.light_count == 0 { b.first_light = i }
		b.light_count += 1
	}

	size := 0
	add  :: proc(size: ^int, bytes: int) -> int { defer size^ += bytes; return size^ }
	out.covered   = add(&size, len(covered)) if covered != nil else -1
	out.buildings = add(&size, slice.size(data))
	out.corners   = add(&size, slice.size(corners[:]))
	out.boxes     = add(&size, slice.size(boxes[:]))
	out.indices   = add(&size, slice.size(indices[:]))
	out.lights    = add(&size, slice.size(points))
	bytes = make([]u8, mem.align_forward_int(size, 8), allocator) // road data follows in the same allocation, and requires this alignment
	copy(bytes, covered)
	copy(bytes[out.buildings:], slice.to_bytes(data))
	copy(bytes[out.corners:],   slice.to_bytes(corners[:]))
	copy(bytes[out.boxes:],     slice.to_bytes(boxes[:]))
	copy(bytes[out.indices:],   slice.to_bytes(indices[:]))
	copy(bytes[out.lights:],    slice.to_bytes(points))
	bytes = roof_props_end(&roof_props, out, bytes, allocator)
	return
}

@(private="file")
building_cover :: proc(covered: []u8, b: terrain.Building, axes: matrix[2, 2]f64) {
	CELL :: terrain.ROAD_STEPS / COVERED // steps
	outline := b.corners[:b.ends[0]]
	low, high := outline[0], outline[0]
	for c in outline { low, high = linalg.min(low, c), linalg.max(high, c) }
	reach := i32(COVERED_FREE / math.sqrt(abs(linalg.determinant(axes)))) // quantized units
	cells :: proc(low, high: [2]i32) -> (from, to: [2]i32) { return linalg.max(low / CELL, 0), linalg.min(high / CELL, COVERED - 1) }
	from, to := cells(low - reach, high + reach)
	size := to - from + 1
	if size.x <= 0 || size.y <= 0 { return }

	inside := make([]bool, size.x * size.y, context.temp_allocator)
	near   := make([]bool, size.x * size.y, context.temp_allocator)
	for c, i in outline {
		next := outline[(i + 1) % len(outline)]
		p, q := linalg.array_cast(c, f64), linalg.array_cast(next, f64)
		step := q - p
		// Even-odd rule: an edge toggles all cells to its left.
		for y in from.y..=to.y {
			at := (f64(y) + 0.5) * CELL
			if (p.y > at) == (q.y > at) { continue }
			crossing := p.x + step.x * (at - p.y) / step.y
			for x in from.x..=to.x {
				if (f64(x) + 0.5) * CELL >= crossing { break }
				cell := &inside[(y - from.y) * size.x + x - from.x]
				cell^ = !cell^
			}
		}
		first, last := cells(linalg.min(c, next) - reach - CELL, linalg.max(c, next) + reach + CELL)
		for y in max(first.y, from.y)..=min(last.y, to.y) {
			for x in max(first.x, from.x)..=min(last.x, to.x) {
				at    := (linalg.array_cast([2]i32{x, y}, f64) + 0.5) * CELL
				along := clamp(linalg.dot(at - p, step) / max(linalg.dot(step, step), 1), 0, 1)
				near[(y - from.y) * size.x + x - from.x] ||= linalg.length(at - p - step * along) < f64(reach) + CELL / 2
			}
		}
	}
	for y in from.y..=to.y {
		for x in from.x..=to.x {
			i := (y - from.y) * size.x + x - from.x
			if inside[i] || near[i] { covered[y * COVERED / 8 + x / 8] |= 1 << uint(x % 8) }
		}
	}
}

@(private="file")
building_is_rectangle :: proc(b: terrain.Building, axes: matrix[2, 2]f64) -> bool {
	if len(b.corners) != 4 { return false }
	for i in 0..<4 {
		s    := axes * linalg.array_cast(b.corners[(i + 1) % 4] - b.corners[i], f64)
		next := axes * linalg.array_cast(b.corners[(i + 2) % 4] - b.corners[(i + 1) % 4], f64)
		if abs(linalg.dot(s, next)) > 0.2 * linalg.length(s) * linalg.length(next) { return false } // not perpendicular
	}
	return true
}

/*
Hangar doors are on the side facing the nearest taxiway or apron. Long, narrow buildings are treated as rows of T-hangars with doors on both
sides. Bit layout for shaders/buildings.slang:

	8 to 15   outward direction of the door wall in tile space, quantized to 256 steps
	16        doors on the opposite wall too
	17 to 27  length of that wall, in units of 20 cm
	28 to 31  additional door height above the eaves, under an arched roof, in units of 40 cm

`wall` is the index of its first corner, or -1 if the footprint isn't rectangular.
*/
@(private="file")
hangar_doors :: proc(b: terrain.Building, axes: matrix[2, 2]f64, paved: Road_Map) -> (bits: u32, wall: int) {
	outline := b.corners[:b.ends[0]]
	left    := 1.0 if linalg.determinant(axes) > 0 else -1.0 // some tiles have a mirrored parametrization
	side :: proc(outline: [][2]i32, axes: matrix[2, 2]f64, i: int) -> [2]f64 {
		return axes * linalg.array_cast(outline[(i + 1) % len(outline)] - outline[i], f64)
	}
	longest, shortest := 0.0, math.inf_f64(1)
	for _, i in outline {
		length  := linalg.length(side(outline, axes, i))
		longest  = max(longest, length)
		shortest = min(shortest, length)
	}
	rectangle := building_is_rectangle(b, axes)
	is_row    := rectangle && longest > 2.5 * shortest && shortest < 30
	best := math.inf_f64(1)
	for c, i in outline {
		along  := side(outline, axes, i)
		length := linalg.length(along)
		if length < longest * (0.95 if is_row else 0.55) { continue }
		along  /= length
		outward := [2]f64{along.y, -along.x} * left
		at      := axes * linalg.array_cast(c, f64) + along * length / 2 + outward * 8
		to_apron, to_taxiway := 200.0, 200.0
		for apron in paved.aprons {
			if apron_has(apron, at) { to_apron = 0 }
			for border in apron.borders { to_apron = min(to_apron, roads.arc_distance({border.from, border.to, 0}, at)) }
		}
		for line in paved.lines { for arc in line.arcs { to_taxiway = min(to_taxiway, roads.arc_distance(arc, at)) } }
		// The longest wall as a tie-breaker.
		score := min(to_apron, to_taxiway) + 0.2 * to_taxiway - 0.05 * length
		if score >= best { continue }
		best = score
		wall = i
		in_quads := linalg.inverse(axes) * outward
		angle    := math.atan2(in_quads.y, in_quads.x)
		bits      = u32(int(math.round(angle / math.TAU * 256)) & 255) << 8 | u32(is_row) << 16 | u32(min(length * 5, 2047)) << 17
	}
	if !rectangle { wall = -1 }
	return
}

/*
Colors of the roof and the walls of a hangar, from tags if possible. Otherwise the shader paints them: walls with the color 0, and roofs unless `is_exact`,
where the color is only the satellite albedo, or 0 if unknown. Other materials than metal have no paint, so they get the color of other buildings.
*/
@(private="file")
hangar_colors :: proc(b: terrain.Building, look: Building_Look) -> (roof, walls: [3]f32, is_exact: bool) {
	is_exact = .Roof_Color in b.tagged || b.cover != .Unknown && b.cover != .Metal
	if is_exact {
		roof = look.roof_color
	} else {
		roof = linalg.array_cast(b.color, f32) / 255
		roof *= roof
	}
	if .Wall_Color in b.tagged || b.walls != .Unknown && b.walls != .Metal { walls = look.wall_color }
	return
}

/*
Roof of a rectangular hangar, either arched or gabled. Without tags for the shape and the direction of the ridge, the doors are on the gable end for
additional clearance, except for long hangars. Returns the height of the ridge above the eaves and the additional door height, in meters.
*/
@(private="file")
hangar_roof :: proc(
	corners: ^[dynamic]Building_Corner, indices: ^[dynamic]u32, first: u32, axes: matrix[2, 2]f64, doors: int, b: terrain.Building, random: u32, is_row: bool,
) -> (above, doors_higher: f32) {
	at :: proc(corner: Building_Corner) -> [2]f64 { return linalg.array_cast(corner.from_center, f64) }
	c := (^[4]Building_Corner)(&corners[first])^
	length :: proc(axes: matrix[2, 2]f64, a, b: Building_Corner) -> f64 { return linalg.length(axes * (at(b) - at(a))) * BUILDING_STEP * terrain.ROAD_STEPS / terrain.QUADS }
	// The roof profile runs along walls 0 and 2.
	turn  := doors
	width := length(axes, c[turn], c[(turn + 1) % 4])
	other := length(axes, c[(turn + 1) % 4], c[(turn + 2) % 4])
	turned: bool // the doors are below the eaves
	switch b.ridge {
	case 0:                    turned = width > 1.6 * other
	case terrain.RIDGE_ALONG:  turned = width > other
	case terrain.RIDGE_ACROSS: turned = width < other
	case:
		// The ridge is perpendicular to the direction of the slope.
		angle  := f64(b.ridge - 3) / terrain.RIDGE_DIRECTIONS * math.TAU
		along  := linalg.normalize0(axes * (at(c[(turn + 1) % 4]) - at(c[turn])))
		turned  = abs(linalg.dot(along, [2]f64{math.sin(angle), math.cos(angle)})) < 0.7
	}
	if turned { turn, width = (turn + 1) % 4, other }
	is_arch := b.shape == .Round || b.shape == .Unknown && !is_row && width > 14 && width < 75 && random >> 12 & 3 != 0
	height  := f64(b.height) / 10
	rise    := min(width * (0.24 if is_arch else 0.1), height * (0.45 if is_arch else 0.3))
	parts   := 12 if is_arch else 2

	n: [4]u32
	for &v, i in n { v = (u32(turn) + u32(i)) % 4 }
	points := u32(len(corners))
	for i in 1..<parts {
		t := f64(i) / f64(parts)
		// Height of a circular arc, relative to its apex.
		high := 1 - abs(2 * t - 1)
		if is_arch {
			radius := (width * width / 4 + rise * rise) / (2 * rise)
			x      := (t - 0.5) * width
			high    = (math.sqrt(radius * radius - x * x) - radius + rise) / rise
		}
		for side in 0..<2 {
			a, b := at(c[n[0 if side == 0 else 3]]), at(c[n[1 if side == 0 else 2]])
			place := math.lerp(a, b, t)
			append(corners, Building_Corner{{i16(math.round(place.x)), i16(math.round(place.y))}, c[0].building | u32(math.round(rise * high * 10)) << RISE_SHIFT})
		}
	}
	// Vertex on the eaves or the roof profile, after this many segments.
	top :: proc(n: [4]u32, first, points: u32, parts, i, side: int) -> u32 {
		if i == 0 { return (first + n[0 if side == 0 else 3]) * 2 + 1 }
		if i == parts { return (first + n[1 if side == 0 else 2]) * 2 + 1 }
		return (points + u32(i - 1) * 2 + u32(side)) * 2 + 1
	}
	for i in 0..<parts {
		a, b := top(n, first, points, parts, i, 0), top(n, first, points, parts, i + 1, 0)
		d, e := top(n, first, points, parts, i, 1), top(n, first, points, parts, i + 1, 1)
		append(indices, a, b, e, a, e, d)
		if i == 0 { continue }
		// End walls below the profile.
		start, end := top(n, first, points, parts, 0, 0), top(n, first, points, parts, 0, 1)
		append(indices, start, b, a, end, d, e)
	}
	return f32(math.round(rise * 10) / 10), f32(rise * 0.24) if turn == doors else 0
}
