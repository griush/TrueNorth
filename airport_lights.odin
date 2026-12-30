package truenorth

import "airports"
import "core:math"
import "core:math/linalg"
import "earth"
import "roads"
import "terrain"

/*
Airport lights that don't belong to a runway (for those, see runways.odin). They are placed on the terrain and stored in its tiles, together with
street lamps, see lights.odin. OpenStreetMap rarely maps them, so they are placed procedurally according to common practice:

- blue edge lights along taxiways and aprons
- green taxiway centerline lights, at large airports
- runway guard lights: pairs of alternately flashing yellow lights at runway holding positions
- apron floodlights on high masts
- the aerodrome beacon: rotating, alternating white and green
- approach lights, from the light rows that the generator stores for each runway
*/
Airport_Light :: struct {
	location: earth.Location, // the height is a lower bound for that of the light, or 0 to use terrain height only
	kind:     Light_Kind,
	heading:  f64, // radians, for directional lights
	candela:  f64, // only for .Flood
	phase:    f64, // 0 to 1, for flashing lights
}

airport_is_lit :: proc(airport: airports.Airport) -> bool {
	for r in airport.runways { if len(r.lights) > 0 && len(r.heights) >= 2 { return true } }
	return false
}

// A 2D projection of all paved surfaces, with a spatial hash of the taxiway segments.
@(private="file")
Lit_Map :: struct {
	center:  [3]f64,
	axes:    earth.Axes,
	arcs:    [dynamic]Lit_Arc,
	squares: map[[2]int][dynamic]int, // indices into `arcs`
	aprons:  []Lit_Apron,
	runways: [dynamic]airports.Shape,
}
@(private="file")
Lit_Arc :: struct { using arc: roads.Arc, half: f64 } // half width
@(private="file")
Lit_Apron :: struct { borders: []Flat_Border, low, high: [2]f64 }

@(private="file") SQUARE :: 100.0 // m
@(private="file") FAR    :: 60.0  // m. The distance is clamped to this.

@(private="file")
flat_place :: proc(m: ^Lit_Map, l: earth.Location) -> [2]f64 {
	from := earth.position(l) - m.center
	return {linalg.dot(from, m.axes.east), linalg.dot(from, m.axes.north)}
}

// Signed distance in m to the edge of the nearest taxiway, negative inside, and the width of that taxiway.
@(private="file")
to_taxiway :: proc(m: ^Lit_Map, at: [2]f64) -> (away, width: f64) {
	away = FAR
	for i in m.squares[{int(math.floor(at.x / SQUARE)), int(math.floor(at.y / SQUARE))}] {
		a := m.arcs[i]
		if d := roads.arc_distance(a.arc, at) - a.half; d < away { away, width = d, a.half * 2 }
	}
	return
}

@(private="file")
to_apron :: proc(m: ^Lit_Map, at: [2]f64) -> (away: f64) {
	away = FAR
	for apron in m.aprons {
		if at.x < apron.low.x - away || at.y < apron.low.y - away || at.x > apron.high.x + away || at.y > apron.high.y + away { continue }
		if winding(apron.borders, at) > 0 { return 0 }
		for b in apron.borders {
			step := b.to - b.from
			t    := clamp(linalg.dot(at - b.from, step) / max(linalg.dot(step, step), 1e-9), 0, 1)
			away  = min(away, linalg.distance(at, b.from + step * t))
		}
	}
	return
}

@(private="file")
to_runway :: proc(m: ^Lit_Map, at: [2]f64) -> (away: f64) {
	away = 1e6
	position := m.center + m.axes.east * at.x + m.axes.north * at.y
	for s in m.runways { away = min(away, airports.distance_outside(s, airports.to_runway(s, position))) }
	return
}

airport_lights_make :: proc(airport: airports.Airport, aprons: []Apron_Borders) -> []Airport_Light {
	if !airport_is_lit(airport) { return nil }
	list := make([dynamic]Airport_Light)
	context.allocator = context.temp_allocator

	m := Lit_Map{center = earth.position(airport.location)}
	m.axes = earth.axes(m.center)
	jets, large := false, false
	for r in airport.runways {
		if len(r.heights) < 2 { continue }
		append(&m.runways, airports.shape_make(r))
		if len(r.lights) == 0 { continue }
		jets  ||= airports.for_jets(r)
		large ||= airports.for_large(r)
	}
	m.aprons = make([]Lit_Apron, len(aprons))
	for &a, i in m.aprons {
		a = {make([]Flat_Border, len(aprons[i].borders)), math.inf_f64(1), math.inf_f64(-1)}
		for &b, j in a.borders {
			from := aprons[i].borders[j]
			b      = {flat_place(&m, from.from), flat_place(&m, from.to), from.inner}
			a.low  = linalg.min(a.low, b.from)
			a.high = linalg.max(a.high, b.from)
		}
	}
	for t in airport.taxiways {
		if t.width == 0 { continue }
		for p, i in t.points[:max(len(t.points) - 1, 0)] {
			a := Lit_Arc{{flat_place(&m, p.location), flat_place(&m, t.points[i + 1].location), p.bend}, t.width / 2}
			around := a.half + FAR + abs(a.bend) * linalg.distance(a.from, a.to) / 2
			low, high := linalg.min(a.from, a.to) - around, linalg.max(a.from, a.to) + around
			for y in int(math.floor(low.y / SQUARE))..=int(math.floor(high.y / SQUARE)) {
				for x in int(math.floor(low.x / SQUARE))..=int(math.floor(high.x / SQUARE)) {
					square := &m.squares[{x, y}]
					if square == nil {
						m.squares[{x, y}] = {}
						square = &m.squares[{x, y}]
					}
					append(square, len(m.arcs))
				}
			}
			append(&m.arcs, a)
		}
	}

	add :: proc(list: ^[dynamic]Airport_Light, m: ^Lit_Map, at: [2]f64, l: Airport_Light) {
		l := l
		l.location = earth.location(m.center + m.axes.east * at.x + m.axes.north * at.y)
		l.location.height = 0
		append(list, l)
	}
	// No edge lights where the edge adjoins other pavement. Small gaps count as paved, see `paved_at`.
	is_edge :: proc(m: ^Lit_Map, at: [2]f64) -> bool {
		if to_runway(m, at) < 4 { return false }
		away, width := to_taxiway(m, at)
		apron := to_apron(m, at)
		return away > 1.2 && apron > 1.2 && max(away, 0) + apron > 1.5 * width
	}

	BESIDE :: 1.5 // m, offset from the edge
	for t in airport.taxiways {
		if len(t.points) < 2 { continue }
		// 60 m spacing, reduced in curves to keep their shape recognizable.
		for side in ([3]f64{-1, 0, 1}) {
			if side == 0 && (!large || t.is_lane) || side != 0 && t.width == 0 { continue }
			left := 7.0 // m to the next light
			for p, i in t.points[:len(t.points) - 1] {
				arc    := roads.Arc{flat_place(&m, p.location), flat_place(&m, t.points[i + 1].location), p.bend}
				length := roads.arc_length(arc)
				if length < 0.1 { continue }
				turned  := 4 * math.atan(abs(arc.bend)) / length // curvature, radians per m
				spacing := clamp(0.25 / max(turned, 1e-6), 8, 30 if side == 0 else 45)
				left     = min(left, spacing)
				for ; left < length; left += spacing {
					part    := left / length
					at      := roads.arc_point(arc, part)
					along   := linalg.normalize0(roads.arc_point(arc, part + 0.01) - roads.arc_point(arc, part - 0.01))
					heading := math.atan2(along.x, along.y)
					if side == 0 {
						if to_runway(&m, at) > 0 { add(&list, &m, at, {kind = .Taxi_Center, heading = heading}) }
						continue
					}
					at += [2]f64{along.y, -along.x} * side * (t.width / 2 + BESIDE)
					if is_edge(&m, at) { add(&list, &m, at, {kind = .Taxi_Edge}) }
				}
				left -= length
			}
		}
	}

	masts: [dynamic][2]f64
	for apron in m.aprons {
		EDGES :: 45.0 // m
		MASTS :: 70.0
		to_edge, to_mast := EDGES / 2, MASTS / 2
		for b in apron.borders {
			length := linalg.distance(b.from, b.to)
			if length < 0.1 { continue }
			along   := (b.to - b.from) / length
			outward := [2]f64{along.y, -along.x}
			for ; to_edge < length; to_edge += EDGES {
				at := b.from + along * to_edge + outward * BESIDE
				if !b.inner && is_edge(&m, at) { add(&list, &m, at, {kind = .Taxi_Edge}) }
			}
			to_edge -= length
			mast: for ; to_mast < length; to_mast += MASTS {
				at := b.from + along * to_mast + outward * 4
				away, _ := to_taxiway(&m, at)
				if b.inner || away < 25 || to_apron(&m, at) < 3 || to_runway(&m, at) < 100 { continue }
				for other in masts { if linalg.distance(other, at) < MASTS * 0.7 { continue mast } }
				append(&masts, at)
				add(&list, &m, at, {kind = .Flood, candela = 16_000 if jets else 5000})
			}
			to_mast -= length
		}
	}

	for h in airport.holds {
		if h.kind != .Runway { continue }
		sine, cosine := math.sincos(h.heading)
		for side in ([2]f64{-1, 1}) {
			for lamp in 0..<2 { // the pair flashes alternately
				at := flat_place(&m, h.location) + [2]f64{cosine, -sine} * side * (h.width / 2 + 2 + 0.5 * f64(lamp))
				add(&list, &m, at, {kind = .Guard, heading = h.heading, phase = f64(lamp) / 2})
			}
		}
	}

	// Next to the apron nearest to the center of the airport.
	beacon := [2]f64{}
	nearest := math.inf_f64(1)
	for at in masts { if d := linalg.length(at); d < nearest { beacon, nearest = at, d } }
	add(&list, &m, beacon, {kind = .Beacon, phase = f64(len(list) % 7) / 7})

	for r in airport.runways {
		if len(r.heights) < 2 { continue }
		s := airports.shape_make(r)
		for row in r.lights {
			if row.kind != .Approach && row.kind != .Flash { continue }
			first := row.seen[0] != .None // visible when approaching from end 0
			color := row.seen[0] if first else row.seen[1]
			way   := s.along if first else -s.along
			l     := Airport_Light{kind = .Flash if row.kind == .Flash else .Approach_Red if color == .Red else .Approach}
			l.heading = math.atan2(linalg.dot(way, m.axes.east), linalg.dot(way, m.axes.north))
			if row.kind == .Flash {
				index, count := airports.flash_order(r.lights, row)
				l.phase = f64(index) / f64(count + 3) // plus a pause between sequences
			}
			for i in 0..<row.count {
				at := airports.light_at(row, i)
				// Mounted on poles, to keep the row level with the runway. Terrain above that level takes precedence.
				l.location = airports.from_runway(s, at)
				l.location.height = airports.height_along(s, clamp(at.x, 0, s.length)) + 0.5
				append(&list, l)
			}
		}
	}
	return list[:]
}

/*
Appends the lights inside this tile to its lamps. `Light_Point.kind` stores the heading or the intensity in 14 bits, from bit 16.
Taxiway lights are dense, so distant tiles only keep a subset, as with street lamps.
*/
airport_lights_in_tile :: proc(pavements: []Pavement, tile: terrain.Tile, header: terrain.Header, heights: ^terrain.Heights, lamps: []Block_Light) -> []Block_Light {
	if tile.level < terrain.ROADS_MIN_LEVEL || tile.level > terrain.ROADS_LEVEL { return lamps }
	levels := uint(terrain.ROADS_LEVEL - tile.level)
	size   := terrain.level_spacing(tile.level) * terrain.QUADS
	center := earth.position(terrain.tile_location(tile, terrain.QUADS / 2))
	list   := make([dynamic]Block_Light, context.temp_allocator)
	for p in pavements {
		if len(p.lights) == 0 || linalg.distance(p.center, center) > p.radius + size { continue }
		for l, i in p.lights {
			dice  := (u32(i) + 1) * 0x9E3779B1
			dice   = (dice ~ dice >> 15) * 0x85EBCA6B
			dice  ~= dice >> 13
			until := uint(3)
			#partial switch l.kind {
			case .Taxi_Edge, .Taxi_Center, .Flood:
				until = uint(dice & 7)
				until = 0 if until < 4 else 1 if until < 6 else until - 4
			}
			if until < levels { continue }
			at := terrain.tile_sample(tile, l.location)
			if at.x < 0 || at.y < 0 || at.x >= terrain.QUADS || at.y >= terrain.QUADS { continue }
			height := terrain.height_in_tile(header, heights, at)
			if math.is_nan(height) { continue }
			random := dice >> 24
			value  := u32(math.round(l.heading / math.TAU * 16384)) & 0x3FFF
			#partial switch l.kind {
			case .Flood:                  value  = u32(l.candela / 10)
			case .Guard, .Beacon, .Flash: random = u32(l.phase * 255)
			}
			append(&list, Block_Light{
				{linalg.array_cast(at, f32), f32(max(height, l.location.height)), u32(l.kind) | u32(until) << 6 | random << 8 | value << 16},
				block_at(at),
			})
		}
	}
	if len(list) == 0 { return lamps }
	append(&list, ..lamps)
	return list[:]
}
