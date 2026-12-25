/*
How the surface of the Earth is divided in square tiles, and how their heights are stored in files.
Used by the game, and by the generator in tools/terrain.

A map can't cover a sphere without squeezing something: with a grid of latitude and longitude, tiles near the
poles become slivers. So we start with a cube, divide its faces, and blow it up to the shape of the Earth.
This "cube-sphere" has no poles, and its largest tiles are only about 1.4 times as wide as the smallest.

Level 0 is a whole face, 10,000 km wide. Each next level divides every tile in 4, which makes a "quadtree".
All tiles have the same number of heights, so a level more is twice as much detail.
*/
package terrain

import "../earth"
import "core:math"
import "core:math/linalg"

QUADS   :: 256       // per side of a tile
SAMPLES :: QUADS + 1 // the last row and column are the same as the first ones of the next tile

// There is one more sample around the tile, to know the slope at its edges without needing its neighbors.
BORDER :: 1
STRIDE :: SAMPLES + 2 * BORDER

MAX_LEVEL :: 20 // 4 cm between samples. More than enough, and everything still fits in a u32.

// The game comes with the whole Earth up to this level, with a height every 5 km. Regions start after it.
WORLD_MAX_LEVEL :: 3

// Named after the axis in the middle of the face, as in package earth. Europe and Africa are on Positive_X.
Face :: enum u8 {
	Positive_X,
	Negative_X,
	Positive_Y,
	Negative_Y,
	Positive_Z, // north pole
	Negative_Z, // south pole
}

Tile :: struct {
	face:  Face,
	level: u8,
	x, y:  u32, // from 0 to 2^level - 1
}

Face_Axes :: struct {
	out, x, y: [3]f64,
}

@(rodata)
FACE_AXES := [Face]Face_Axes{
	.Positive_X = {{ 1,  0,  0}, { 0,  1,  0}, { 0,  0,  1}},
	.Negative_X = {{-1,  0,  0}, { 0, -1,  0}, { 0,  0,  1}},
	.Positive_Y = {{ 0,  1,  0}, {-1,  0,  0}, { 0,  0,  1}},
	.Negative_Y = {{ 0, -1,  0}, { 1,  0,  0}, { 0,  0,  1}},
	.Positive_Z = {{ 0,  0,  1}, { 0,  1,  0}, {-1,  0,  0}},
	.Negative_Z = {{ 0,  0, -1}, { 0,  1,  0}, { 1,  0,  0}},
}

/*
The place at sea level of a point on a face. `point` goes from -1 to 1.

Without the tangent, tiles in the middle of a face would be 5 times larger than those in the corners.
*/
face_location :: proc(face: Face, point: [2]f64) -> earth.Location {
	axes := FACE_AXES[face]
	p := axes.out + axes.x * math.tan(point.x * math.PI / 4) + axes.y * math.tan(point.y * math.PI / 4)

	// `p` is a direction in a perfectly round world. Flattening that to the shape of the Earth changes latitudes.
	return {
		latitude  = math.atan2(p.z * earth.EQUATOR_RADIUS, math.hypot(p.x, p.y) * earth.POLE_RADIUS),
		longitude = math.atan2(p.y, p.x),
	}
}

// The opposite of `face_location`.
location_face :: proc(location: earth.Location) -> (face: Face, point: [2]f64) {
	sin_lat, cos_lat := math.sincos(location.latitude)
	sin_lon, cos_lon := math.sincos(location.longitude)
	p := [3]f64{cos_lat * cos_lon, cos_lat * sin_lon, sin_lat * (earth.POLE_RADIUS / earth.EQUATOR_RADIUS)}

	// It's on the face that it points to the most.
	most := math.inf_f64(-1)
	for axes, f in FACE_AXES {
		if d := linalg.dot(p, axes.out); d > most {
			most, face = d, f
		}
	}
	axes := FACE_AXES[face]
	point.x = math.atan(linalg.dot(p, axes.x) / most) * 4 / math.PI
	point.y = math.atan(linalg.dot(p, axes.y) / most) * 4 / math.PI
	return
}

// `sample` counts from the corner of the tile, from 0 to QUADS. The border is just outside of that.
tile_location :: proc(tile: Tile, sample: [2]f64) -> earth.Location {
	size := 2 / f64(u32(1) << tile.level) // of a tile on the face
	return face_location(tile.face, {
		-1 + (f64(tile.x) + sample.x / QUADS) * size,
		-1 + (f64(tile.y) + sample.y / QUADS) * size,
	})
}

// Which tile a place is on, and where in the tile.
tile_at :: proc(location: earth.Location, level: u8) -> (tile: Tile, sample: [2]f64) {
	face, point := location_face(location)
	count := u32(1) << level
	p := (point + 1) / 2 * f64(count)
	tile = {
		face  = face,
		level = level,
		x     = u32(clamp(p.x, 0, f64(count - 1))),
		y     = u32(clamp(p.y, 0, f64(count - 1))),
	}
	sample = (p - {f64(tile.x), f64(tile.y)}) * QUADS
	return
}

// The place in a tile, as in `tile_at`, also of something outside of it. It must be on the same half of the Earth.
tile_sample :: proc(tile: Tile, location: earth.Location) -> [2]f64 {
	sin_lat, cos_lat := math.sincos(location.latitude)
	sin_lon, cos_lon := math.sincos(location.longitude)
	p     := [3]f64{cos_lat * cos_lon, cos_lat * sin_lon, sin_lat * (earth.POLE_RADIUS / earth.EQUATOR_RADIUS)}
	axes  := FACE_AXES[tile.face]
	out   := linalg.dot(p, axes.out)
	point := [2]f64{math.atan(linalg.dot(p, axes.x) / out), math.atan(linalg.dot(p, axes.y) / out)} * 4 / math.PI
	return ((point + 1) / 2 * f64(u32(1) << tile.level) - {f64(tile.x), f64(tile.y)}) * QUADS
}

// The tile one level up that covers this one.
tile_parent :: proc(tile: Tile) -> Tile {
	assert(tile.level > 0)
	return {tile.face, tile.level - 1, tile.x / 2, tile.y / 2}
}

// Average distance between samples in meters.
level_spacing :: proc(level: u8) -> f64 {
	FACE_WIDTH :: 10_007_543 // a quarter of the way around the Earth
	return FACE_WIDTH / f64(QUADS) / f64(u32(1) << level)
}
