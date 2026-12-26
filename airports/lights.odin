package airports

import "core:math"
import "core:strconv"
import "core:strings"
import "core:fmt"

/*
The lights of a runway. They come in rows, with places in meters along and across the runway, so they always fit it and are easy to change
by hand. The generator takes them from the map where somebody drew them, and from `lights_standard` elsewhere.
*/
Light_Row :: struct {
	kind:     Light_Kind,
	seen:     [2]Light_Color, // by who flies from end 0 to end 1, and by who flies the other way
	from, to: [2]f64,         // m along and across, of the first and the last one
	count:    int,
	candela:  f64,            // at night. By day they are stronger.
	angle:    f64,            // degrees, only for PAPI: from above this angle it's white, and from below red
}

Light_Kind :: enum u8 {
	Edge,  // on a small pole. Brightest from the front, but you also see them from the side.
	Flush, // in the ground, so that wheels can roll over them. Only seen from the front.
	Papi,  // shows if you come too high or too low
}

Light_Color :: enum u8 { None, White, Yellow, Red, Green, Blue }

MAX_LIGHTS_IN_ROW :: 1000

@(private, rodata) LIGHT_KINDS  := [Light_Kind]string{.Edge = "edge", .Flush = "flush", .Papi = "papi"}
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

// ---- Where they usually are. Distances are from the FAA's Advisory Circular 150/5340-30.

EDGE_SPACING   :: 60.0 // m, at most
CAUTION_LENGTH :: 610.0 // m before the end that are yellow, or half of a short runway
CENTER_SPACING :: 15.0

// Jets blow lights away that are too close.
edge_distance :: proc(r: Runway) -> f64 { return r.width / 2 + (3 if for_jets(r) else 1) }

for_jets  :: proc(r: Runway) -> bool { return runway_length(r) >= 1500 && r.width >= 28 && is_paved(r) }
is_paved  :: proc(r: Runway) -> bool { return r.surface == .Asphalt || r.surface == .Concrete }
for_large :: proc(r: Runway) -> bool { return runway_length(r) >= 2400 && r.width >= 44 && is_paved(r) } // where planes also land in fog

edge_candela :: proc(r: Runway) -> f64 { return 600 if for_jets(r) else 80 }

// Red before the place where you may land, yellow near the end, and white between those.
edge_colors :: proc(r: Runway, along: f64) -> (seen: [2]Light_Color) {
	length  := runway_length(r)
	caution := min(CAUTION_LENGTH, length / 2) if for_jets(r) else 0
	for &color, end in seen {
		from_start := along if end == 0 else length - along
		color = .Red if from_start < r.ends[end].displaced - 1 else .Yellow if length - from_start < caution else .White
	}
	return
}

// The last 900 m of the center line are red and white in turns, and the last 300 m only red.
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

// Green where you may land, and red at the end.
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
		// Further on, planes roll between them, so they are in the ground or next to it.
		place = displaced if end == 0 else length - displaced
		if for_large(r) {
			add(rows, end, .Flush, .Green, .None, place, -edge, edge, int(math.round(2 * edge / BETWEEN)) + 1, candela)
		} else {
			for side in ([2]f64{-1, 1}) { add(rows, end, .Edge, .Green, .None, place, side * edge, side * (edge + f64(group - 1) * BETWEEN), group, candela) }
		}
	}
}

// The center line, and 900 m of bars on both sides of it where planes touch the ground.
lights_center :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	OFFSET :: 0.6 // m, next to the painted line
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
Four lights next to the runway. The one closest to it is aimed the highest, so on the right path you see two white and two red.
`middle` is the place of the whole row, along and across.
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

// On the left of who lands, and as far from the start that large planes also come in high enough over it.
papi_place :: proc(r: Runway, end: int) -> [2]f64 {
	over  := 23.0 if for_large(r) else 15.0 if for_jets(r) else 12.0 // m
	along := r.ends[end].displaced + over / math.tan(math.to_radians(f64(3)))
	// At least 15 m from the runway, or 10 m from small ones.
	across := r.width / 2 + (15 if for_jets(r) else 10) + 13.5
	return {along, -across} if end == 0 else {runway_length(r) - along, across}
}

lights_standard :: proc(r: Runway, rows: ^[dynamic]Light_Row) {
	lights_edges(r, rows)
	lights_ends(r, rows)
	if for_large(r) {
		lights_center(r, rows)
		lights_touchdown(r, rows)
	}
	if is_paved(r) { for end in 0..<2 { lights_papi(end, papi_place(r, end), rows) } }
}

// Makes the last row longer if this continues it. `first` is where the rows start that it may belong to.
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
