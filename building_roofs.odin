package truenorth

import "buildings"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "terrain"

/*
Roofs of the building meshes: hipped roofs for any footprint, and the details of flat roofs, which are only drawn up close. The latter are boxes of 16 bytes,
expanded by the vertex shader. The parts have different materials, see `Building_Part`.
*/
Building_Part :: enum u32 { // must match buildings.slang
	Shell,
	Slope,    // pitched roof
	Parapet,
	Skylight,
	Vent,     // smoke vents, opaque and higher than skylights
	Box,      // stairwells and other structures, in the material of the walls
	Chimney,
	Solar,
	// Walls of houses, with their own layout of windows and doors. The height of the vertices is replaced by the length of the wall, in the same units. The start
	// and end have different parts, as the shader requires the position along the wall.
	House_Start,
	House_End,
	Front_Start, // the wall with the entrance
	Front_End,
}

Building_Class :: enum { House, City, Tower, Industrial, Terminal, Regional } // the last one are terminals of small airports

/*
Appearance of a building. OpenStreetMap tags take precedence. About 99% of the buildings have none, so the rest is derived from the albedo in the satellite
images: its hue and brightness determine the roof material, and tint the walls. Regional differences only result from this data.
*/
Building_Look :: struct {
	class:      Building_Class,
	walls:      terrain.Building_Walls,
	cover:      terrain.Building_Cover,
	wall_color: [3]f32, // linear
	roof_color: [3]f32, // or 0 if unknown
	pitched:    bool,
	shape:      terrain.Building_Shape, // never Unknown or Pitched
	is_plain:   bool, // without parapets and roof equipment
	is_house:   bool, // an individual house, as opposed to apartments and other small buildings
	random:     u32,
}

ROOF_SLOPE      :: 0.42   // rise per horizontal distance, 23 degrees
PARAPET_HEIGHT  :: 0.9    // m
OVERHANG        :: 0.45   // m, of the roofs of houses beyond the walls
HOUSE_WALLS     :: 0.2    // m, height of the walls of houses above the eaves. Must match buildings.slang.
LARGEST_PITCHED :: 900.0  // m²
LARGEST_PITCHED_TERMINAL :: 6000.0 // likewise, for halls of regional terminals
HIGHEST_PITCHED :: 28.0   // m

Random :: struct { state: u32 }

random_next :: proc(r: ^Random) -> f64 { // xorshift
	r.state ~= r.state << 13
	r.state ~= r.state >> 17
	r.state ~= r.state << 5
	return f64(r.state >> 8) / (1 << 24)
}

building_class :: proc(use: terrain.Building_Use, height, size: f64) -> Building_Class {
	#partial switch use {
	case .Terminal:              return .Terminal
	case .Regional_Terminal:     return .Regional
	case .Industry, .Hangar:     return .Industrial
	case .House, .Shed:          return .House
	case .Greenhouse, .Barn, .Ruins: return .House
	case .Tank:                  return .Industrial
	case .Unknown, .Shop, .Roof: if size > 1200 && height < 25 { return .Industrial }
	}
	if height >= 60 { return .Tower }
	return .House if height < 10 && size < 450 && use != .Office else .City
}

// `seed` must be the same for all levels of detail of a building.
building_look :: proc(b: terrain.Building, height, size: f64, seed: u32) -> (look: Building_Look) {
	r := Random{seed | 1}
	for _ in 0..<3 { random_next(&r) }
	look.random = r.state
	look.class  = building_class(b.use, height, size)
	stored     :: proc(c: [3]u8) -> [3]f32 { v := linalg.array_cast(c, f32) / 255; return v * v }
	albedo     := stored(b.color) if b.color != {} else {0.115, 0.11, 0.1}
	grey       := linalg.dot(albedo, [3]f32{0.3, 0.6, 0.1})
	hue        := albedo / max(grey, 1e-3)

	// Clay is red, with a ratio of red to green of 1.35 in Barcelona, 1.13 in the Pyrenees and 1.05 in New York, as medians over all buildings.
	CLAY  :: 1.22
	SLATE :: 0.1 // albedo
	is_clay  := albedo.r > CLAY * albedo.g
	look.is_house = look.class == .House && (b.use == .House || b.use == .Unknown) && size > 25 && size < 380 && b.lowest == 0 && .Part not_in b.tagged
	look.is_plain = b.use == .Greenhouse || b.use == .Barn || b.use == .Tank || b.use == .Ruins || b.use == .Church || b.use == .Roof || b.use == .Stadium || .Part in b.tagged
	is_small := look.class == .House || look.class == .City && height < 14
	fits     := len(b.ends) == 1 && size < (LARGEST_PITCHED_TERMINAL if look.class == .Regional else LARGEST_PITCHED) && height < HIGHEST_PITCHED
	chance   := random_next(&r)
	look.shape = b.shape
	if look.shape == .Unknown {
		pitched := (is_small || look.class == .Regional && is_clay) && chance < 0.6
		#partial switch b.use {
		case .Barn:             pitched, fits = true, size < 3000
		case .Greenhouse:       pitched, fits = true, true
		case .Ruins, .Tank, .Stadium: pitched = false
		}
		look.shape = .Pitched if pitched && fits && len(b.ends) == 1 else .Flat
	}
	if len(b.ends) > 1 || size > LARGEST_PITCHED_TERMINAL && b.use != .Greenhouse { look.shape = .Flat } // the shape of roofs around courtyards is not known
	if look.shape == .Pitched { look.shape = .Hipped if look.class == .Regional || random_next(&r) < 0.25 && b.use == .Unknown else .Gabled }
	look.pitched = look.shape != .Flat
	look.cover   = b.cover
	if look.cover == .Unknown && b.use == .Greenhouse { look.cover = .Glass }
	if look.cover == .Unknown && b.use == .Tank { look.cover = .Metal }
	if look.cover == .Unknown {
		if look.pitched { look.cover = .Tiles if is_clay else .Slate if grey < SLATE else .Shingles } else { look.cover = .Terrace if is_clay else .Membrane }
	}
	if .Roof_Color in b.tagged {
		look.roof_color = albedo
	} else {
		// The images have a resolution of 20 m, so they mix small roofs with the darker streets.
		mixed := f32(math.smoothstep(2000.0, 200.0, size))
		look.roof_color = linalg.lerp([3]f32{1, 1, 1}, hue, 0.7 + 0.5 * mixed) * grey * (1.2 + 0.6 * mixed) * f32(0.75 + 0.5 * random_next(&r))
	}

	look.walls = b.walls
	if look.walls == .Unknown {
		switch look.class {
		case .House, .City: look.walls = .Concrete if b.use == .Stadium else .Plaster
		case .Regional:     look.walls = .Concrete
		case .Industrial:   look.walls = .Metal
		case .Terminal:     look.walls = .Glass
		case .Tower:        look.walls = .Glass if random_next(&r) < 0.5 else .Concrete
		}
		#partial switch b.use {
		case .Greenhouse: look.walls = .Glass
		case .Barn:       look.walls = .Wood if random_next(&r) < 0.4 else .Stone
		case .Ruins:      look.walls = .Stone
		}
	}
	if .Wall_Color in b.tagged {
		look.wall_color = stored(b.wall_color)
	} else {
		tone := clamp(math.sqrt(grey / 0.12), 0.75, 1.35) // bright roofs indicate bright materials
		look.wall_color = linalg.lerp([3]f32{1, 1, 1}, hue, 0.45) * (0.13 if look.walls == .Glass else 0.4 * tone) * f32(0.7 + 0.5 * random_next(&r))
	}
	look.roof_color, look.wall_color = linalg.clamp(look.roof_color, 0.02, 0.75), linalg.clamp(look.wall_color, 0.02, 0.8)
	return
}

// Must match buildings.slang.
Building_Box :: struct {
	center:     [2]i16, // like Building_Corner.from_center
	half:       [2]u16, // half size along the box and across, in units of 5 cm
	turned:     u16,    // counterclockwise from east, 65536 is a full turn
	low, high:  u8,     // above the roof, in units of 10 cm
	building:   u32,    // its number in 17 bits, and the part
}
#assert(size_of(Building_Box) == 16)

// Collects the mesh of one building. Positions are in meters relative to its center, and heights are relative to the eaves.
Roof_Builder :: struct {
	corners:  ^[dynamic]Building_Corner,
	indices:  ^[dynamic]u32,
	building: u32,
	to_units: matrix[2, 2]f64, // from meters
	boxes:    ^[dynamic]Building_Box, // visible from afar
	edges:    ^[dynamic]Building_Box, // only up close
	taken:    ^[dynamic][3]f64, // occupied parts of the roof: center and radius
}

@(private="file")
add_corner :: proc(b: Roof_Builder, at: [2]f64, rise: f64, part: Building_Part) -> (vertex: u32) {
	p := linalg.clamp(b.to_units * at, f64(min(i16)), f64(max(i16)))
	append(b.corners, Building_Corner{{i16(math.round(p.x)), i16(math.round(p.y))}, corner_code(b.building, part, rise)})
	return u32(len(b.corners) - 1) * 2 + 1 // its top
}

@(private="file")
add_quad :: proc(b: Roof_Builder, a, c, d, e: u32) { append(b.indices, a, c, d, a, d, e) } // counterclockwise

@(private="file")
add_cap :: proc(b: Roof_Builder, ring: [][2]f64, vertices: []u32) {
	if len(ring) == 3 { append(b.indices, vertices[0], vertices[1], vertices[2]); return }
	whole := make([][2]i32, len(ring), context.temp_allocator)
	for &p, i in whole { p = linalg.array_cast(linalg.round(ring[i] * 100), i32) }
	for t in buildings.triangulate(whole, {u32(len(ring))}, context.temp_allocator) { append(b.indices, vertices[t]) }
}

/*
Roof with the same slope on all sides, by moving all edges inwards until they meet. An edge that shrinks to nothing is removed, and the others continue.
This is the straight skeleton without split events. If one occurs, the rest is flat. Returns the height, or 0 if the footprint doesn't permit it.
*/
roof_hipped :: proc(b: Roof_Builder, outline: [][2]f64, slope, highest, overhang: f64, mansard := false) -> (rise: f64) {
	LEAST :: 0.8 // m, height
	// The lower part of mansard roofs is steep.
	STEEP, STEEP_INSET :: 2.2, 1.3
	height_at :: proc(inset, slope: f64, mansard: bool) -> f64 {
		return min(inset, STEEP_INSET) * STEEP + max(inset - STEEP_INSET, 0) * slope * 0.5 if mansard else inset * slope
	}
	ring := slice.clone_to_dynamic(outline, context.temp_allocator)
	remove_flat(&ring)
	if len(ring) < 3 || len(ring) > 40 { return 0 }
	if overhang > 0 {
		wider := slice.clone(ring[:], context.temp_allocator)
		for &p, i in wider { p -= (corner_move(ring[(i + len(ring) - 1) % len(ring)], p, ring[(i + 1) % len(ring)]) or_else 0) * overhang }
		copy(ring[:], wider)
	}
	first_corner, first_index := len(b.corners), len(b.indices)
	vertices := make([dynamic]u32, context.temp_allocator)
	for p in ring { append(&vertices, add_corner(b, p, 0, .Slope)) }
	inset := 0.0
	for stage := 0; stage < 12 && len(ring) >= 3; stage += 1 {
		n     := len(ring)
		moves := make([][2]f64, n, context.temp_allocator)
		for &m, i in moves { m = corner_move(ring[(i + n - 1) % n], ring[i], ring[(i + 1) % n]) or_else 0 }
		distance := highest / slope - inset
		if mansard && inset < STEEP_INSET - 0.01 { distance = min(distance, STEEP_INSET - inset) }
		for p, i in ring {
			q      := ring[(i + 1) % n]
			length := linalg.distance(p, q)
			shrink := linalg.dot(moves[i] - moves[(i + 1) % n], (q - p) / length)
			if shrink > 1e-6 { distance = min(distance, length / shrink) }
		}
		if distance <= 0.01 { break }
		next := make([dynamic][2]f64, n, context.temp_allocator)
		for &p, i in next { p = ring[i] + moves[i] * distance }
		if buildings.area(next[:]) < -0.01 || crosses_itself(next[:]) { break }
		inset += distance
		rise   = height_at(inset, slope, mansard)
		upper := make([dynamic]u32, n, context.temp_allocator)
		for &v, i in upper { v = add_corner(b, next[i], rise, .Slope) }
		for i in 0..<n {
			j := (i + 1) % n
			if linalg.distance(next[i], next[j]) < 0.02 { append(b.indices, vertices[i], vertices[j], upper[j]) } else { add_quad(b, vertices[i], vertices[j], upper[j], upper[i]) }
		}
		// Merges the corners that met.
		for i := 0; i < len(next) && len(next) > 0; {
			if len(next) > 1 && linalg.distance(next[i], next[(i + 1) % len(next)]) < 0.03 { ordered_remove(&next, i); ordered_remove(&upper, i) } else { i += 1 }
		}
		ring, vertices = next, upper
		if abs(buildings.area(ring[:])) < 0.05 { clear(&ring) }
	}
	if rise < LEAST {
		resize(b.corners, first_corner)
		resize(b.indices, first_index)
		return 0
	}
	if len(ring) >= 3 { add_cap(b, ring[:], vertices[:]) }
	return
}

/*
Roof of a rectangle with a constant profile along the ridge. `profile` has the position across the ridge, from 0 to 1, and the height, relative to `rise`.
`is_across` turns the ridge across the longer side. Returns the height of the highest point above the eaves.
*/
roof_profile :: proc(b: Roof_Builder, outline: [][2]f64, profile: [][2]f64, height, overhang: f64, is_across: bool) -> f64 {
	p := [4][2]f64{outline[0], outline[1], outline[2], outline[3]}
	if (linalg.distance(p[0], p[1]) > linalg.distance(p[1], p[2])) != is_across { p = {p[1], p[2], p[3], p[0]} } // the first side is a gable
	width := linalg.distance(p[0], p[1])
	last  := len(profile) - 1
	overhang := overhang
	// The first and the last segment continue beyond the walls.
	steep := [2]f64{(profile[1].y - profile[0].y) / (profile[1].x - profile[0].x), (profile[last].y - profile[last - 1].y) / (profile[last].x - profile[last - 1].x)} * height / width
	most  := max(steep[0], -steep[1], 0)
	if most > 0 { overhang = min(overhang, HOUSE_WALLS / most) } // the eaves of steep roofs would be too low
	low   := most * overhang // of the roof at the walls, above the lowest point
	along := linalg.normalize0(p[2] - p[1]) * overhang

	starts := make([]u32, len(profile), context.temp_allocator)
	ends   := make([]u32, len(profile), context.temp_allocator)
	gables := make([][2]u32, len(profile), context.temp_allocator)
	for q, i in profile {
		beyond := -overhang if i == 0 else overhang if i == last else 0
		t      := q.x + beyond / width
		above  := low + q.y * height + (steep[0] if i == 0 else steep[1]) * beyond
		starts[i] = add_corner(b, math.lerp(p[0], p[1], t) - along, above, .Slope)
		ends[i]   = add_corner(b, math.lerp(p[3], p[2], t) + along, above, .Slope)
		gables[i] = {add_corner(b, math.lerp(p[0], p[1], q.x), low + q.y * height, .Shell), add_corner(b, math.lerp(p[3], p[2], q.x), low + q.y * height, .Shell)}
	}
	for i in 0..<last {
		add_quad(b, starts[i], starts[i + 1], ends[i + 1], ends[i])
		if overhang > 0 { add_quad(b, starts[i + 1], starts[i], ends[i], ends[i + 1]) } // the underside
	}
	// Walls between the eaves and the roof.
	base: [4]u32
	for &v, i in base { v = add_corner(b, p[i], low, .Shell) }
	append(b.indices, base[0], base[1], gables[last][0], base[2], base[3], gables[0][1])
	for i in 0..<last {
		append(b.indices, base[0], gables[i + 1][0], gables[i][0])
		append(b.indices, base[2], gables[i][1], gables[i + 1][1])
	}
	if profile[last].y > 0 { add_quad(b, base[1], base[2], gables[last][1], gables[last][0]) }
	if profile[0].y > 0    { add_quad(b, base[3], base[0], gables[0][0], gables[0][1]) }
	highest := 0.0
	for q in profile { highest = max(highest, q.y) }
	return highest * height + low
}

// Single slope over any footprint, descending towards `down`.
roof_skillion :: proc(b: Roof_Builder, outline: [][2]f64, down: [2]f64, slope, highest, base: f64) -> (rise: f64) {
	low, high := math.inf_f64(1), math.inf_f64(-1)
	for p in outline { low, high = min(low, linalg.dot(p, down)), max(high, linalg.dot(p, down)) }
	rise = min((high - low) * slope, highest)
	if rise < 0.3 { return 0 }
	tops := make([]u32, len(outline), context.temp_allocator)
	for p, i in outline { tops[i] = add_corner(b, p, base + (high - linalg.dot(p, down)) / (high - low) * rise, .Slope) }
	add_cap(b, outline, tops)
	for p, i in outline {
		j := (i + 1) % len(outline)
		q := outline[j]
		a, c := (high - linalg.dot(p, down)) / (high - low) * rise, (high - linalg.dot(q, down)) / (high - low) * rise
		add_quad(b, add_corner(b, p, base, .Shell), add_corner(b, q, base, .Shell), add_corner(b, q, base + c, .Shell), add_corner(b, p, base + a, .Shell))
	}
	return rise + base
}

// Dome over a convex footprint. `stretch` is the height relative to the radius.
roof_dome :: proc(b: Roof_Builder, outline: [][2]f64, size, stretch: f64) -> (rise: f64) {
	RINGS :: 6
	middle := buildings.point_inside(outline)
	rise = min(math.sqrt(size / math.PI) * stretch, 50)
	before := make([]u32, len(outline), context.temp_allocator)
	for p, i in outline { before[i] = add_corner(b, p, 0, .Slope) }
	for ring in 1..=RINGS {
		angle := f64(ring) / RINGS * math.PI / 2
		scale, above := math.cos(angle), math.sin(angle) * rise
		if ring == RINGS {
			top := add_corner(b, middle, rise, .Slope)
			for v, i in before { append(b.indices, v, before[(i + 1) % len(before)], top) }
			break
		}
		upper := make([]u32, len(outline), context.temp_allocator)
		for p, i in outline { upper[i] = add_corner(b, middle + (p - middle) * scale, above, .Slope) }
		for v, i in before { j := (i + 1) % len(before); add_quad(b, v, before[j], upper[j], upper[i]) }
		before = upper
	}
	return
}

/*
Roof with the shape in `look`. Returns its height above the eaves, or 0 if the footprint doesn't permit it, so that it must be flat. `along` is the direction
of the longest wall, and `is_rectangle` whether the footprint is approximately one.
*/
roof_shaped :: proc(b: Roof_Builder, building: terrain.Building, look: Building_Look, outline: [][2]f64, along: [2]f64, size, highest: f64, is_rectangle: bool) -> f64 {
	overhang := OVERHANG if look.is_house else 0
	facing: [2]f64 // of the main slope, or 0 if unknown
	if building.ridge > terrain.RIDGE_ACROSS {
		angle := f64(building.ridge - 3) / terrain.RIDGE_DIRECTIONS * math.TAU
		facing = {math.sin(angle), math.cos(angle)}
	}
	width, length: f64
	is_across := building.ridge == terrain.RIDGE_ACROSS
	if len(outline) == 4 {
		a, c   := outline[1] - outline[0], outline[2] - outline[1]
		width, length = min(linalg.length(a), linalg.length(c)), max(linalg.length(a), linalg.length(c))
		if facing != 0 {
			long := a if linalg.length(a) > linalg.length(c) else c
			is_across = abs(linalg.dot(linalg.normalize0(long), facing)) > 0.7 // the ridge is perpendicular to the direction
		}
	}
	span := length if is_across else width
	GAMBREL := [][2]f64{{0, 0}, {0.18, 0.6}, {0.5, 1}, {0.82, 0.6}, {1, 0}}
	#partial switch look.shape {
	case .Skillion:
		down := facing if facing != 0 else [2]f64{-along.y, along.x} * (1 if look.random & 1 == 0 else -1)
		return roof_skillion(b, outline, down, 0.2, highest, HOUSE_WALLS if look.is_house else 0)
	case .Dome, .Onion:
		stretch := 1.0 if look.shape == .Dome else 1.6
		if building.use == .Hangar { stretch = min(stretch, highest / math.sqrt(size / math.PI)) } // leaves space for the doors
		return roof_dome(b, outline, size, stretch)
	case .Mansard:   return roof_hipped(b, outline, ROOF_SLOPE, max(highest, 4), HOUSE_WALLS / 2.2 if look.is_house else 0, mansard = true)
	case .Pyramidal:
		// Steep on towers.
		slope := 1.3 if size < 200 && building.height > 150 else ROOF_SLOPE
		return roof_hipped(b, outline, slope, 30 if slope > 1 else highest, overhang)
	case .Gabled:
		if !is_rectangle { break }
		if building.use == .Greenhouse {
			// Several spans of 7 m.
			spans   := clamp(int(math.round(span / 7)), 1, 24)
			profile := make([][2]f64, spans * 2 + 1, context.temp_allocator)
			for &q, i in profile { q = {f64(i) / f64(spans * 2), f64(i % 2)} }
			return roof_profile(b, outline, profile, 1.5, 0, is_across)
		}
		return roof_profile(b, outline, {{0, 0}, {0.5, 1}, {1, 0}}, min(span / 2 * ROOF_SLOPE, highest), overhang, is_across)
	case .Saltbox:
		if is_rectangle { return roof_profile(b, outline, {{0, 0}, {0.35, 1}, {1, 0.1}}, min(span / 2 * ROOF_SLOPE * 1.2, highest), overhang, is_across) }
	case .Gambrel:
		if is_rectangle { return roof_profile(b, outline, GAMBREL, min(span * 0.42, highest * 1.3), overhang, is_across) }
	case .Round:
		if !is_rectangle { break }
		profile: [11][2]f64
		for &q, i in profile { t := f64(i) / 10; q = {t, 1 - (2 * t - 1) * (2 * t - 1)} }
		return roof_profile(b, outline, profile[:], min(span * 0.22, highest * 1.3), overhang, is_across)
	}
	return roof_hipped(b, outline, ROOF_SLOPE, highest, overhang)
}

// Remains of the walls, with a broken upper edge.
roof_ruins :: proc(b: Roof_Builder, look: Building_Look, outline: [][2]f64, ends: []u32, height: f64) {
	r     := Random{look.random ~ 0x7F4A7C15 | 1}
	start := 0
	for end in ends {
		for i in start..<int(end) {
			from, to := outline[i], outline[i + 1 if i + 1 < int(end) else start]
			length   := linalg.distance(from, to)
			if length < 0.5 { continue }
			x     := (to - from) / length
			count := clamp(int(length / 2.5), 1, 60)
			for k in 0..<count {
				if random_next(&r) < 0.12 { continue } // collapsed
				middle := math.lerp(from, to, (f64(k) + 0.5) / f64(count)) + [2]f64{-x.y, x.x} * 0.3
				roof_box(b, middle, x, {length / f64(count) / 2 + 0.02, 0.3}, 0, max(height * (0.35 + 0.75 * random_next(&r)), 0.6), .Box)
			}
		}
		start = int(end)
	}
}

/*
Walls of a house, with the entrance towards `street`, a direction, or 0 if unknown. `outline` contains all rings, with their end offsets in `ends`.
*/
house_walls :: proc(b: Roof_Builder, outline: [][2]f64, ends: []u32, street: [2]f64) {
	front, best := -1, 0.0
	for p, i in outline[:ends[0]] {
		step   := outline[(i + 1) % int(ends[0])] - p
		length := linalg.length(step)
		if length < 2.5 { continue }
		score := length
		if street != 0 { score = (linalg.dot([2]f64{step.y, -step.x} / length, street) + 1) * min(length, 6) }
		if score > best { front, best = i, score }
	}
	start := 0
	for end in ends {
		for i in start..<int(end) {
			from, to := outline[i], outline[i + 1 if i + 1 < int(end) else start]
			length := linalg.distance(from, to)
			first  := u32(len(b.corners)) * 2
			add_corner(b, from, length, .Front_Start if i == front else .House_Start)
			add_corner(b, to,   length, .Front_End   if i == front else .House_End)
			append(b.indices, first, first + 2, first + 1, first + 1, first + 2, first + 3)
		}
		start = int(end)
	}
}

// Points on the streets of a tile, in a grid, to find the nearest one.
Street_Map :: struct {
	cells: [STREET_CELLS * STREET_CELLS][dynamic][2]f64, // in quantized units of the tile
}
STREET_CELLS :: 32 // per side of the tile, 150 m each

@(private="file") STREET_CELL :: terrain.ROAD_STEPS / STREET_CELLS

street_map_make :: proc(all: []terrain.Road) -> (m: ^Street_Map) {
	SPACING :: 200.0 // 15 m
	m = new(Street_Map, context.temp_allocator)
	for &cell in m.cells { cell.allocator = context.temp_allocator }
	for road in all {
		if road.class > .Service || road.class == .Motorway || .Tunnel in road.flags || len(road.points) < 2 { continue }
		for p, i in road.points[:len(road.points) - 1] {
			from, to := linalg.to_f64(p.at), linalg.to_f64(road.points[i + 1].at)
			count := int(linalg.distance(from, to) / SPACING) + 1
			for j in 0..=count {
				at   := math.lerp(from, to, f64(j) / f64(count))
				cell := linalg.to_int(linalg.floor(at / STREET_CELL))
				if cell.x >= 0 && cell.y >= 0 && cell.x < STREET_CELLS && cell.y < STREET_CELLS { append(&m.cells[cell.y * STREET_CELLS + cell.x], at) }
			}
		}
	}
	return
}

// Vector to the nearest street, or 0 if there is none within about 150 m.
street_nearest :: proc(m: ^Street_Map, at: [2]f64) -> (step: [2]f64) {
	cell := linalg.to_int(linalg.floor(at / STREET_CELL))
	for y in max(cell.y - 1, 0)..=min(cell.y + 1, STREET_CELLS - 1) {
		for x in max(cell.x - 1, 0)..=min(cell.x + 1, STREET_CELLS - 1) {
			for p in m.cells[y * STREET_CELLS + x] { if step == 0 || linalg.length(p - at) < linalg.length(step) { step = p - at } }
		}
	}
	return
}

// Displacement of a corner if both adjacent edges move inwards by 1. The interior is on the left.
@(private="file")
corner_move :: proc(before, at, after: [2]f64) -> (move: [2]f64, ok: bool) {
	a, b := linalg.normalize0(at - before), linalg.normalize0(after - at)
	n, m := [2]f64{-a.y, a.x}, [2]f64{-b.y, b.x}
	sum  := 1 + linalg.dot(n, m)
	if sum < 0.15 { return (n + m) / 0.15, true } // very acute
	return (n + m) / sum, true
}

// Removes duplicates, and corners without a change of direction.
@(private="file")
remove_flat :: proc(ring: ^[dynamic][2]f64) {
	for i := 0; i < len(ring) && len(ring) > 3; {
		p, q, r := ring[(i + len(ring) - 1) % len(ring)], ring[i], ring[(i + 1) % len(ring)]
		a, b := q - p, r - q
		if linalg.length(b) < 0.15 || abs(linalg.cross(linalg.normalize0(a), linalg.normalize0(b))) < 0.02 { ordered_remove(ring, i) } else { i += 1 }
	}
}

@(private="file")
crosses_itself :: proc(ring: [][2]f64) -> bool {
	n := len(ring)
	for i in 0..<n {
		a, b := ring[i], ring[(i + 1) % n]
		for j in i + 2..<n {
			if i == 0 && j == n - 1 { continue }
			c, d := ring[j], ring[(j + 1) % n]
			s, t := linalg.cross(b - a, c - a), linalg.cross(b - a, d - a)
			u, v := linalg.cross(d - c, a - c), linalg.cross(d - c, b - c)
			if s * t < -1e-9 && u * v < -1e-9 { return true }
		}
	}
	return false
}

// Low wall around a flat roof.
roof_parapet :: proc(b: Roof_Builder, ring: [][2]f64, height: f64) {
	THICK :: 0.3 // m
	for p, i in ring {
		step   := ring[(i + 1) % len(ring)] - p
		length := linalg.length(step)
		if length < 0.8 { continue }
		x := step / length
		add_box(b, b.edges, p + step / 2 + [2]f64{-x.y, x.x} * THICK / 2, x, {length / 2, THICK / 2}, 0, height, .Parapet)
	}
}

// Upright box from `low` to `high`. `x` is its direction.
@(private="file")
add_box :: proc(b: Roof_Builder, list: ^[dynamic]Building_Box, center, x, half: [2]f64, low, high: f64, part: Building_Part) {
	at    := linalg.clamp(b.to_units * center, f64(min(i16)), f64(max(i16)))
	size  := linalg.clamp(half * 20, 1, 65535)
	angle := math.atan2(x.y, x.x) / math.TAU * 65536
	append(list, Building_Box{
		center   = {i16(math.round(at.x)), i16(math.round(at.y))},
		half     = {u16(math.round(size.x)), u16(math.round(size.y))},
		turned   = u16(int(math.round(angle)) & 0xFFFF),
		low      = u8(clamp(math.round(low * 10), 0, 255)),
		high     = u8(clamp(math.round(high * 10), 0, 255)),
		building = b.building | u32(part) << 17,
	})
}

roof_box :: proc(b: Roof_Builder, center, x, half: [2]f64, low, high: f64, part: Building_Part) { add_box(b, b.boxes, center, x, half, low, high, part) }

/*
Details of a flat roof. `outline` contains all rings, with their end offsets in `ends`, and `along` is the direction of the longest wall.
*/
roof_details :: proc(b: Roof_Builder, look: Building_Look, outline: [][2]f64, ends: []u32, along: [2]f64, height, size: f64) {
	MOST :: 900 // boxes per building
	r      := Random{look.random ~ 0x5BD1E995 | 1}
	across := [2]f64{-along.y, along.x}
	from, to: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
	for p in outline[:ends[0]] {
		at := [2]f64{linalg.dot(p, along), linalg.dot(p, across)}
		from, to = linalg.min(from, at), linalg.max(to, at)
	}
	place :: proc(along, across, at: [2]f64) -> [2]f64 { return along * at.x + across * at.y }
	put :: proc(b: Roof_Builder, outline: [][2]f64, ends: []u32, center, along, half: [2]f64, low, high, margin: f64, part: Building_Part) -> bool {
		if !roof_fits(outline, ends, center, along, {-along.y, along.x}, -half - margin, half + margin) { return false }
		roof_box(b, center, along, half, low, high, part)
		return true
	}

	#partial switch look.class {
	case .Industrial:
		/*
		Skylights and smoke vents on a regular grid, with alternate rows offset by half its spacing. Some halls have solar panels between them.
		*/
		if size < 400 { break }
		spacing := [2]f64{12 + 4 * random_next(&r), 9 + 3 * random_next(&r)}
		strips  := random_next(&r) < 0.25 // long ones instead
		solar   := random_next(&r) < 0.18
		if strips { spacing = {18, 10} }
		half  := [2]f64{4.5, 0.6} if strips else {1.3, 0.95}
		count := linalg.to_int(linalg.ceil((to - from) / spacing))
		grow  := math.sqrt(max(f64(count.x * count.y) / MOST, 1))
		spacing *= grow
		count    = linalg.to_int(linalg.ceil((to - from) / spacing))
		for y in 0..<count.y {
			for x in 0..<count.x {
				at := from + ([2]f64{f64(x) + (0.25 if y % 2 == 0 else 0.75), f64(y) + 0.5}) * spacing
				vent := !strips && (x + y / 2) % 3 == 0
				put(b, outline, ends, place(along, across, at), along, half, 0, 0.85 if vent else 0.4, 1, .Vent if vent else .Skylight)
				if solar && (x / 5 + y / 4) % 3 != 0 {
					for row in 0..<2 {
						put(b, outline, ends, place(along, across, at + {spacing.x / 2, spacing.y * (0.24 if row == 0 else -0.24)}), along, {spacing.x * 0.34, spacing.y * 0.17}, 0.2, 0.5, 1, .Solar)
					}
				}
			}
		}
	case .Terminal:
		// Rows of long glass strips.
		for y := from.y + 8; y < to.y - 4; y += 15 {
			for x := from.x + 14; x < to.x - 8; x += 30 {
				put(b, outline, ends, place(along, across, {x, y}), along, {10, 1.1}, 0, 0.9, 1.5, .Skylight)
			}
		}
	case .City, .Tower, .Regional:
		// Stairwells and elevator machine rooms, and smaller structures.
		if size < 70 { break }
		middle := (from + to) / 2
		amount := min(int(size / 90) + 1, 14)
		for i in 0..<amount {
			at   := middle + ([2]f64{random_next(&r), random_next(&r)} - 0.5) * (to - from) * 0.85
			half := [2]f64{0.8 + 1.4 * random_next(&r), 0.8 + 1.2 * random_next(&r)}
			high := 0.6 + 1.4 * random_next(&r)
			if i == 0 {
				grow := clamp(math.sqrt(size) * 0.13, 1.8, 7)
				half, high = {grow, grow * 0.7}, clamp(grow, 2.6, 5)
				at = middle + (at - middle) * 0.3
			}
			center := place(along, across, at)
			if is_taken(b, center, linalg.length(half)) { continue }
			part := Building_Part.Skylight if i % 4 == 3 else .Box
			if !put(b, outline, ends, center, along, half, 0, high if part == .Box else 0.4, 0.8, part) { continue }
			append(b.taken, [3]f64{center.x, center.y, linalg.length(half)})
		}
	case .House:
		if size > 40 && random_next(&r) < 0.5 {
			at := (from + to) / 2 + ([2]f64{random_next(&r), random_next(&r)} - 0.5) * (to - from) * 0.6
			put(b, outline, ends, place(along, across, at), along, {1.2, 1}, 0, 2.2, 0.4, .Box)
		}
	}
}

// Chimneys of a pitched roof with the given height above the eaves.
roof_chimneys :: proc(b: Roof_Builder, look: Building_Look, outline: [][2]f64, along: [2]f64, rise, size: f64) {
	r := Random{look.random ~ 0x2C1B3C6D | 1}
	if look.class != .House && look.class != .City || random_next(&r) > 0.5 { return }
	middle := buildings.point_inside(outline)
	for i in 0..<(2 if size > 160 else 1) {
		away := (random_next(&r) * 0.5 + 0.15) * math.sqrt(size) * (1 if i == 0 else -1) * 0.5
		roof_box(b, middle + along * away, along, {0.45, 0.3}, 0, rise + 0.7, .Chimney)
	}
}
