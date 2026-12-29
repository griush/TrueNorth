/*
Painted markings on taxiways, aprons and parking lots: centerlines, holding positions, stand numbers and parking spaces. As for roads, a uniform grid contains the markings near each
cell, so only a few are tested per pixel. See markings.odin.
*/
module markings;

import arcs;
import paint;

// Must match markings.odin.
static const int  GRID = 128;
static const int  QUADS_PER_SQUARE = 2;
static const uint LINE = 0, HOLD_RUNWAY = 1, HOLD_ILS = 2, HOLD_INTERMEDIATE = 3, STOP = 4, TEXT = 5, SPACES = 6;

struct Marking {
	float4 ends; // m. End points of an arc for lines. For other types, left and right end as seen from the approach direction.
	float  bend;
	uint   kind;
	uint2  text; // 8 characters. For spaces, see `spaces_at`.
};

public struct Markings_Grid {
	Marking *markings;
	uint    *lists; // 16 bits per entry
	uint     starts[GRID * GRID + 1];
};

// Wheelchair symbol, within -1 to 1.
float wheelchair(float2 p, float size) {
	const float THICK = 0.11;
	float wheel = p.x > -0.1 && p.y > 0.02 ? 1 : abs(length(p - float2(-0.1, -0.35)) - 0.45); // open towards the seat
	float frame = min(line_distance(p, float2(-0.15, 0.4), float2(-0.1, -0.1)), min(line_distance(p, float2(-0.1, -0.1), float2(0.35, -0.12)), line_distance(p, float2(0.35, -0.12), float2(0.6, -0.7))));
	float away  = min(min(wheel, frame) - THICK, length(p - float2(-0.18, 0.72)) - 0.16);
	return saturate(0.5 - away / size);
}

/*
A row of parking spaces, separated by lines. `bend` is its depth, text.x the offset of the back along the row, and text.y the number of spaces, with their
use in the upper half. Accessible ones have a blue square with a symbol. Returns the coverage of white and blue paint.
*/
float2 spaces_at(Marking m, float2 p, float2 step_x, float2 step_y) {
	const float LINE_WIDTH = 0.1, SQUARE = 0.75; // m, the latter is half the size
	float2 along   = m.ends.zw - m.ends.xy;
	float  wide    = max(length(along), 0.01);
	along         /= wide;
	float2 forward = float2(-along.y, along.x);
	float2 q       = float2(dot(p - m.ends.xy, along), dot(p - m.ends.xy, forward));
	float2 size    = max(float2(abs(dot(along, step_x)) + abs(dot(along, step_y)), abs(dot(forward, step_x)) + abs(dot(forward, step_y))), 0.01);
	float  lean    = asfloat(m.text.x) / m.bend;
	float  x       = q.x - lean * q.y;
	if (q.y < -size.y || q.y > m.bend + size.y || x < -size.x - LINE_WIDTH || x > wide + size.x + LINE_WIDTH) return 0;
	float  pitch   = wide / max(m.text.y & 0xFFFF, 1);
	float  width   = LINE_WIDTH * sqrt(1 + lean * lean), across = size.x + abs(lean) * size.y;
	float2 paint   = 0;
	paint.x = stripes(x + width / 2, across, width, pitch) * between(q.y, size.y, 0, m.bend) * between(x, across, -width, wide + width);
	if ((m.text.y >> 16) == 1) {
		// Towards the aisle, upright as seen from there.
		float2 middle = float2(x - (floor(x / pitch) + 0.5) * pitch, q.y - m.bend * 0.45);
		paint.y  = box(middle, size, -SQUARE, SQUARE);
		paint.x  = max(paint.x, wheelchair(middle / (SQUARE * 0.85), max(size.x, size.y) / (SQUARE * 0.85)) * paint.y);
		paint.y -= min(paint.x, paint.y);
	}
	return paint;
}

/*
x is the yellow paint coverage, y the coverage of the black outline, which improves contrast on concrete, and z and w are white and blue paint. `at` is in quads, `p` in meters, and the
steps are the pixel footprint in meters.
*/
public float4 markings_at(Markings_Grid *grid, float2 at, float2 p, float2 step_x, float2 step_y) {
	const float FURTHEST = 1.5; // m per pixel. Lines have a width of 15 cm, and are not visible beyond this.
	float pixel = min(length(step_x), length(step_y));
	int2  square = int2(floor(at / QUADS_PER_SQUARE));
	if (pixel > FURTHEST || any(square < 0) || any(square >= GRID)) return 0;
	uint first = grid->starts[square.y * GRID + square.x], end = grid->starts[square.y * GRID + square.x + 1];

	float  paint = 0, dark = 0;
	float2 spaces = 0;
	for (uint i = first; i < end; i++) {
		Marking m = grid->markings[grid->lists[i / 2] >> (i % 2 * 16) & 0xFFFF];
		if (m.kind == LINE) {
			const float HALF = 0.075;
			On_Road on   = on_arc(p, m.ends, m.bend);
			float   size = max(abs(dot(on.outward, step_x)) + abs(dot(on.outward, step_y)), 0.01);
			paint = max(paint, between(on.across, size, -HALF, HALF));
			dark  = max(dark, between(on.across, size, -3 * HALF, 3 * HALF));
			continue;
		}
		if (m.kind == SPACES) {
			spaces = max(spaces, spaces_at(m, p, step_x, step_y));
			continue;
		}
		float2 along   = m.ends.zw - m.ends.xy;
		float  wide    = max(length(along), 0.01);
		along         /= wide;
		float2 forward = float2(-along.y, along.x);
		float2 q       = float2(dot(p - m.ends.xy, along), dot(p - m.ends.xy, forward));
		float2 size    = max(float2(abs(dot(along, step_x)) + abs(dot(along, step_y)), abs(dot(forward, step_x)) + abs(dot(forward, step_y))), 0.01);
		if (any(q < -size - 0.3) || q.x > wide + size.x + 0.3 || q.y > 3 + size.y) continue;
		float across = between(q.x, size.x, 0, wide), here = 0, around = 0;
		switch (m.kind) {
		case HOLD_RUNWAY:
			// Solid lines on the holding side, and dashed lines on the runway side.
			here   = across * (between(q.y, size.y, 0, 0.3) + between(q.y, size.y, 0.6, 0.9)
			       + stripes(q.x, size.x, 0.9, 1.8) * (between(q.y, size.y, 1.2, 1.5) + between(q.y, size.y, 1.8, 2.1)));
			around = across * between(q.y, size.y, -0.15, 2.25);
			break;
		case HOLD_ILS:
			here = across * (between(q.y, size.y, 0, 0.3) + between(q.y, size.y, 0.9, 1.2)
			     + (stripes(q.x, size.x, 0.3, 3) + stripes(q.x - 0.6, size.x, 0.3, 3)) * between(q.y, size.y, 0.3, 0.9));
			around = across * between(q.y, size.y, -0.15, 1.35);
			break;
		case HOLD_INTERMEDIATE:
			here   = across * stripes(q.x, size.x, 0.9, 1.8) * between(q.y, size.y, 0, 0.3);
			around = across * between(q.y, size.y, -0.15, 0.45);
			break;
		case STOP:
			here = across * between(q.y, size.y, 0, 0.3);
			break;
		default:
			// Glyph box of 3 x 9, with a spacing of 0.7.
			uint count = m.text.x == 0 ? 0 : m.text.y == 0 ? firstbithigh(m.text.x) / 8 + 1 : firstbithigh(m.text.y) / 8 + 5;
			float scale = wide / (count * 3.7);
			int   n     = int(floor(q.x / scale / 3.7));
			if (n < 0 || n >= int(count)) break;
			uint c = m.text[n / 4] >> (n % 4 * 8) & 0xFF;
			here   = letter(float2(q.x / scale - n * 3.7, q.y / scale), size / scale, letter_index(c));
			break;
		}
		paint = max(paint, here);
		dark  = max(dark, max(around, here));
	}
	float seen = saturate(3 - pixel * 3 / FURTHEST);
	return saturate(float4(paint, dark, spaces)) * seen;
}
