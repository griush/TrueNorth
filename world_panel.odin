package fsim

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

	if mu.window(ctx, "World", {380, 20, 340, 500}, {.NO_CLOSE}) {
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

// Valid until the end of the frame.
time_text :: proc(sim: Simulation) -> string {
	seconds := i64(sim.time)
	date, _ := datetime.ordinal_to_date(datetime.unsafe_date_to_ordinal({1970, 1, 1}) + seconds / SECONDS_PER_DAY)
	of_day  := seconds % SECONDS_PER_DAY
	return fmt.tprintf("%d-%02d-%02d %02d:%02d", date.year, date.month, date.day, of_day / 3600, of_day / 60 % 60)
}
