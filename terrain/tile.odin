/*
Tiling scheme of the Earth's surface, and storage of heights. Shared by the game and the generator (generator/, `truenorth terrain`).

A latitude/longitude grid has singularities at the poles. Instead, this is a quadtree on a cube sphere: the faces of a cube are subdivided and projected
onto the ellipsoid. The widths of the largest and smallest tiles of a level differ by a factor of only 1.4.

Level 0 is a whole face, 10,000 km wide, and each level subdivides every tile into 4. All tiles have the same number of samples, so resolution doubles
with each level.
*/
package terrain

import "../earth"
import "core:math"
import "core:math/linalg"

QUADS   :: 256       // per side of a tile
SAMPLES :: QUADS + 1 // the last row and column are shared with the adjacent tile

// A border of one sample, for normals at tile edges without access to the neighbors.
BORDER :: 1
STRIDE :: SAMPLES + 2 * BORDER

MAX_LEVEL :: 20 // sample spacing of 4 cm. Coordinates fit in a u32.

// Levels of the global terrain, up to a sample spacing of 5 km. Regions contain the levels above.
WORLD_MAX_LEVEL :: 3

// Named after the axis at the center of the face, as in package earth. Europe and Africa are on Positive_X.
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
	x, y:  u32, // 0 to 2^level - 1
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
Surface location of a point on a face. `point` ranges from -1 to 1.

The tangent mapping equalizes tile sizes. Without it, tiles at the center of a face would be 5 times larger than at the corners.
*/
face_location :: proc(face: Face, point: [2]f64) -> earth.Location {
	axes := FACE_AXES[face]
	p := axes.out + axes.x * math.tan(point.x * math.PI / 4) + axes.y * math.tan(point.y * math.PI / 4)

	// `p` is a direction on the unit sphere. The mapping to the ellipsoid changes the latitude.
	return {
		latitude  = math.atan2(p.z * earth.EQUATOR_RADIUS, math.hypot(p.x, p.y) * earth.POLE_RADIUS),
		longitude = math.atan2(p.y, p.x),
	}
}

// Inverse of `face_location`.
location_face :: proc(location: earth.Location) -> (face: Face, point: [2]f64) {
	sin_lat, cos_lat := math.sincos(location.latitude)
	sin_lon, cos_lon := math.sincos(location.longitude)
	p := [3]f64{cos_lat * cos_lon, cos_lat * sin_lon, sin_lat * (earth.POLE_RADIUS / earth.EQUATOR_RADIUS)}

	// The face is given by the component with the largest magnitude.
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

// `sample` is relative to the tile origin, from 0 to QUADS. The border lies outside of this range.
tile_location :: proc(tile: Tile, sample: [2]f64) -> earth.Location {
	size := 2 / f64(u32(1) << tile.level) // tile size on the face
	return face_location(tile.face, {
		-1 + (f64(tile.x) + sample.x / QUADS) * size,
		-1 + (f64(tile.y) + sample.y / QUADS) * size,
	})
}

// The tile that contains a location, and the sample coordinates in it.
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

// Sample coordinates relative to a given tile, also for locations outside of it. Limited to the same hemisphere.
tile_sample :: proc(tile: Tile, location: earth.Location) -> [2]f64 {
	sin_lat, cos_lat := math.sincos(location.latitude)
	sin_lon, cos_lon := math.sincos(location.longitude)
	p     := [3]f64{cos_lat * cos_lon, cos_lat * sin_lon, sin_lat * (earth.POLE_RADIUS / earth.EQUATOR_RADIUS)}
	axes  := FACE_AXES[tile.face]
	out   := linalg.dot(p, axes.out)
	point := [2]f64{math.atan(linalg.dot(p, axes.x) / out), math.atan(linalg.dot(p, axes.y) / out)} * 4 / math.PI
	return ((point + 1) / 2 * f64(u32(1) << tile.level) - {f64(tile.x), f64(tile.y)}) * QUADS
}

// The parent tile.
tile_parent :: proc(tile: Tile) -> Tile {
	assert(tile.level > 0)
	return {tile.face, tile.level - 1, tile.x / 2, tile.y / 2}
}

// Mean sample spacing in meters.
level_spacing :: proc(level: u8) -> f64 {
	FACE_WIDTH :: 10_007_543 // a quarter of the Earth's circumference
	return FACE_WIDTH / f64(QUADS) / f64(u32(1) << level)
}
