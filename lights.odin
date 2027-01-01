package truenorth

import "core:math"
import "core:math/linalg"
import "core:mem"
import "earth"
import "forge:gpu"
import "roads"
import "terrain"

/*
Night lighting. Windows are part of the facade shader, see shaders/buildings.slang. Lamps are subpixel at nearly all distances, so they are
rendered as point sprites with physically based intensity, see shaders/lights.slang.

Thousands of lamps illuminate their surroundings, too many for per-pixel light loops. Their irradiance on the ground is rendered from above into
nested maps around the camera, so shading needs a single lookup.
*/
Light_Renderer :: struct {
	pipeline:     gpu.Pipeline,
	map_pipeline: gpu.Pipeline,
	maps:         [LAMP_MAPS]gpu.Texture,
	places:       [LAMP_MAPS]Lamp_Map_Place, // parameters of the last update of each map
	frame:        int,
	buffers:      [gpu.FRAMES_IN_FLIGHT]gpu.Buffer, // Lamps
}

Lamp_Map_Place :: struct {
	drawn:  bool,
	center: [3]f64,
	axes:   earth.Axes,
}

LAMP_MAPS       :: 3
LAMP_MAP_PIXELS :: 1024
LAMP_MAP_SIZES  :: [LAMP_MAPS]f64{500, 3500, 25_000} // m, half extent

// These must match shaders/common/lamps.slang and frame.slang.
Lamp_Map :: struct {
	center, east, north, up: [3]f32,
	half_size: f32,
	texture:   u32,
}

Lamps :: struct {
	show:       b32,
	maps:       [LAMP_MAPS]Lamp_Map,
	beam_count: u32,
	beams:      [MOST_BEAMS]Beam,
}

// A landing or taxi light, which lights everything in front of it.
Beam :: struct {
	position:       [3]f32, // camera-relative
	forward, right: [3]f32,
	spread:         [2]f32, // tangents of half the width and height, where a tenth of the intensity remains
	candela:        [3]f32, // in the middle
}
MOST_BEAMS :: 8

// Must match shaders/lights.slang.
Light_Point :: struct {
	at:     [2]f32, // tile coordinates, in quads
	height: f32,    // m MSL
	kind:   u32,    // Light_Kind: 6 bits, number of coarser levels that retain it: 2, random: 8. For lamps: intensity in units of 10 candela: 14, sodium: 1, high: 1. For airports, see airport_lights.odin.
}
Light_Kind :: enum u32 { Tower, Lamp, Taxi_Edge, Taxi_Center, Guard, Beacon, Flood, Approach, Approach_Red, Flash }

// State during tile generation.
Block_Light :: struct {
	using point: Light_Point,
	block: int,
}

// Minimum building height for an obstruction light.
TOWER_HEIGHT :: 100.0 // m

Light_Constants :: struct {
	frame:  gpu.Address,
	tile:   gpu.Address,
	points: gpu.Address,
	center: [3]f32,
	map_:   u32,
}

// Fraction of windows with visible light at night, by local hour. Lower than the fraction of occupied rooms, due to shutters and curtains: counts from the
// street are between 0.15 and 0.2 in the evening.
@(private="file", rodata)
HOMES_LIT := [24]f64{
	0.08, 0.04, 0.025, 0.02, 0.02, 0.03, 0.07, 0.11, 0.10, 0.07, 0.06, 0.06,
	0.06, 0.06, 0.06, 0.07, 0.08, 0.12, 0.16, 0.19, 0.21, 0.21, 0.18, 0.13,
}
@(private="file", rodata)
OFFICES_LIT := [24]f64{
	0.08, 0.07, 0.06, 0.06, 0.06, 0.07, 0.14, 0.32, 0.55, 0.70, 0.70, 0.70,
	0.70, 0.70, 0.70, 0.70, 0.70, 0.60, 0.42, 0.29, 0.21, 0.16, 0.12, 0.10,
}

// `hour` is 0 to 24.
windows_lit :: proc(hour: f64) -> (homes, offices: f64) {
	from, part := math.modf(hour)
	a, b := int(from) %% 24, (int(from) + 1) %% 24
	return math.lerp(HOMES_LIT[a], HOMES_LIT[b], part), math.lerp(OFFICES_LIT[a], OFFICES_LIT[b], part)
}

lights_create :: proc(l: ^Light_Renderer, device: ^gpu.Device) -> (err: gpu.Error) {
	l.pipeline, err = gpu.pipeline_create(device, {
		shader        = #load("build/shaders/lights.spv", []u32),
		color_formats = {WORLD_FORMAT},
		depth_format  = .D32_Float,
		depth_compare = .Greater,
		blend         = .Add,
	})
	if err != nil { return }
	l.map_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/lights.spv", []u32),
		vertex_entry   = "map_vertex",
		fragment_entry = "map_fragment",
		color_formats  = {.RGBA16_Float},
		blend          = .Add,
	}) or_return
	for &m      in l.maps    { m = gpu.texture_create(device, {size = LAMP_MAP_PIXELS, format = .RGBA16_Float}) or_return }
	for &buffer in l.buffers { buffer = gpu.buffer_create(device, size_of(Lamps)) or_return }
	return
}

// Updates the maps that need it, and returns the GPU address of `Lamps`.
lights_draw_maps :: proc(l: ^Light_Renderer, ground: ^Ground, frame: gpu.Frame, frame_address: gpu.Address, camera: Camera, sun: [3]f64, beams: []Beam, jumped: bool) -> gpu.Address {
	device := ground.device
	axes   := earth.axes(camera.position)
	above  := earth.height(camera.position) - ground_height(ground, camera.position)
	lamps: Lamps
	lamps.beam_count = u32(copy(lamps.beams[:], beams))
	l.frame += 1
	// At high altitude only the point sprites remain visible.
	lamps.show = linalg.dot(sun, axes.up) < 0.03 && above < 40_000
	if !lamps.show { l.places = {} }
	sizes := LAMP_MAP_SIZES
	for &place, i in l.places {
		if !lamps.show { break }
		// Not updated every frame, as lamps are static. Invalidated by the time of day and by new tiles.
		EVERY, TURN := [LAMP_MAPS]int{16, 32, 64}, [LAMP_MAPS]int{0, 4, 12}
		under := camera.position - axes.up * above
		if jumped || !place.drawn || l.frame % EVERY[i] == TURN[i] || linalg.distance(place.center, under) > sizes[i] / 8 {
			if !place.drawn || jumped || linalg.distance(place.center, under) > sizes[i] / 8 { place = {true, under, axes} }
			lamps_draw_map(l, ground, frame.cmd, frame_address, camera, i)
		}
		lamps.maps[i] = {
			center    = vec3_f32(place.center - camera.position),
			east      = vec3_f32(place.axes.east),
			north     = vec3_f32(place.axes.north),
			up        = vec3_f32(place.axes.up),
			half_size = f32(sizes[i]),
			texture   = gpu.texture_index(device, l.maps[i]),
		}
	}
	bytes := gpu.buffer_bytes(device, l.buffers[frame.index])
	copy(bytes, mem.ptr_to_bytes(&lamps))
	return gpu.buffer_address(device, l.buffers[frame.index])
}

@(private="file")
lamps_draw_map :: proc(l: ^Light_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, index: int) {
	place := l.places[index]
	sizes := LAMP_MAP_SIZES
	gpu.cmd_begin_rendering(cmd, LAMP_MAP_PIXELS, {{texture = l.maps[index], load_op = .Clear}})
	gpu.cmd_set_pipeline(cmd, l.map_pipeline)
	for draw in ground.draws {
		slot, from, count := building_blocks(ground, draw)
		if slot < 0 { continue }
		constants := light_constants(ground, frame, slot, camera)
		constants.map_ = u32(index)
		first := constants.points
		for i in 0..<count * count {
			block := building_block(ground, slot, from, count, i)
			if block.light_count == 0 { continue }
			step  := block.around.center - place.center
			reach := sizes[index] + block.around.radius
			if abs(linalg.dot(step, place.axes.east)) > reach || abs(linalg.dot(step, place.axes.north)) > reach { continue }
			constants.points = first + gpu.Address(block.first_light * size_of(Light_Point))
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw(cmd, block.light_count * 6)
		}
	}
	gpu.cmd_end_rendering(cmd)
}

@(private="file")
light_constants :: proc(ground: ^Ground, frame: gpu.Address, index: int, camera: Camera) -> Light_Constants {
	slot := &ground.slots[index]
	return {
		frame  = frame,
		tile   = tile_address(ground, index),
		points = gpu.buffer_address(ground.device, ground.memory.buffer) + gpu.Address(slot.buildings.offset + slot.building_blocks.lights),
		center = vec3_f32(slot.center - camera.position),
	}
}

// Call after opaque geometry.
lights_draw :: proc(l: ^Light_Renderer, ground: ^Ground, cmd: ^gpu.Command_Buffer, frame: gpu.Address, camera: Camera, aspect: f64) {
	gpu.cmd_set_pipeline(cmd, l.pipeline)
	planes := view_planes(camera, aspect)
	for draw in ground.draws {
		if !visible(ground.slots[draw.slot].quadrants[draw.quadrant], camera.position, planes, HIGHEST_LIGHT) { continue }
		index, from, count := building_blocks(ground, draw)
		if index < 0 { continue }
		constants := light_constants(ground, frame, index, camera)
		start     := constants.points
		for i in 0..<count * count {
			block := building_block(ground, index, from, count, i)
			if block.light_count == 0 || !visible(block.around, camera.position, planes) { continue }
			constants.points = start + gpu.Address(block.first_light * size_of(Light_Point))
			gpu.cmd_push_constants(cmd, &constants)
			gpu.cmd_draw(cmd, block.light_count * 6)
		}
	}
}
@(private="file") HIGHEST_LIGHT :: 900.0 // m

// Mean illuminance of roads, typical of the lighting classes in EN 13201-2: C3 or M3 for main roads, and P3 to P4 for residential streets.
@(private="file") MAIN_ROAD_LUX :: 15.0
@(private="file") STREET_LUX    :: 6.0

/*
Intensity towards the nadir, in cd, that results in this mean illuminance on a road of this width, in m. `spacing` is the road length per lamp.

The luminous flux per candela is the integral of the distribution in `map_fragment`, lights.slang. A part of it falls beside the road.
*/
@(private="file")
lamp_candela :: proc(lux, spacing, width: f64) -> f64 {
	LUMENS_PER_CANDELA :: 3.76
	ON_ROAD            :: 0.4  // utilization factor
	return lux * spacing * max(width, 4) / (LUMENS_PER_CANDELA * ON_ROAD)
}

/*
Places the street lamps of a tile, on the loader threads. Lighting is rarely tagged in OpenStreetMap. Without a tag it is inferred: motorways
and streets are lit, and other roads only in urban areas.

Coarse tiles must reduce the count, but independent placement per level would cause popping. So lamps are always placed on the roads of the finest
level, with a number from 0 to 3 for the coarsest level that retains them. In lights.slang, lamps absent from the next level fade out before the
transition while the intensity of the others is increased. See `lamp_part`.
*/
street_lamps :: proc(ground: ^Ground, tile: terrain.Tile, roads: []terrain.Road, header: terrain.Header, heights: ^terrain.Heights) -> (lights: []Block_Light, err: terrain.Error) {
	if tile.level < terrain.ROADS_MIN_LEVEL || tile.level > terrain.ROADS_LEVEL { return }
	list   := make([dynamic]Block_Light, context.temp_allocator)
	levels := uint(terrain.ROADS_LEVEL - tile.level)
	if levels == 0 {
		street_lamps_add(&list, tile, roads, tile, header, heights)
		return list[:], nil
	}
	for y in 0..<u32(1) << levels {
		for x in 0..<u32(1) << levels {
			part := terrain.Tile{tile.face, terrain.ROADS_LEVEL, tile.x << levels + x, tile.y << levels + y}
			all  := ground_read_roads(ground, part) or_return
			street_lamps_add(&list, part, all, tile, header, heights)
		}
	}
	return list[:], nil
}

// Places the lamps of `part`, a tile of the finest level, into its ancestor `whole`, using the heights of the latter.
@(private="file")
street_lamps_add :: proc(
	lights: ^[dynamic]Block_Light, part: terrain.Tile, all: []terrain.Road,
	whole: terrain.Tile, header: terrain.Header, heights: ^terrain.Heights,
) {
	if len(all) == 0 { return }
	QUADS_PER_STEP :: f64(terrain.QUADS) / terrain.ROAD_STEPS
	random :: proc(a, b: u32) -> u32 { // integer hash with the finalizer of MurmurHash
		h := a * 0x9E3779B1 ~ b * 0x85EBCA6B
		h  = (h ~ h >> 16) * 0xC2B2AE35
		return h ~ h >> 13
	}
	axes   := terrain.road_axes(part)
	back   := linalg.inverse(axes)
	levels := uint(terrain.ROADS_LEVEL - whole.level)
	corner := [2]f64{f64(part.x - whole.x << levels), f64(part.y - whole.y << levels)} * terrain.QUADS // origin of the part in the ancestor

	// Grid of 150 m cells that contain streets.
	SQUARES :: 32
	streets: [SQUARES + 2][SQUARES + 2]bool // padded for neighbor lookups
	for road in all {
		if road.class != .Residential && !(.Lit in road.flags && road.class > .Tertiary) { continue }
		for p, i in road.points[:max(len(road.points) - 1, 0)] {
			next := linalg.array_cast(road.points[i + 1].at, f64)
			from := linalg.array_cast(p.at, f64)
			STEP  :: terrain.ROAD_STEPS / SQUARES
			count := int(linalg.distance(from, next) / STEP) + 1
			for j in 0..=count {
				at := linalg.lerp(from, next, f64(j) / f64(count)) / STEP + 1
				if at.x >= 0 && at.y >= 0 && at.x < SQUARES + 2 && at.y < SQUARES + 2 { streets[int(at.y)][int(at.x)] = true }
			}
		}
	}
	in_town :: proc(streets: ^[SQUARES + 2][SQUARES + 2]bool, at: [2]f64) -> bool { // `at` is in quads
		x, y  := int(at.x) * SQUARES / terrain.QUADS + 1, int(at.y) * SQUARES / terrain.QUADS + 1
		count := 0
		for dy in -1..=1 { for dx in -1..=1 { if streets[y + dy][x + dx] { count += 1 } } }
		return count >= 3
	}

	number := u32(0) // lamp index, identical for every `whole`
	for road in all {
		if .Tunnel in road.flags || .Unlit in road.flags { continue }
		if .Lit not_in road.flags && road.class > .Residential { continue }
		always  := .Lit in road.flags || road.class == .Motorway || road.class == .Residential
		width   := f64(road.width) / 4
		large   := road.class <= .Secondary
		both    := width > 11
		spacing := 40.0 if large else 30.0 // m
		candela := lamp_candela(MAIN_ROAD_LUX if large else STREET_LUX, spacing / (2 if both else 1), width)
		along   := f64(road.start)
		for p, i in road.points[:max(len(road.points) - 1, 0)] {
			arc    := roads.Arc{axes * linalg.array_cast(p.at, f64), axes * linalg.array_cast(road.points[i + 1].at, f64), f64(p.bend) / terrain.ROAD_BENDS}
			length := roads.arc_length(arc)
			defer along += length
			if length < 0.1 { continue }
			for n := math.ceil(along / spacing - 0.5); (n + 0.5) * spacing < along + length; n += 1 {
				t      := ((n + 0.5) * spacing - along) / length
				middle := roads.arc_point(arc, t)
				step   := roads.arc_point(arc, t + 0.01) - roads.arc_point(arc, t - 0.01)
				side   := linalg.normalize0([2]f64{step.y, -step.x}) * (width / 2 + 0.7)
				for s in ([2]f64{1, -1}) {
					if !both && s != (1 if int(n) % 2 == 0 || width < 8 else -1) { continue }
					at := back * (middle + side * s) * QUADS_PER_STEP
					if at.x < 0 || at.y < 0 || at.x >= terrain.QUADS || at.y >= terrain.QUADS { continue }
					if !always && !in_town(&streets, at) { continue }
					number += 1
					dice := random(number, part.x * 7919 ~ part.y)

					// Half of them are only in the finest level, a quarter up to the next one, and an eighth each up to the last two.
					until := uint(dice & 7)
					until  = 0 if until < 4 else 1 if until < 6 else until - 4
					if until < levels { continue }
					here   := (corner + at) / f64(int(1) << levels)
					height := terrain.height_in_tile(header, heights, here)
					if math.is_nan(height) { continue }

					// Lamp type is uniform per district. Sodium lamps are older, and more common on large roads.
					CELL   :: 32 // quads
					orange := random(part.x * terrain.QUADS / CELL + u32(at.x) / CELL, part.y * terrain.QUADS / CELL + u32(at.y) / CELL) % 100 < (45 if large else 25)
					append(lights, Block_Light{
						{
							at     = linalg.array_cast(here, f32),
							height = f32(height),
							kind   = u32(Light_Kind.Lamp) | u32(until) << 6 | dice >> 24 << 8 | u32(candela / 10) << 16 | u32(orange) << 30 | u32(large) << 31,
						},
						block_at(here),
					})
				}
			}
		}
	}
}

// Each level is resident at least up to this distance in m, doubled for every level coarser than the finest one.
lamp_reach :: proc(ground: ^Ground) -> f64 {
	return terrain.level_spacing(terrain.ROADS_LEVEL - 1) * terrain.QUADS * DETAIL_DISTANCE * ground.detail
}
