package truenorth

import "buildings"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:sync"
import "earth"
import "terrain"
import "vegetation"

/*
3D models on flat roofs: air conditioning on offices, shops, terminals and apartments, and rarely ducts. Rendered by props.odin. Runs on the loader threads,
as part of the mesh generation in building_tiles.odin.
*/
Roof_Props :: struct {
	aircons, ducts: [dynamic]Roof_Prop_Type,
	list:           [dynamic]Placed_Prop,
	tile:           terrain.Tile,
	center:         [3]f64, // of the tile
}

Roof_Prop_Type :: struct {
	index:     int, // in Prop_Catalogue
	low, high: [2]f64,
}

Placed_Prop :: struct { prop: Prop, block: int }

// Allocates with `context.allocator`.
roof_props_begin :: proc(catalogue: ^Prop_Catalogue, tile: terrain.Tile, center: [3]f64) -> (r: Roof_Props) {
	r.tile, r.center = tile, center
	r.aircons.allocator, r.ducts.allocator, r.list.allocator = context.allocator, context.allocator, context.allocator
	if catalogue == nil || tile.level != terrain.BUILDINGS_LEVEL { return }
	sync.guard(&catalogue.mutex)
	for t, i in catalogue.types {
		if t.model < 0 || !vegetation.has_tag(t.tags, "roof") { continue }
		type := Roof_Prop_Type{i, linalg.to_f64(t.low.xy), linalg.to_f64(t.low.xy + t.size.xy)}
		if vegetation.has_tag(t.tags, "aircon") { append(&r.aircons, type) }
		if vegetation.has_tag(t.tags, "duct")   { append(&r.ducts, type) }
	}
	return
}

/*
`outline` contains all rings, in meters east and north of `center`, which is in quads of the tile. `roof` is the height in m MSL. Areas in `b.taken` are
avoided.
*/
roof_props_add :: proc(
	r: ^Roof_Props, b: Roof_Builder, look: Building_Look, outline: [][2]f64, ends: []u32, along: [2]f64, center: [2]f64, to_quads: matrix[2, 2]f64,
	roof, size: f64, block: int,
) {
	if len(r.aircons) == 0 && len(r.ducts) == 0 { return }
	random := Random{look.random ~ 0x9E3779B1 | 1}
	area, chance: f64 // m² per unit, and the fraction of the buildings that have any
	switch look.class {
	case .House:      area, chance = 90, 0.15
	case .City:       area, chance = 260, 0.7
	case .Tower:      area, chance = 220, 0.95
	case .Terminal:   area, chance = 700, 1
	case .Regional:   area, chance = 700, 0.6
	case .Industrial: area, chance = 3500, 0.5
	}
	if size < 60 || random_next(&random) > chance { return }
	low, high: [2]f64 = math.inf_f64(1), math.inf_f64(-1)
	for p in outline[:ends[0]] { low, high = linalg.min(low, p), linalg.max(high, p) }
	for i in 0..<min(int(size / area) + 1, 16) {
		types := r.aircons[:]
		if look.class == .Industrial && i == 0 && random_next(&random) < 0.2 { types = r.ducts[:] }
		if len(types) == 0 { continue }
		type  := types[int(random_next(&random) * f64(len(types)))]
		turn  := math.atan2(along.y, along.x) + math.floor(random_next(&random) * 4) * math.PI / 2
		x     := [2]f64{math.cos(turn), math.sin(turn)}
		y     := [2]f64{-x.y, x.x}
		reach := linalg.length(type.high - type.low) / 2
		for _ in 0..<3 { // attempts
			middle := low + [2]f64{random_next(&random), random_next(&random)} * (high - low)
			origin := middle - (x * (type.low.x + type.high.x) + y * (type.low.y + type.high.y)) / 2
			if is_taken(b, middle, reach) || !roof_fits(outline, ends, origin, x, y, type.low - 0.8, type.high + 0.8) { continue }
			append(b.taken, [3]f64{middle.x, middle.y, reach})
			place := terrain.tile_location(r.tile, center + to_quads * origin)
			place.height = roof
			append(&r.list, Placed_Prop{{vec3_f32(earth.position(place) - r.center), f32(turn), 1, u32(type.index)}, block})
			break
		}
	}
}

// Appends the props to the data of the tile, and enters them in its blocks.
roof_props_end :: proc(r: ^Roof_Props, blocks: ^Building_Blocks, bytes: []u8, allocator := context.allocator) -> []u8 {
	if len(r.list) == 0 { return bytes }
	slice.stable_sort_by(r.list[:], proc(a, b: Placed_Prop) -> bool { return a.block < b.block })
	larger := make([]u8, mem.align_forward_int(len(bytes) + len(r.list) * size_of(Prop), 8), allocator)
	copy(larger, bytes)
	blocks.props = len(bytes)
	props := slice.reinterpret([]Prop, larger[len(bytes):][:len(r.list) * size_of(Prop)])
	for item, i in r.list {
		props[i] = item.prop
		block   := &blocks.blocks[item.block]
		if block.prop_count == 0 { block.first_prop = i }
		block.prop_count += 1
	}
	delete(bytes, allocator)
	return larger
}

is_taken :: proc(b: Roof_Builder, at: [2]f64, reach: f64) -> bool {
	for t in b.taken { if linalg.distance(t.xy, at) < t.z + reach { return true } }
	return false
}

// Whether a rectangle, given in the axes `x` and `y` at `origin`, is inside the outline. `ends` are those of its rings.
roof_fits :: proc(outline: [][2]f64, ends: []u32, origin, x, y, low, high: [2]f64) -> bool {
	start := u32(0)
	for end, r in ends {
		ring  := outline[start:end]
		start  = end
		if buildings.inside(ring, origin + x * (low.x + high.x) / 2 + y * (low.y + high.y) / 2) != (r == 0) { return false }
		for p, i in ring {
			a, b := p - origin, ring[(i + 1) % len(ring)] - origin
			from, to := [2]f64{linalg.dot(a, x), linalg.dot(a, y)}, [2]f64{linalg.dot(b, x), linalg.dot(b, y)}
			// Clips the edge to the rectangle.
			t0, t1 := 0.0, 1.0
			for axis in 0..<2 {
				step := to[axis] - from[axis]
				if abs(step) < 1e-9 {
					if from[axis] <= low[axis] || from[axis] >= high[axis] { t0, t1 = 1, 0 }
					continue
				}
				near, far := (low[axis] - from[axis]) / step, (high[axis] - from[axis]) / step
				t0, t1 = max(t0, min(near, far)), min(t1, max(near, far))
			}
			if t0 < t1 { return false }
		}
	}
	return true
}
