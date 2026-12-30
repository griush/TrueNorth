package truenorth

import "astronomy"
import "core:math"
import "core:math/linalg"
import "earth"
import "flight"
import "forge:debug_draw"
import "forge:debug_ui"
import "weather"
import mu "vendor:microui"

/*
Adapter between package weather and the Earth-fixed world with its terrain.

The weather uses planar coordinates, east and north in meters. As any global projection is distorted, positions are integrated from relative motion,
which is locally exact and has an arbitrary origin.
*/
Air_Map :: struct {
	position: [3]f64, // world space, usually of the aircraft
	place:    [2]f64, // m, the same point in planar coordinates
}

air_map_move :: proc(m: ^Air_Map, position: [3]f64) {
	m.place    = air_map_place(m^, earth.axes(m.position), position)
	m.position = position
}

air_map_place :: proc(m: Air_Map, axes: earth.Axes, position: [3]f64) -> [2]f64 {
	moved := position - m.position
	return m.place + {linalg.dot(moved, axes.east), linalg.dot(moved, axes.north)}
}

// Inverse mapping, at this height MSL.
air_map_position :: proc(m: Air_Map, axes: earth.Axes, place: [2]f64, height: f64) -> [3]f64 {
	from := place - m.place
	flat := m.position + axes.east * from.x + axes.north * from.y
	return flat + axes.up * (height - earth.height(flat))
}

// Local boundary conditions for the air model. Without `ground`, terrain influence is disabled.
surroundings_at :: proc(sim: ^Simulation, ground: ^Ground, position: [3]f64) -> (s: weather.Surroundings) {
	axes     := earth.axes(position)
	location := earth.location(position)
	place    := air_map_place(sim.air_map, earth.axes(sim.air_map.position), position)
	s.height   = location.height
	s.place    = {place.x, place.y, s.height}
	s.southern = location.latitude < 0
	s.sun      = linalg.dot(linalg.normalize(astronomy.sun_position(sim.time) - position), axes.up)
	s.above    = 2 if sim.start.on_ground else s.height
	if ground == nil { return }

	s.above = max(s.height - ground_height(ground, position), 0)
	wind := weather.wind_at(sim.weather, s.above, s.southern)
	along := axes.north
	if linalg.length(wind) > 0.01 { along = linalg.normalize(axes.east * wind.x + axes.north * wind.y) }
	land: [weather.FLOW_SAMPLES]f64
	for distance, i in weather.flow_distances(s.above) {
		land[i] = max(terrain_height(ground, position + along * distance), 0)
		if land[i] > 0.5 { s.land += 1.0 / weather.FLOW_SAMPLES }
	}
	s.flow = weather.flow_over(land, s.above)
	return
}

// From the local ENU frame to world axes.
air_to_world :: proc(air: weather.Air, axes: earth.Axes) -> flight.Air {
	m := matrix[3, 3]f64{
		axes.east.x, axes.north.x, axes.up.x,
		axes.east.y, axes.north.y, axes.up.y,
		axes.east.z, axes.north.z, axes.up.z,
	}
	return {velocity = m * air.velocity, change = m * air.change * linalg.transpose(m), density = air.density}
}

// ---- Visualization

Weather_View :: struct {
	arrows:   bool,
	thermals: bool,
	spacing:  f64, // m, vector spacing
	points:   [VIEW_POINTS]Weather_Point,
	next:     int, // next point to update
}

@(private="file") VIEW_SIDE   :: 11 // vectors per side
@(private="file") VIEW_LAYERS :: 3
@(private="file") VIEW_POINTS :: VIEW_SIDE * VIEW_SIDE * VIEW_LAYERS

// Terrain height queries are expensive, so they are cached per grid point.
Weather_Point :: struct {
	at:           [3]int, // grid coordinates
	known:        bool,
	surroundings: weather.Surroundings,
}

UP_COLOR   :: [3]f32{1, 0.35, 0.03}
DOWN_COLOR :: [3]f32{0.1, 0.45, 1}

/*
Wind vectors on a world-aligned grid around the aircraft. Orange is updraft, and blue is downdraft. Rings mark thermals.
*/
draw_weather :: proc(lines: ^debug_draw.State, view: ^Weather_View, sim: ^Simulation, ground: ^Ground, plane: flight.State) {
	if !view.arrows && !view.thermals { return }
	axes := earth.axes(sim.air_map.position)
	here := surroundings_at(sim, ground, plane.position)

	if view.arrows {
		UPDATES :: VIEW_POINTS / 8 // per frame
		view.next = (view.next + UPDATES) % VIEW_POINTS
		step   := [3]f64{view.spacing, view.spacing, view.spacing / 2}
		middle := here.place / step
		longest := max(sim.weather.wind * 2, 6) // m/s, scaled to avoid overlap
		half := VIEW_SIDE / 2
		for i in 0..<VIEW_POINTS {
			offset := [3]int{i % VIEW_SIDE - half, i / VIEW_SIDE % VIEW_SIDE - half, i / (VIEW_SIDE * VIEW_SIDE) - VIEW_LAYERS / 2}
			at     := offset + {int(math.round(middle.x)), int(math.round(middle.y)), int(math.round(middle.z))}
			place  := [3]f64{f64(at.x), f64(at.y), f64(at.z)} * step
			position := air_map_position(sim.air_map, axes, place.xy, place.z)

			// Toroidal addressing, so that slots are stable when the grid moves.
			slot := math.floor_mod(at.x, VIEW_SIDE) + VIEW_SIDE * (math.floor_mod(at.y, VIEW_SIDE) + VIEW_SIDE * math.floor_mod(at.z, VIEW_LAYERS))
			point := &view.points[slot]
			turn  := (slot - view.next + VIEW_POINTS) % VIEW_POINTS < UPDATES
			if turn || !point.known || point.at != at {
				point^ = {at = at, known = true, surroundings = surroundings_at(sim, ground, position)}
			}
			if point.surroundings.above < 1 { continue } // below terrain
			air    := weather.air_at(sim.weather, point.surroundings)
			vector := air_to_world(air, axes).velocity * view.spacing * 0.8 / longest
			debug_draw.arrow(lines, position, vector, up_color(air.velocity.z), 2)
		}
	}

	if view.thermals {
		AROUND :: 3 // cells
		RINGS  :: 8
		ground_level := here.height - here.above
		square := weather.thermal_square(sim.weather, here.place.xy)
		for y in -AROUND..=AROUND {
			for x in -AROUND..=AROUND {
				s := here
				top, _  := weather.thermal_layer(sim.weather, s)
				before: [3]f64
				for ring in 0..<RINGS {
					s.above = top * (0.04 + 0.85 * f64(ring) / (RINGS - 1))
					t := weather.thermal_in(sim.weather, s, square + {x, y})
					if t.speed < 0.2 { continue }
					center := air_map_position(sim.air_map, axes, t.center, ground_level + s.above)
					color  := up_color(t.speed)
					debug_draw.circle(lines, center, axes.east * t.radius, axes.north * t.radius, color)
					if before != {} { debug_draw.line(lines, before, center, color, 1) }
					before = center
				}
			}
		}
	}
}

@(private="file")
up_color :: proc(up: f64) -> [3]f32 {
	return linalg.lerp([3]f32{0.8, 0.8, 0.8}, UP_COLOR if up > 0 else DOWN_COLOR, f32(clamp(abs(up) / 2, 0, 1)))
}

@(rodata)
CLOUD_NAMES := [weather.Cloud_Kind]string{.Cumulus = "Cumulus", .Stratocumulus = "Stratocumulus", .Stratus = "Stratus"}

// Weather section of the world panel.
weather_sections :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, view: ^Weather_View) {
	ctx := &ui.ctx
	w   := &sim.weather
	before := w^
	// Any change of a slider switches to manual weather.
	defer if w^ != before { sim.weather_by_hand = true }
	if .ACTIVE in mu.header(ctx, "Weather", {.EXPANDED}) {
		from_planet := !sim.weather_by_hand
		if .CHANGE in mu.checkbox(ctx, "Global weather", &from_planet) { sim.weather_by_hand = !from_planet }
		debug_ui.slider(ui, "Wind",        &w.wind,        0,   30,  "%.1f m/s")
		debug_ui.slider(ui, "Wind direction", &w.wind_from, 0,   360, "%.0f deg")
		debug_ui.value(ui, "Wave height (Hs)", "%.1f m", sea_wave_height(sea_state(w^)))
		debug_ui.slider(ui, "Turbulence",  &w.gusts,       0,   3,   "%.2f x")
		debug_ui.slider(ui, "Orographic lift", &w.hills,   0,   2,   "%.2f x")
		debug_ui.slider(ui, "Thermals",    &w.thermals,    0,   3,   "%.2f x")
		if .CHANGE in debug_ui.slider(ui, "Temperature", &w.temperature, -40, 50, "%.0f C") {
			sim.snow_warmer = w.temperature - simulation_planet_temperature(sim)
		}
		debug_ui.slider(ui, "Pressure",    &w.pressure,    930, 1060, "%.0f hPa", 0.01)
		at   := earth.location(sim.current.position)
		line := weather.snow_line(&sim.snow, weather.direction(at.latitude, at.longitude)) + sim.snow_warmer / weather.LAPSE
		debug_ui.value(ui, "Snow line", "%.0f m", max(line, 0))
		mu.layout_row(ctx, {165, -1})
		normal := .SUBMIT in mu.button(ctx, "Reset")
		calm   := .SUBMIT in mu.button(ctx, "Calm, clear sky")
		if normal || calm {
			w^ = weather.NORMAL if normal else weather.CALM
			w.drift, w.age = before.drift, before.age
			sim.snow_warmer = 0
		}
		mu.layout_row(ctx, {-1})
	}
	if .ACTIVE in mu.header(ctx, "Clouds", {.EXPANDED}) {
		c := &w.clouds
		debug_ui.dropdown(ui, "Kind", &c.kind, CLOUD_NAMES)
		debug_ui.slider(ui, "Cover",      &c.cover,      0,   1,      "%.2f")
		debug_ui.slider(ui, "Cloud base", &c.base,       100, 5000,   "%.0f m")
		debug_ui.slider(ui, "Thickness",  &c.thickness,  100, 3000,   "%.0f m")
		debug_ui.slider(ui, "Cirrus",     &c.high,       0,   1,      "%.2f")
		debug_ui.slider(ui, "Visibility", &w.visibility, 2,   220,    "%.0f km", 0.001)
		mu.layout_row(ctx, {-1})
	}
	if .ACTIVE in mu.header(ctx, "Local atmosphere") {
		s   := surroundings_at(sim, ground, sim.current.position)
		air := weather.air_at(w^, s)
		level := air.velocity
		level.z = 0
		speed := linalg.length(level)
		from  := math.mod(math.to_degrees(math.atan2(-level.x, -level.y)) + 360, 360)
		debug_ui.value(ui, "Wind",         "%.1f m/s (%.0f kt)", speed, speed * KNOTS)
		debug_ui.value(ui, "    From",     "%.0f deg", from)
		debug_ui.value(ui, "Vertical wind", "%+.1f m/s", air.velocity.z)
		debug_ui.value(ui, "    Orographic", "%+.1f m/s", air.hills.z)
		debug_ui.value(ui, "    Thermal",  "%+.1f m/s", air.thermal)
		debug_ui.value(ui, "    Gust",     "%+.1f m/s", air.gust.z)
		debug_ui.value(ui, "Temperature",  "%.1f C", air.temperature - 273.15)
		debug_ui.value(ui, "Pressure",     "%.0f hPa", air.pressure / 100)
		thin := weather.density_height(air.density)
		debug_ui.value(ui, "Density altitude", "%.0f m (%.0f ft)", thin, thin * FEET)
	}
	if .ACTIVE in mu.header(ctx, "Visualization", {.EXPANDED}) {
		mu.checkbox(ctx, "Wind vectors", &view.arrows)
		mu.checkbox(ctx, "Thermals", &view.thermals)
		if .CHANGE in debug_ui.slider(ui, "Spacing", &view.spacing, 10, 1000, "%.0f m") { view.points = {} }
	}
}
