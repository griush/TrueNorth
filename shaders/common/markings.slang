/*
What is painted on taxiways and aprons: yellow lines to follow, lines to wait at, and the numbers of stands. As for roads, a grid of squares says
which of them are close, so a pixel only has to look at a few. See markings.odin.
*/
module markings;

import arcs;
import paint;

// These must match markings.odin.
static const int  GRID = 128;
static const int  QUADS_PER_SQUARE = 2;
static const uint LINE = 0, HOLD_RUNWAY = 1, HOLD_ILS = 2, HOLD_INTERMEDIATE = 3, STOP = 4, TEXT = 5;

struct Marking {
	float4 ends; // m. An arc for lines. The others go from left to right, for whoever comes to them.
	float  bend;
	uint   kind;
	uint2  text; // 8 letters
};

public struct Markings_Grid {
	Marking *markings;
	uint    *lists; // 16 bits for each
	uint     starts[GRID * GRID + 1];
};

/*
x is how much of the pixel has paint, and y the same for the black around it, which makes it easier to see on concrete. `at` is in quads, `p` in
meters, and the steps are how many meters it is to the next pixel.
*/
public float2 markings_at(Markings_Grid *grid, float2 at, float2 p, float2 step_x, float2 step_y) {
	const float FURTHEST = 1.5; // m per pixel. Lines have 15 cm, so there is nothing left to see.
	float pixel = min(length(step_x), length(step_y));
	int2  square = int2(floor(at / QUADS_PER_SQUARE));
	if (pixel > FURTHEST || any(square < 0) || any(square >= GRID)) return 0;
	uint first = grid->starts[square.y * GRID + square.x], end = grid->starts[square.y * GRID + square.x + 1];

	float paint = 0, dark = 0;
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
			// Solid lines on our side, and dashed ones on the side of the runway: whoever comes from there may go on.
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
			// Each letter has a box of 3 by 9, and 0.7 to the next one.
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
	return saturate(float2(paint, dark)) * seen;
}
