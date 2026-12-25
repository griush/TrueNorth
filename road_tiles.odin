package fsim

import "core:log"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "forge:gpu"
import "roads"
import "terrain"

/*
Roads for the graphics card. They aren't meshes: every pixel of the terrain looks for the road that it's on, see shaders/common/road_surface.slang.
A tile can have 19,000 arcs, as Manhattan does, so each tile has a grid of squares that say which arcs come close. Then a pixel only has to
look at about 3 of them.

Some tiles need a thousand times as much memory as others, so all of them share one buffer.
*/
Road_Room :: struct {
	buffer: gpu.Buffer,
	free:   [dynamic]Road_Space, // sorted, and never two that touch
	full:   bool,                // it was once
}

Road_Space :: struct { offset, size: int }

ROAD_MEMORY :: 128 << 20
ROAD_UPLOAD :: 2 << 20  // per frame
ROAD_GRID   :: 128      // squares per side of a tile: 38 m at the most detailed level
ROAD_SIDES  :: 6.0      // m next to a road that can look different because of it, as in the shader

// These two must match shaders/common/road_surface.slang. After Road_Tile come its arcs, and then its lists.
Road_Tile :: struct {
	arcs:        gpu.Address, // until it gets there, only how far they are from the start
	lists:       gpu.Address,
	to_meters:   [4]f32, // from quads: x to the east, y to the east, x to the north, y to the north
	parent_until: u32,   // classes from here on aren't in the parent
	starts:      [ROAD_GRID * ROAD_GRID + 1]u32, // where in the lists each square begins
}

Road_Arc :: struct {
	from, to:  [2]f32, // m, on the same axes
	kind:      u32,    // class: 4 bits, surface: 3, lanes: 5, width in quarters of a meter: 8, and then the flags
	along:     f32,    // m from the start of the road to `from`
	bend:      i16,    // as in roads.Knot, times terrain.ROAD_BENDS
	road:      u16,    // to know which arcs belong together
	junctions: [2]u16, // how far the closest one is from each end, along the road, in tenths of a meter
}

// For the loader threads. The result has everything of a tile that is made of `lists` of roads, or is nil if there are none.
road_tile_make :: proc(tile: terrain.Tile, all: []terrain.Road, allocator := context.allocator) -> []u8 {
	context.allocator = context.temp_allocator
	list := make([dynamic]terrain.Road)
	for road in all { if .Tunnel not_in road.flags && len(road.points) >= 2 { append(&list, road) } }
	if len(list) == 0 { return nil }
	// The last one is on top: what is higher, and then what is more important.
	slice.stable_sort_by(list[:], proc(a, b: terrain.Road) -> bool { return a.layer < b.layer if a.layer != b.layer else a.class > b.class })

	axes    := terrain.road_axes(tile)
	arcs    := make([dynamic]Road_Arc)
	Entry   :: struct { square: u32, arc: u16 }
	entries := make([dynamic]Entry)
	size    := terrain.level_spacing(tile.level) * terrain.QUADS / ROAD_GRID // m, of a square
	SCALE   :: f64(ROAD_GRID) / terrain.ROAD_STEPS

	for road, r in list {
		if len(arcs) + len(road.points) > int(max(u16)) { break } // three times as many as anywhere on Earth
		first := len(arcs)
		along := f64(road.start)
		reach := f64(road.width) / 8 + ROAD_SIDES
		if tile.level < terrain.ROADS_LEVEL { reach += size / 4 } // pixels are large there
		for p, i in road.points[:len(road.points) - 1] {
			at   := linalg.array_cast(p.at, f64)
			next := linalg.array_cast(road.points[i + 1].at, f64)
			arc  := roads.Arc{axes * at, axes * next, f64(p.bend) / terrain.ROAD_BENDS}
			append(&arcs, Road_Arc{
				from      = linalg.array_cast(arc.from, f32),
				to        = linalg.array_cast(arc.to, f32),
				along     = f32(along),
				bend      = p.bend,
				kind      = u32(road.class) | u32(road.surface) << 4 | u32(min(road.lanes, 31)) << 7 | u32(road.width) << 12 | u32(transmute(u8)road.flags) << 20,
				road      = u16(r),
				junctions = {0 if p.junction else max(u16), 0 if road.points[i + 1].junction else max(u16)},
			})
			along += roads.arc_length(arc)

			// How far the arc goes from the straight line is bend * length / 2.
			around := (reach + abs(arc.bend) * linalg.distance(arc.from, arc.to) / 2) / size + 0.01
			low    := linalg.min(at, next) * SCALE - around
			high   := linalg.max(at, next) * SCALE + around
			for y in max(int(math.floor(low.y)), 0)..=min(int(math.floor(high.y)), ROAD_GRID - 1) {
				for x in max(int(math.floor(low.x)), 0)..=min(int(math.floor(high.x)), ROAD_GRID - 1) {
					center := axes * (([2]f64{f64(x), f64(y)} + 0.5) / SCALE)
					if roads.arc_distance(arc, center) < reach + size * 0.75 { append(&entries, Entry{u32(y * ROAD_GRID + x), u16(first + i)}) }
				}
			}
		}
		// From the closest junction before each point, and then from the one after it.
		here := arcs[first:]
		for &a, i in here {
			if i > 0 { a.junctions[0] = min(a.junctions[0], here[i - 1].junctions[1]) }
			a.junctions[1] = road_further(a.junctions, linalg.distance(a.from, a.to))
		}
		#reverse for &a, i in here {
			if i + 1 < len(here) { a.junctions[1] = min(a.junctions[1], here[i + 1].junctions[0]) }
			a.junctions[0] = road_further(a.junctions.yx, linalg.distance(a.from, a.to))
		}
	}

	bytes := make([]u8, mem.align_forward_int(size_of(Road_Tile) + len(arcs) * size_of(Road_Arc) + len(entries) * size_of(u16), 8), allocator)
	out   := (^Road_Tile)(raw_data(bytes))
	out.arcs = size_of(Road_Tile)
	out.lists = out.arcs + gpu.Address(len(arcs) * size_of(Road_Arc))
	meters   := axes * (terrain.ROAD_STEPS / terrain.QUADS)
	out.to_meters    = {f32(meters[0, 0]), f32(meters[0, 1]), f32(meters[1, 0]), f32(meters[1, 1])}
	out.parent_until = u32(terrain.ROADS_UNTIL[tile.level - 1]) if tile.level > terrain.ROADS_MIN_LEVEL else 0
	copy(bytes[out.arcs:], slice.to_bytes(arcs[:]))

	// Count how many each square has, and put them there in the same order.
	for e in entries { out.starts[e.square + 1] += 1 }
	for i in 1..<len(out.starts) { out.starts[i] += out.starts[i - 1] }
	lists := slice.reinterpret([]u16, bytes[out.lists:][:len(entries) * size_of(u16)])
	used  := make([]u32, ROAD_GRID * ROAD_GRID)
	for e in entries {
		lists[out.starts[e.square] + used[e.square]] = e.arc
		used[e.square] += 1
	}
	return bytes
}

// How far the closest junction is from the second end of an arc, if we know that for both ends without the arc itself.
@(private="file")
road_further :: proc(junctions: [2]u16, length: f32) -> u16 {
	return u16(min(f32(junctions[1]), f32(junctions[0]) + length * 10, f32(max(u16))))
}

road_room_create :: proc(room: ^Road_Room, device: ^gpu.Device) -> gpu.Error {
	room.buffer = gpu.buffer_create(device, ROAD_MEMORY, gpu_only = true) or_return
	append(&room.free, Road_Space{0, ROAD_MEMORY})
	return nil
}

road_room_destroy :: proc(room: ^Road_Room) { delete(room.free) }

// `ok` is false if there is no space left.
road_space_take :: proc(room: ^Road_Room, size: int) -> (space: Road_Space, ok: bool) {
	for &free, i in room.free {
		if free.size < size { continue }
		space = {free.offset, size}
		free  = {free.offset + size, free.size - size}
		if free.size == 0 { ordered_remove(&room.free, i) }
		return space, true
	}
	if !room.full { log.warn("There is no memory left for more roads on the graphics card, so some will be missing") }
	room.full = true
	return
}

road_space_give_back :: proc(room: ^Road_Room, space: Road_Space) {
	if space.size == 0 { return }
	i := 0
	for i < len(room.free) && room.free[i].offset < space.offset { i += 1 }
	inject_at(&room.free, i, space)
	if i + 1 < len(room.free) && space.offset + space.size == room.free[i + 1].offset {
		room.free[i].size += room.free[i + 1].size
		ordered_remove(&room.free, i + 1)
	}
	if i > 0 && room.free[i - 1].offset + room.free[i - 1].size == space.offset {
		room.free[i - 1].size += room.free[i].size
		ordered_remove(&room.free, i)
	}
}
