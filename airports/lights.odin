package airports

import "core:math"
import "core:strconv"
import "core:strings"
import "core:fmt"

/*
Runway lights, stored as rows in runway coordinates, so they always match the runway and are easy to edit. The generator uses OpenStreetMap data
where available, and `lights_standard` otherwise.
*/
Light_Row :: struct {
	kind:     Light_Kind,
	seen:     [2]Light_Color, // color as seen from the direction of end 0, and from that of end 1
	from, to: [2]f64,         // m along and across, of the first and last light
	count:    int,
	candela:  f64,            // intensity at night. Higher by day.
	angle:    f64,            // degrees, PAPI only: transition elevation, white above and red below
}

Light_Kind :: enum u8 {
	Edge,  // elevated edge light. Peak intensity along the runway, with lower intensity to the sides.
	Flush, // inset light, unidirectional
	Papi,  // glide path indicator
	Approach, // approach light, pole-mounted, only visible on approach
	Flash, // sequenced flashing approach light
}

Light_Color :: enum u8 { None, White, Yellow, Red, Green, Blue }

MAX_LIGHTS_IN_ROW :: 1000

@(private, rodata) LIGHT_KINDS  := [Light_Kind]string{.Edge = "edge", .Flush = "flush", .Papi = "papi", .Approach = "approach", .Flash = "flash"}
@(private, rodata) LIGHT_COLORS := [Light_Color]u8{.None = '-', .White = 'W', .Yellow = 'Y', .Red = 'R', .Green = 'G', .Blue = 'B'}

light_at :: proc(row: Light_Row, index: int) -> [2]f64 {
	return row.from + (row.to - row.from) * (f64(index) / f64(max(row.count - 1, 1)))
}

@(private)
parse_lights :: proc(rest: ^string) -> (row: Light_Row, ok: bool) {
	kind   := strings.split_iterator(rest, "\t") or_return
	colors := strings.split_iterator(rest, "\t") or_return
	found  := false
	for name, k in LIGHT_KINDS { if name == kind { row.kind = k; found = true } }
	if !found || len(colors) != 2 { return }
	for &seen, i in row.seen {
		found = false
		for letter, color in LIGHT_COLORS { if letter == colors[i] { seen = color; found = true } }
		if !found { return }
	}
	for value in ([]^f64{&row.from.x, &row.from.y, &row.to.x, &row.to.y}) {
		value^ = parse_number(rest) or_return
		if !(abs(value^) <= 2 * MAX_LENGTH) { return }
	}
	row.count   = strconv.parse_int(strings.split_iterator(rest, "\t") or_return) or_return
	row.candela = parse_number(rest) or_return
	if row.count < 1 || row.count > MAX_LIGHTS_IN_ROW || !(row.candela >= 0 && row.candela < 1e6) { return }
	if row.kind == .Papi {
		row.angle = parse_number(rest) or_return
		if !(row.angle > 0 && row.angle < 20) { return }
	}
	return row, true
}

@(private)
write_lights :: proc(b: ^strings.Builder, row: Light_Row) {
	fmt.sbprintf(b, "L\t%s\t%c%c", LIGHT_KINDS[row.kind], LIGHT_COLORS[row.seen[0]], LIGHT_COLORS[row.seen[1]])
	fmt.sbprintf(b, "\t%.1f\t%.1f\t%.1f\t%.1f\t%d\t%.0f", row.from.x, row.from.y, row.to.x, row.to.y, row.count, row.candela)
	if row.kind == .Papi { fmt.sbprintf(b, "\t%.3f", row.angle) }
	strings.write_byte(b, '\n')
}

// ---- Standard layouts. Dimensions from FAA Advisory Circular 150/5340-30.

EDGE_SPACING   :: 60.0 // m, maximum
CAUTION_LENGTH :: 610.0 // m, yellow zone before the runway end, or half the length of short runways
CENTER_SPACING :: 15.0

// Frangible elevated lights are kept clear of jet blast.
edge_distance :: proc(r: Runway) -> f64 { return r.width / 2 + (3 if for_jets(r) else 1) }

for_jets  :: proc(r: Runway) -> bool { return runway_length(r) >= 1500 && r.width >= 28 && is_paved(r) }
is_paved  :: proc(r: Runway) -> bool { return r.surface == .Asphalt || r.surface == .Concrete }
for_large :: proc(r: Runway) -> bool { return runway_length(r) >= 2400 && r.width >= 44 && is_paved(r) } // assumed to support CAT II/III operations

edge_candela :: proc(r: Runway) -> f64 { return 600 if for_jets(r) else 80 }

// Red before the displaced threshold, yellow in the caution zone, and white in between.
edge_colors :: proc(r: Runway, along: f64) -> (seen: [2]Light_Color) {
	length  := runway_length(r)
	caution := min(CAUTION_LENGTH, length / 2) if for_jets(r) else 0
	for &color, end in seen {
		from_start := along if end == 0 else length - along
		color = .Red if from_start < r.ends[end].displaced - 1 else .Yellow if length - from_start < caution else .White
	}
	return
}

// Alternating red and white in the last 900 m of the centerline, and red in the last 300 m.
center_colors :: proc(r: Runway, along: f64) -> (seen: [2]Light_Color) {
	length := runway_length(r)
	for &color, end in seen {
		left := length - along if end == 0 else along
		color = .Red if left < 300 || left < 900 && int(left / CENTER_SPACING) % 2 == 1 else .White
	}
	return
}

lights_edges :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	length := runway_length(r)
	pieces := int(math.ceil(length / EDGE_SPACING))
	for side in ([2]f64{-1, 1}) {
		first := len(rows)
		for i in 1..<pieces {
			at := [2]f64{length * f64(i) / f64(pieces), side * edge_distance(r)}
			light_add(rows, first, {.Edge, edge_colors(r, at.x), at, at, 1, edge_candela(r), 0})
		}
	}
}

// Green threshold lights, and red runway end lights.
lights_ends :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	BETWEEN :: 3.0 // m
	length  := runway_length(r)
	edge    := edge_distance(r)
	candela := edge_candela(r)
	add :: proc(rows: ^[dynamic]Light_Row, end: int, kind: Light_Kind, landing, leaving: Light_Color, along, from, to: f64, count: int, candela: f64) {
		seen := [2]Light_Color{landing, leaving} if end == 0 else [2]Light_Color{leaving, landing}
		append(rows, Light_Row{kind, seen, {along, from}, {along, to}, count, candela, 0})
	}
	for end in 0..<2 {
		displaced := r.ends[end].displaced
		place     := -1.0 if end == 0 else length + 1
		first     := Light_Color.Green if displaced == 0 else .Red
		group     := 4 if for_jets(r) else 3
		if for_large(r) {
			add(rows, end, .Flush, first, .Red, place, -edge, edge, int(math.round(2 * edge / BETWEEN)) + 1, candela)
		} else {
			for side in ([2]f64{-1, 1}) { add(rows, end, .Edge, first, .Red, place, side * edge, side * (edge - f64(group - 1) * BETWEEN), group, candela) }
		}
		if displaced == 0 { continue }
		// Within the runway, lights are inset, or beside it.
		place = displaced if end == 0 else length - displaced
		if for_large(r) {
			add(rows, end, .Flush, .Green, .None, place, -edge, edge, int(math.round(2 * edge / BETWEEN)) + 1, candela)
		} else {
			for side in ([2]f64{-1, 1}) { add(rows, end, .Edge, .Green, .None, place, side * edge, side * (edge + f64(group - 1) * BETWEEN), group, candela) }
		}
	}
}

// Runway centerline lights, and touchdown zone lights: 900 m of barrettes on both sides.
lights_center :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	OFFSET :: 0.6 // m, lateral offset from the painted centerline
	first := len(rows)
	for i in 1..<int(runway_length(r) / CENTER_SPACING) {
		at := [2]f64{f64(i) * CENTER_SPACING, OFFSET}
		light_add(rows, first, {.Flush, center_colors(r, at.x), at, at, 1, 250, 0})
	}
}

lights_touchdown :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	length := runway_length(r)
	for end in 0..<2 {
		start := r.ends[end].displaced
		for i in 1..=int(min(900, length / 2) / 30) {
			along := start + f64(i) * 30
			if end == 1 { along = length - along }
			for side in ([2]f64{-1, 1}) {
				seen := [2]Light_Color{.White, .None} if end == 0 else [2]Light_Color{.None, .White}
				append(rows, Light_Row{.Flush, seen, {along, side * 9}, {along, side * 12}, 3, 250, 0})
			}
		}
	}
}

/*
Approach lighting systems. Barrettes every 30 or 60 m on the extended centerline, and a wide crossbar at 300 m as a roll reference.

Large US airports use ALSF-2, and smaller ones MALSR, both with sequenced flashers. Others use the ICAO layouts, 900 m long. CAT II/III runways also have
red side row barrettes in the last 270 m.
*/
lights_approach :: proc(r: Runway, end: int, american: bool, rows: ^[dynamic]Light_Row) {
	if !for_jets(r) { return }
	bar :: proc(rows: ^[dynamic]Light_Row, r: Runway, end: int, kind: Light_Kind, color: Light_Color, before, from, to: f64, count: int, candela: f64) {
		along := r.ends[end].displaced - before
		kind  := kind
		if along > -20 { // inset, as aircraft roll there
			if kind == .Flash { return }
			kind = .Flush
		}
		if end == 0 {
			append(rows, Light_Row{kind, {color, .None}, {along, from}, {along, to}, count, candela, 0})
		} else {
			length := runway_length(r)
			append(rows, Light_Row{kind, {.None, color}, {length - along, -from}, {length - along, -to}, count, candela, 0})
		}
	}
	WHITE :: 700.0 // candela
	RED   :: 350.0
	FLASH :: 12000.0
	fog     := for_large(r)
	step    := 60.0 if american && !fog else 30.0 // m
	length  := 900.0 if !american else 720.0 if fog else 420.0
	for i in 1..=int(length / step) {
		before := f64(i) * step
		bar(rows, r, end, .Approach, .White, before, -2, 2, 5, WHITE)
		if fog && before < 280 {
			for side in ([2]f64{-1, 1}) { bar(rows, r, end, .Approach, .Red, before, side * 9, side * 12, 3, RED) }
		}
	}
	for side in ([2]f64{-1, 1}) {
		bar(rows, r, end, .Approach, .White, 300, side * 4.5, side * 15, 8, WHITE)
		if fog { bar(rows, r, end, .Approach, .White, 150, side * 4.5, side * 7.5, 3, WHITE) }
	}
	if !american { return }
	first, last := 300.0 if fog else 480.0, 720.0
	for before := first; before <= last; before += step { bar(rows, r, end, .Flash, .White, before, 0, 0, 1, FLASH) }
}

// Total number of flashers, and the index of this one, starting with the farthest.
flash_order :: proc(rows: []Light_Row, row: Light_Row) -> (index, count: int) {
	for other in rows {
		if other.kind != .Flash || other.seen != row.seen { continue }
		count += 1
		further := other.from.x < row.from.x if row.seen[0] != .None else other.from.x > row.from.x
		index += int(further)
	}
	return
}

/*
Four units beside the runway. The innermost has the highest transition angle, so on the glide path two units are white and two are red. `middle` is
the center of the unit row, along and across.
*/
lights_papi :: proc(end: int, middle: [2]f64, rows: ^[dynamic]Light_Row, path := 3.0) {
	BETWEEN :: 9.0 // m
	side := math.sign(middle.y)
	for minutes, i in ([4]f64{30, 10, -10, -30}) {
		at   := middle + {0, side * (f64(i) - 1.5) * BETWEEN}
		seen := [2]Light_Color{.White, .None} if end == 0 else [2]Light_Color{.None, .White}
		append(rows, Light_Row{.Papi, seen, at, at, 1, 3000, path + minutes / 60})
	}
}

// Left side as seen on approach, at a distance that provides threshold clearance for large aircraft.
papi_place :: proc(r: Runway, end: int) -> [2]f64 {
	over  := 23.0 if for_large(r) else 15.0 if for_jets(r) else 12.0 // m, threshold crossing height
	along := r.ends[end].displaced + over / math.tan(math.to_radians(f64(3)))
	// At least 15 m from the runway edge, or 10 m for small runways.
	across := r.width / 2 + (15 if for_jets(r) else 10) + 13.5
	return {along, -across} if end == 0 else {runway_length(r) - along, across}
}

lights_standard :: proc(r: Runway, american: bool, rows: ^[dynamic]Light_Row) {
	lights_edges(r, rows)
	lights_ends(r, rows)
	if for_large(r) {
		lights_center(r, rows)
		lights_touchdown(r, rows)
	}
	for end in 0..<2 {
		lights_approach(r, end, american, rows)
		if is_paved(r) { lights_papi(end, papi_place(r, end), rows) }
	}
}

// Merges this row into the last one if it is a continuation. `first` is the index of the first row eligible for merging.
light_add :: proc(rows: ^[dynamic]Light_Row, first: int, light: Light_Row) {
	if len(rows) > first {
		last := &rows[len(rows) - 1]
		if last.kind == light.kind && last.seen == light.seen && last.candela == light.candela && last.count < MAX_LIGHTS_IN_ROW {
			step := light.from - last.to
			if last.count == 1 || abs(step.x - (last.to.x - last.from.x) / f64(last.count - 1)) < 0.1 {
				last.to     = light.from
				last.count += 1
				return
			}
		}
	}
	append(rows, light)
}
