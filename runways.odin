package truenorth

import "airports"
import "core:log"
import "core:math"
import "core:math/linalg"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "earth"
import "forge:gpu"
import "terrain"
import "weather"

/*
Global airport list, for start positions. Airports inside detailed terrain also have runways with geometry and collision, stored by the
generator in the region files together with matching terrain.

Runways are separate meshes, as the terrain sample spacing of 20 m is insufficient. Markings are procedural, see shaders/runway.slang.
*/
Airports :: struct {
	device:          ^gpu.Device,
	pipeline:        gpu.Pipeline,
	lights_pipeline: gpu.Pipeline,
	list:            []Airport_Entry,
	runways:         []Detailed_Runway,              // sorted by ascending length
	points:          gpu.Buffer,                     // Runway_Point, for all runways
	lights:          gpu.Buffer,                     // Runway_Light, for all runways
	beacons:         [dynamic]airports.Beacon,
	texts:           [dynamic]string,                // backing storage of the strings in `list`
	parsed:          [dynamic][]airports.Airport,
	pavements:       [dynamic]Pavement,              // read by loader threads, so immutable
	version:         int,                            // incremented when `list` changes, to invalidate indices into it
	maps:            gpu.Buffer,                     // Road_Tile, for runways with adjacent pavement
}

Airport_Entry :: struct {
	using airport: airports.Airport,
	search:        string, // normalized code and name
	detailed:      bool,   // has runway geometry
}

Detailed_Runway :: struct {
	runway:         airports.Runway,
	shape:          airports.Shape,
	center:         [3]f64,
	up:             [3]f64,
	first, count:   int, // points
	first_light, light_count: int,
	pavement:       int, // index of the airport pavement, or -1
	pavement_map:   int, // index into Airports.maps, or -1
}

// Must match shaders/runway.slang.
Runway_Point :: struct {
	position: [3]f32, // centerline, relative to the runway center
	along:    f32,    // m from end 0
}

// Must match shaders/runway_lights.slang, with airports.Light_Kind and Light_Color.
Runway_Light :: struct {
	position: [3]f32, // relative to the runway center
	kind:     u32,    // Light_Kind: 8 bits, and two colors of 8 bits each
	candela:  f32,
	angle:    f32,    // radians, elevation of the PAPI transition
}

Runway_Light_Constants :: struct {
	frame:  gpu.Address,
	lights: gpu.Address,
	center: [3]f32, // camera-relative
	along:  [3]f32,
	up:     [3]f32,
}

Runway_Constants :: struct {
	frame:      gpu.Address,
	points:     gpu.Address,
	center:     [3]f32, // camera-relative
	across:     [3]f32,
	up:         [3]f32,
	half_width: f32,
	length:     f32,
	displaced:  [2]f32,
	names:      [2]u32, // designators: up to 3 characters each, 8 bits per character
	surface:    u32,
	layer:      Runway_Layer,
	// Only for .Crossing: the other runway in longitudinal and lateral coordinates of this one, in meters.
	other_start:     [2]f32,
	other_direction: [2]f32,
	other_size:      [2]f32, // length, and half width
	pavement:        gpu.Address, // Road_Tile of the adjacent pavement, or 0
}

// Render passes, each over all runways.
Runway_Layer :: enum u32 {
	Slopes,   // grass shoulders
	Surface,
	Crossing, // redraw at intersections with shorter runways, without edge markings
}

RUNWAY_DISTANCE :: 40_000 // m. Beyond this, the terrain LOD is too coarse to match.

// Call after `ground_create`, as both use the same files.
airports_create :: proc(a: ^Airports, ground: ^Ground) -> gpu.Error {
	a.device   = ground.device
	a.pipeline = gpu.pipeline_create(a.device, {
		shader        = #load("build/shaders/runway.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
	}) or_return

	a.lights_pipeline = gpu.pipeline_create(a.device, {
		shader        = #load("build/shaders/runway_lights.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		blend         = .Add,
	}) or_return
	return airports_open(a, ground)
}

// Reads the runways of the open region files.
airports_open :: proc(a: ^Airports, ground: ^Ground) -> gpu.Error {
	a.version += 1
	list: [dynamic]Airport_Entry
	runways: [dynamic]Detailed_Runway
	by_code: map[string]int
	defer delete(by_code)
	near_edge := make([dynamic]string, context.temp_allocator)
	for region in ground.regions[1:] {
		for tile, parts in region.tiles {
			if parts[.Airports].size == 0 { continue }
			text, err := terrain.region_read_airports(region, tile)
			if err != nil {
				log.errorf("Cannot load airports: %v", err)
				continue
			}
			append(&a.texts, text)
			parsed := airports.parse(text)
			append(&a.parsed, parsed)
			beacons: for beacon in airports.parse_beacons(text, context.temp_allocator) {
				for known in a.beacons { if known.code == beacon.code && known.frequency == beacon.frequency { continue beacons } }
				append(&a.beacons, beacon)
			}
			for airport in parsed {
				// Regions are blended into the global terrain near their edge, so runways don't match there.
				if ground_edge_distance(ground, airport.location) < terrain.BLEND_DISTANCE {
					name := airport.code if airport.code != "" else airport.name
					if !slice.contains(near_edge[:], name) { append(&near_edge, name) } // regions can overlap
					continue
				}
				if airport.code != "" && airport.code in by_code { continue } // regions can overlap
				if airport.code != "" { by_code[airport.code] = len(list) }
				append(&list, airport_entry(airport, true))
				pavement := -1
				if len(airport.taxiways) + len(airport.aprons) > 0 || airport_is_lit(airport) {
					pavement = len(a.pavements)
					append(&a.pavements, pavement_make(airport))
				}
				for r in airport.runways {
					if len(r.heights) < 2 { continue }
					runway := detailed_runway(r)
					runway.pavement = pavement
					append(&runways, runway)
				}
			}
		}
	}
	detailed := len(list)
	if len(near_edge) > 0 {
		log.warnf(
			"Runways omitted, less than %d km from the edge of the detailed terrain: %s",
			terrain.BLEND_DISTANCE / 1000, strings.join(near_edge[:], ", ", context.temp_allocator),
		)
	}

	// Global list, generated by `truenorth terrain airports`.
	world_text, _ := asset_read("earth/airports.txt", "only airports in detailed terrain are listed")
	append(&a.texts, string(world_text))
	parsed := airports.parse(string(world_text))
	append(&a.parsed, parsed)
	world: for airport in parsed {
		if airport.code in by_code { continue }
		for known in list[:detailed] { // duplicates with a different code
			if abs(known.location.latitude - airport.location.latitude) < 0.001 &&
			   linalg.distance(earth.position(known.location), earth.position(airport.location)) < 1500 { continue world }
		}
		append(&list, airport_entry(airport, false))
	}
	a.list = list[:]
	log.infof("Airports: %d, %d with detailed runways", len(a.list), detailed)

	// At intersections the longest runway takes precedence, so it is drawn last.
	slice.sort_by(runways[:], proc(a, b: Detailed_Runway) -> bool { return a.shape.length < b.shape.length })
	a.runways = runways[:]

	points: [dynamic]Runway_Point
	defer delete(points)
	lights: [dynamic]Runway_Light
	defer delete(lights)
	for &r in a.runways {
		s := r.shape
		r.first = len(points)
		add :: proc(points: ^[dynamic]Runway_Point, r: Detailed_Runway, along, lower: f64) {
			place := airports.from_runway(r.shape, {along, 0})
			place.height = airports.height_along(r.shape, along) - lower
			append(points, Runway_Point{vec3_f32(earth.position(place) - r.center), f32(along)})
		}
		add(&points, r, -airports.SLOPE_WIDTH, airports.SLOPE_DROP)
		for i in 0..<len(s.heights) { add(&points, r, f64(i) / f64(len(s.heights) - 1) * s.length, 0) }
		add(&points, r, s.length + airports.SLOPE_WIDTH, airports.SLOPE_DROP)
		r.count = len(points) - r.first

		r.first_light = len(lights)
		for row in r.runway.lights {
			if row.kind == .Approach || row.kind == .Flash { continue } // placed on the terrain instead, see airport_lights.odin
			for i in 0..<row.count {
				HEIGHTS :: [airports.Light_Kind]f64{.Edge = 0.35, .Flush = 0.05, .Papi = 0.6, .Approach = 0, .Flash = 0} // m
				heights := HEIGHTS
				at      := airports.light_at(row, i)
				place   := airports.from_runway(s, at)
				place.height = airports.height_along(s, at.x) + heights[row.kind]
				append(&lights, Runway_Light{
					position = vec3_f32(earth.position(place) - r.center),
					kind     = u32(row.kind) | u32(row.seen[0]) << 8 | u32(row.seen[1]) << 16,
					candela  = f32(row.candela),
					angle    = f32(math.to_radians(row.angle)),
				})
			}
		}
		r.light_count = len(lights) - r.first_light
	}
	maps: [dynamic]u8
	defer delete(maps)
	for &r in a.runways {
		r.pavement_map = -1
		if r.pavement < 0 { continue }
		bytes := pavement_for_runway(a.pavements[r.pavement], r.shape)
		if bytes == nil { continue }
		r.pavement_map = len(maps)
		append(&maps, ..bytes)
		delete(bytes)
	}
	if len(maps) > 0 {
		// They contain GPU addresses, so the buffer is allocated before its contents are built.
		a.maps = gpu.buffer_create(a.device, len(maps)) or_return
		for r in a.runways {
			if r.pavement_map >= 0 { road_tile_place(maps[r.pavement_map:], gpu.buffer_address(a.device, a.maps) + gpu.Address(r.pavement_map)) }
		}
		copy(gpu.buffer_bytes(a.device, a.maps), maps[:])
	}
	if len(lights) > 0 { a.lights = gpu.buffer_create_from(a.device, lights[:]) or_return }
	if len(points) > 0 {
		a.points = gpu.buffer_create_from(a.device, points[:]) or_return
	}
	return nil
}

airports_destroy :: proc(a: ^Airports) {
	for entry in a.list { delete(entry.search) }
	for p in a.pavements { pavement_destroy(p) }
	delete(a.pavements)
	for parsed in a.parsed { airports.destroy(parsed) }
	for text in a.texts { delete(text) }
	delete(a.parsed)
	delete(a.texts)
	delete(a.list)
	delete(a.runways)
	delete(a.beacons)
}

// Releases everything loaded from files. The GPU must be idle.
airports_close :: proc(a: ^Airports) {
	for buffer in ([]gpu.Buffer{a.points, a.lights, a.maps}) { if buffer != {} { gpu.buffer_destroy(a.device, buffer) } }
	airports_destroy(a)
	a^ = {device = a.device, pipeline = a.pipeline, lights_pipeline = a.lights_pipeline, version = a.version}
}

@(private="file")
airport_entry :: proc(airport: airports.Airport, detailed: bool) -> Airport_Entry {
	both := strings.concatenate({airport.code, " ", airport.name}, context.temp_allocator)
	return {airport, airports.simplify(both), detailed}
}

@(private="file")
detailed_runway :: proc(r: airports.Runway) -> (d: Detailed_Runway) {
	d.runway = r
	d.shape  = airports.shape_make(r)
	middle  := airports.from_runway(d.shape, {d.shape.length / 2, 0})
	middle.height = airports.height_along(d.shape, d.shape.length / 2)
	d.center = earth.position(middle)
	d.up     = earth.axes(d.center).up
	return
}

// Height of the runway or its graded shoulder at this position.
runway_height :: proc(a: ^Airports, position: [3]f64) -> (height: f64, on_it: bool, ok: bool) {
	for r in a.runways {
		from := position - r.center
		from -= r.up * linalg.dot(from, r.up) // project to the horizontal plane
		far  := r.shape.length / 2 + r.shape.half_width + airports.SLOPE_WIDTH
		if linalg.dot(from, from) > far * far { continue }
		h, outside := airports.surface_height(r.shape, position) or_continue
		if !ok || h > height { height = h }
		on_it ||= outside == 0
		ok = true
	}
	return
}

// Lined up at the runway threshold.
runway_place :: proc(airport: Airport_Entry, runway, end: int) -> Place {
	NOSE :: 8 // m, from the runway end to the aircraft origin
	r     := airport.runways[runway]
	shape := airports.shape_make(r)
	where_ := airports.from_runway(shape, {f64(NOSE) if end == 0 else shape.length - NOSE, 0})
	return {
		name      = airport.name,
		latitude  = math.to_degrees(where_.latitude),
		longitude = math.to_degrees(where_.longitude),
		heading   = math.to_degrees(airports.heading(r, end)),
		on_ground = true,
	}
}

// Parked, with the nose wheel at the stop position.
stand_start :: proc(airport: Airport_Entry, stand: int) -> Place {
	NOSE :: 1.6 // m, from the nose wheel to the aircraft origin
	at, heading := airports.stand_place(airport.stands[stand])
	center  := earth.position(at)
	axes    := earth.axes(center)
	where_  := earth.location(center - (axes.east * math.sin(heading) + axes.north * math.cos(heading)) * NOSE)
	return {
		name      = airport.name,
		latitude  = math.to_degrees(where_.latitude),
		longitude = math.to_degrees(where_.longitude),
		heading   = math.to_degrees(heading),
		on_ground = true,
	}
}

// Select the runway end with the most headwind.
@(private="file")
runway_into_wind :: proc(airport: Airport_Entry, runway: int) -> Place {
	place  := runway_place(airport, runway, 0)
	planet := weather.planet_make(f64(noon_today(place)))
	w: weather.Weather
	at := earth.location_degrees(place.latitude, place.longitude, 0)
	weather.conditions_apply(&w, weather.conditions_at(&planet, weather.direction(at.latitude, at.longitude)), at.latitude < 0)
	return place if math.cos(math.to_radians(w.wind_from - place.heading)) > 0 else runway_place(airport, runway, 1)
}

// A random detailed runway of sufficient length for a light aircraft. Not `ok` if there is none.
runway_random :: proc(a: ^Airports) -> (place: Place, ok: bool) {
	MIN_LENGTH :: 500 // m
	seen := 0
	for airport in a.list {
		if !airport.detailed { continue }
		for r, i in airport.runways {
			if len(r.heights) < 2 || airports.runway_length(r) < MIN_LENGTH { continue }
			// Reservoir sampling: element n replaces the selection with probability 1/n, for a uniform distribution in a single pass.
			seen += 1
			if rand.int_max(seen) == 0 { place = runway_into_wind(airport, i) }
		}
	}
	return place, seen > 0
}

/*
Call after the terrain. No depth writes, so draw order determines precedence.

At runway intersections there are no shoulders, the markings of the longest runway are continuous, and edge markings are interrupted.
*/
airports_draw :: proc(a: ^Airports, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera) {
	visible := make([dynamic]int, context.temp_allocator)
	forward := camera_axes(camera).forward
	for r, i in a.runways {
		center := r.center - camera.position
		if linalg.length(center) > RUNWAY_DISTANCE + r.shape.length { continue }
		if linalg.dot(center, forward) < -r.shape.length { continue } // behind the camera
		append(&visible, i)
	}
	if len(visible) == 0 { return }
	gpu.cmd_set_pipeline(cmd, a.pipeline)

	draw :: proc(a: ^Airports, cmd: ^gpu.Command_Buffer, r: Detailed_Runway, constants: ^Runway_Constants) {
		gpu.cmd_push_constants(cmd, constants)
		gpu.cmd_draw(cmd, (r.count - 1) * 3 * 6)
	}
	for layer in Runway_Layer {
		for i in visible {
			r := a.runways[i]
			constants := Runway_Constants{
				frame      = frame,
				points     = gpu.buffer_address(a.device, a.points) + gpu.Address(r.first * size_of(Runway_Point)),
				center     = vec3_f32(r.center - camera.position),
				across     = vec3_f32(r.shape.across),
				up         = vec3_f32(r.up),
				half_width = f32(r.shape.half_width),
				length     = f32(r.shape.length),
				displaced  = {f32(r.runway.ends[0].displaced), f32(r.runway.ends[1].displaced)},
				names      = {pack_name(r.runway.ends[0].name), pack_name(r.runway.ends[1].name)},
				surface    = u32(r.runway.surface),
				layer      = layer,
			}
			if r.pavement_map >= 0 { constants.pavement = gpu.buffer_address(a.device, a.maps) + gpu.Address(r.pavement_map) }
			if layer != .Crossing {
				draw(a, cmd, r, &constants)
				continue
			}
			for j in visible {
				if j >= i { break } // shorter ones only
				other := a.runways[j].shape
				if !airports.overlap(r.shape, other) { continue }
				start := airports.to_runway(r.shape, other.start)
				constants.other_start     = {f32(start.x), f32(start.y)}
				constants.other_direction = {f32(linalg.dot(other.along, r.shape.along)), f32(linalg.dot(other.along, r.shape.across))}
				constants.other_size      = {f32(other.length), f32(other.half_width)}
				draw(a, cmd, r, &constants)
			}
		}
	}
}

@(private="file")
pack_name :: proc(name: string) -> (packed: u32) {
	for i in 0..<min(len(name), 3) { packed |= u32(name[i]) << uint(8 * i) }
	return
}

// Call with the other lights, after opaque geometry.
airports_draw_lights :: proc(a: ^Airports, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	gpu.cmd_set_pipeline(cmd, a.lights_pipeline)
	planes := view_planes(camera, aspect)
	for r in a.runways {
		if r.light_count == 0 || linalg.distance(r.center, camera.position) > RUNWAY_DISTANCE + r.shape.length { continue }
		if !visible(Sphere{r.center, r.shape.length / 2 + 150}, camera.position, planes) { continue }
		constants := Runway_Light_Constants{
			frame  = frame,
			lights = gpu.buffer_address(a.device, a.lights) + gpu.Address(r.first_light * size_of(Runway_Light)),
			center = vec3_f32(r.center - camera.position),
			along  = vec3_f32(r.shape.along),
			up     = vec3_f32(r.up),
		}
		gpu.cmd_push_constants(cmd, &constants)
		gpu.cmd_draw(cmd, r.light_count * 6)
	}
}
