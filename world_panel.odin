package fsim

import "astronomy"
import "core:math"
import "core:strings"
import "earth"
import "flight"
import "forge:debug_ui"
import "terrain"
import mu "vendor:microui"

// The time, the weather, and where on Earth we are. Drag a slider, or shift + click to type.
world_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Weather_View, road_view: ^Road_View, building_view: ^Building_View, clock: ^Clock) {
	ctx := &ui.ctx

	// Where the sliders point to. It must survive until the next frame.
	@(static) target := BARCELONA

	if mu.window(ctx, "World", {380, 20, 350, 740}, {.NO_CLOSE}) {
		mu.layout_row(ctx, {-1})
		here := earth.location(sim.current.position)

		if .ACTIVE in mu.header(ctx, "Time", {.EXPANDED}) {
			longitude := math.to_degrees(here.longitude)
			clock_move(clock, math.to_degrees(here.latitude), longitude)
			offset := clock_offset(clock^, longitude, sim.time)
			debug_ui.value(ui, "Time (UTC)", "%s", time_text(sim.time))
			debug_ui.value(ui, "Local time", "%s", time_text(sim.time + astronomy.Time(offset)))
			debug_ui.value(ui, "Time zone",  "UTC%+.4g %s", offset / 3600, clock.name if clock.rules != nil else "")

			days := f64(sim.time) / SECONDS_PER_DAY
			hour := (days - math.floor(days)) * 24 // also right before 1970, when time is negative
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

			// The planet's own weather and snow go along with it, but the plane, the wind and the waves don't.
			debug_ui.slider(ui, "Time speed", &sim.time_speed, 0, 1000, "%.0f x")
			mu.layout_row(ctx, {60, 60, 60, 60, -1})
			if .SUBMIT in mu.button(ctx, "Stop")   { sim.time_speed = 0 }
			if .SUBMIT in mu.button(ctx, "1 x")    { sim.time_speed = 1 }
			if .SUBMIT in mu.button(ctx, "10 x")   { sim.time_speed = 10 }
			if .SUBMIT in mu.button(ctx, "100 x")  { sim.time_speed = 100 }
			if .SUBMIT in mu.button(ctx, "1000 x") { sim.time_speed = 1000 }

			// A local date and time to go to. It must survive until the next frame.
			@(static) date: struct{day, month, year, hour, minute: f32}
			if date.year == 0 {
				year, month, day, hour, minute := date_at(sim.time + astronomy.Time(offset))
				date = {f32(day), f32(month), f32(year), f32(hour), f32(minute)}
			}
			mu.layout_row(ctx, {debug_ui.NAME_WIDTH, 50, 50, -1})
			mu.label(ctx, "Day, month, year")
			mu.slider(ctx, &date.day,   1,    31,   1, "%.0f")
			mu.slider(ctx, &date.month, 1,    12,   1, "%.0f")
			mu.slider(ctx, &date.year,  1900, 2100, 1, "%.0f")
			mu.layout_row(ctx, {debug_ui.NAME_WIDTH, 50, 50, -1})
			mu.label(ctx, "Local hour, min")
			mu.slider(ctx, &date.hour,   0, 23, 1, "%.0f")
			mu.slider(ctx, &date.minute, 0, 59, 1, "%.0f")
			if .SUBMIT in mu.button(ctx, "Go to this time") {
				sim.time = clock_moment(clock^, longitude, int(date.year), int(date.month), int(date.day), int(date.hour), int(date.minute))
			}
			mu.layout_row(ctx, {-1})
		}

		weather_sections(ui, sim, ground, view)

		if .ACTIVE in mu.header(ctx, "Teleport", {.EXPANDED}) {
			debug_ui.value(ui, "Now at", "%.4f, %.4f", math.to_degrees(here.latitude), math.to_degrees(here.longitude))
			debug_ui.slider(ui, "Latitude",  &target.latitude,  -90,  90,     "%.4f")
			debug_ui.slider(ui, "Longitude", &target.longitude, -180, 180,    "%.4f")
			debug_ui.slider(ui, "Height",    &target.height,    100,  20_000, "%.0f m")
			debug_ui.slider(ui, "Heading",   &target.heading,   0,    360,    "%.0f deg")
			if .SUBMIT in mu.button(ctx, "On the ground below") {
				sim.start.name, sim.start.on_ground = "", true
				sim.start.latitude, sim.start.longitude = math.to_degrees(here.latitude), math.to_degrees(here.longitude)
				sim.start.heading = math.to_degrees(earth.heading(earth.axes(sim.current.position), flight.nose(sim.current)))
				simulation_teleport(sim, sim.start)
			}
			if .SUBMIT in mu.button(ctx, "Go") {
				target.on_ground = false
				simulation_teleport(sim, target)
			}
		}

		if .ACTIVE in mu.header(ctx, "Terrain") {
			debug_ui.value(ui, "Tiles", "%s", ground_status(ground))
			mu.checkbox(ctx, "Road center lines", &road_view.lines)
			mu.checkbox(ctx, "Road arcs and junctions", &road_view.points)
			mu.checkbox(ctx, "Building outlines", &building_view.show)
			if building_view.show { mu.text(ctx, "Height: green measured, blue from floors, red a guess") }
			regions: for region, i in ground.regions {
				for other in ground.regions[:i] { if other.notice == region.notice { continue regions } }
				// The licence of the data requires showing this. Our font has no © or ö.
				notice, _ := strings.replace_all(region.notice, "©", "(c)", context.temp_allocator)
				mu.text(ctx, notice)
			}
			colors_notice, _ := strings.replace_all(terrain.WORLD_COLORS_NOTICE, "ö", "o", context.temp_allocator)
			mu.text(ctx, colors_notice)
			lights_notice, _ := strings.replace_all(terrain.WORLD_LIGHTS_NOTICE, "á", "a", context.temp_allocator)
			mu.text(ctx, lights_notice)
		}
	}
}
