package fsim

import "airports"
import "astronomy"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:time/datetime"
import "earth"
import "forge:debug_ui"
import "terrain"
import mu "vendor:microui"

// Goes anywhere on Earth, at any time. Drag a slider, or shift + click to type.
world_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground) {
	ctx := &ui.ctx

	// Where the sliders point to. It must survive until the next frame.
	@(static) target := BARCELONA

	if mu.window(ctx, "World", {380, 20, 340, 620}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		here := earth.location(sim.current.position)

		if .ACTIVE in mu.header(ctx, "Time", {.EXPANDED}) {
			debug_ui.value(ui, "Time (UTC)", "%s", time_text(sim^))

			hour := math.mod(f64(sim.time), SECONDS_PER_DAY) / 3600
			before := hour
			if .CHANGE in debug_ui.slider(ui, "Hour (UTC)", &hour, 0, 23.99, "%.2f") {
				sim.time += astronomy.Time((hour - before) * 3600)
			}

			mu.layout_row(ctx, {76, 76, 76, -1})
			if .SUBMIT in mu.button(ctx, "-30 days") { sim.time -= 30 * SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "-1 day")   { sim.time -= SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "+1 day")   { sim.time += SECONDS_PER_DAY }
			if .SUBMIT in mu.button(ctx, "+30 days") { sim.time += 30 * SECONDS_PER_DAY }
			mu.layout_row(ctx, {157, -1})
			if .SUBMIT in mu.button(ctx, "Now")        { sim.time = real_time() }
			if .SUBMIT in mu.button(ctx, "Noon today") { sim.time = noon_today(sim.start) }
			mu.layout_row(ctx, {-1})
		}

		if .ACTIVE in mu.header(ctx, "Airports", {.EXPANDED}) { airports_section(ctx, sim, &ground.airports) }

		if .ACTIVE in mu.header(ctx, "Places", {.EXPANDED}) {
			for place in PLACES {
				if .SUBMIT in mu.button(ctx, place.name) {
					target = place
					simulation_teleport(sim, place)
				}
			}
		}

		if .ACTIVE in mu.header(ctx, "Anywhere", {.EXPANDED}) {
			debug_ui.value(ui, "Now at", "%.4f, %.4f", math.to_degrees(here.latitude), math.to_degrees(here.longitude))
			debug_ui.slider(ui, "Latitude",  &target.latitude,  -90,  90,     "%.4f")
			debug_ui.slider(ui, "Longitude", &target.longitude, -180, 180,    "%.4f")
			debug_ui.slider(ui, "Height",    &target.height,    100,  20_000, "%.0f m")
			debug_ui.slider(ui, "Heading",   &target.heading,   0,    360,    "%.0f deg")
			if .SUBMIT in mu.button(ctx, "On the ground below") {
				sim.start.name, sim.start.on_ground = "", true
				sim.start.latitude, sim.start.longitude = math.to_degrees(here.latitude), math.to_degrees(here.longitude)
				nose := linalg.quaternion256_mul_vector3(sim.current.orientation, [3]f64{0, 1, 0})
				axes := earth.axes(sim.current.position)
				sim.start.heading = math.to_degrees(math.atan2(linalg.dot(nose, axes.east), linalg.dot(nose, axes.north)))
				simulation_teleport(sim, sim.start)
			}
			if .SUBMIT in mu.button(ctx, "Go") {
				target.on_ground = false
				simulation_teleport(sim, target)
			}
		}

		if .ACTIVE in mu.header(ctx, "Terrain") {
			debug_ui.value(ui, "Tiles", "%s", ground_status(ground))
			regions: for region, i in ground.regions {
				for other in ground.regions[:i] { if other.notice == region.notice { continue regions } }
				// The licence of the data requires showing this. Our font has no © or ö.
				notice, _ := strings.replace_all(region.notice, "©", "(c)", context.temp_allocator)
				mu.text(ctx, notice)
			}
			colors_notice, _ := strings.replace_all(terrain.WORLD_COLORS_NOTICE, "ö", "o", context.temp_allocator)
			mu.text(ctx, colors_notice)
		}
	}
}

// Search by code or name, choose an airport, and then the end of a runway to start from.
@(private="file")
airports_section :: proc(ctx: ^mu.Context, sim: ^Simulation, a: ^Airports) {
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
		mu.label(ctx, fmt.tprintf("%.0f x %.0f m, %v", airports.runway_length(r), r.width, r.surface))
	}
	mu.layout_row(ctx, {-1})
	if .SUBMIT in mu.button(ctx, "Back to the list") { chosen = -1 }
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

// Valid until the end of the frame.
time_text :: proc(sim: Simulation) -> string {
	seconds := i64(sim.time)
	date, _ := datetime.ordinal_to_date(datetime.unsafe_date_to_ordinal({1970, 1, 1}) + seconds / SECONDS_PER_DAY)
	of_day  := seconds % SECONDS_PER_DAY
	return fmt.tprintf("%d-%02d-%02d %02d:%02d", date.year, date.month, date.day, of_day / 3600, of_day / 60 % 60)
}
