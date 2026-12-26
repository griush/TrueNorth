package fsim

import "airports"
import "core:fmt"
import "core:math/linalg"
import "core:strings"
import "earth"
import "forge:debug_ui"
import mu "vendor:microui"

// Search by code or name, choose an airport, and then the end of a runway or a stand to start from.
airports_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, a: ^Airports) {
	ctx := &ui.ctx
	if mu.window(ctx, "Airports", {740, 20, 340, 380}, {.NO_CLOSE}) { airports_list(ctx, sim, a) }
}

@(private="file")
airports_list :: proc(ctx: ^mu.Context, sim: ^Simulation, a: ^Airports) {
	SHOWN :: 8
	@(static) typed: [64]u8
	@(static) typed_size: int
	@(static) chosen := -1
	@(static) results: [SHOWN]int
	@(static) result_count, total: int
	@(static) searched := false
	@(static) only_detailed := false

	mu.layout_row(ctx, {50, -1})
	mu.label(ctx, "Search")
	changed := .CHANGE in mu.textbox(ctx, typed[:], &typed_size)
	mu.layout_row(ctx, {-1})
	changed ||= .CHANGE in mu.checkbox(ctx, "Only with detail", &only_detailed)
	if changed || !searched {
		searched, chosen = true, -1
		result_count, total = airports_search(a, string(typed[:typed_size]), only_detailed, results[:])
	}

	if chosen < 0 {
		for i in results[:result_count] {
			mu.push_id(ctx, uintptr(i))
			if .SUBMIT in mu.button(ctx, airport_title(a.list[i])) { chosen = i }
			mu.pop_id(ctx)
		}
		if total > result_count { mu.label(ctx, fmt.tprintf("... and %d more", total - result_count)) }
		if total == 0 { mu.label(ctx, "None") }
		return
	}

	airport := a.list[chosen]
	mu.label(ctx, airport_title(airport))
	if !airport.detailed { mu.label(ctx, "No detailed terrain here, so no runway to see") }
	mu.label(ctx, "Start on runway")
	for r, i in airport.runways {
		mu.layout_row(ctx, {60, 60, -1})
		for end, e in r.ends {
			mu.push_id(ctx, uintptr(i * 2 + e))
			if .SUBMIT in mu.button(ctx, end.name if end.name != "" else "?") { simulation_teleport(sim, runway_place(airport, i, e)) }
			mu.pop_id(ctx)
		}
		mu.label(ctx, fmt.tprintf("%.0f x %.0f m, %v%s", airports.runway_length(r), r.width, r.surface, ", lit" if is_lit(r) else ""))
	}
	mu.layout_row(ctx, {-1})
	if len(airport.stands) > 0 {
		mu.label(ctx, fmt.tprintf("Start on stand (%d)", len(airport.stands)))
		COLUMNS :: 5
		rows := (len(airport.stands) + COLUMNS - 1) / COLUMNS
		mu.layout_row(ctx, {-1}, i32(min(rows * 26 + 10, 140)))
		mu.begin_panel(ctx, "Stands")
		mu.layout_row(ctx, {52, 52, 52, 52, 52})
		for s, i in airport.stands {
			mu.push_id(ctx, uintptr(0x1000 + i))
			if .SUBMIT in mu.button(ctx, s.name if s.name != "" else "-") { simulation_teleport(sim, stand_start(airport, i)) }
			mu.pop_id(ctx)
		}
		mu.end_panel(ctx)
		mu.layout_row(ctx, {-1})
	}
	// For the radios that planes will get.
	BEACON_DISTANCE :: 30_000 // m
	names := airports.BEACON_NAMES
	here  := earth.position(airport.location)
	for beacon in a.beacons {
		distance := linalg.distance(here, earth.position(beacon.location))
		if distance > BEACON_DISTANCE { continue }
		frequency := fmt.tprintf("%.2f MHz", beacon.frequency / 1e6) if beacon.frequency > 2e6 else fmt.tprintf("%.0f kHz", beacon.frequency / 1e3)
		mu.label(ctx, fmt.tprintf("%s %s  %s, %.1f km away", names[beacon.kind], beacon.code, frequency, distance / 1000))
	}
	if .SUBMIT in mu.button(ctx, "Back to the list") { chosen = -1 }
}

// A PAPI alone doesn't count, as it also helps by day.
@(private="file")
is_lit :: proc(r: airports.Runway) -> bool {
	for row in r.lights { if row.kind == .Edge { return true } }
	return false
}

// Our font has no accents.
@(private="file")
airport_title :: proc(airport: Airport_Entry) -> string {
	name := strings.to_upper(airport.search[:len(airport.code)], context.temp_allocator)
	return fmt.tprintf("%s %s%s", name, airports.plain(airport.name, context.temp_allocator), "" if airport.detailed else " (no detail)")
}

// Every word must be in the code or the name. An exact code comes first, and then those with detailed terrain.
@(private="file")
airports_search :: proc(a: ^Airports, text: string, only_detailed: bool, results: []int) -> (count, total: int) {
	simple := airports.simplify(strings.trim_space(text), context.temp_allocator)
	words  := strings.fields(simple, context.temp_allocator)
	for round in 0..<2 {
		search: for entry, i in a.list {
			if only_detailed && !entry.detailed { continue }
			exact := len(entry.code) == len(simple) && strings.has_prefix(entry.search, simple) && simple != ""
			if exact != (round == 0) { continue }
			for word in words { if !strings.contains(entry.search, word) { continue search } }
			total += 1
			if count < len(results) {
				results[count] = i
				count += 1
			}
		}
	}
	return
}
