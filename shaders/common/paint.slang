/*
Procedural markings for runways and taxiways: lines, stripes and characters, evaluated analytically per pixel instead of using textures.
*/
module paint;

// Fraction of the pixel footprint `size` around `x` between `low` and `high`.
public float between(float x, float size, float low, float high) {
	return saturate((min(x + size / 2, high) - max(x - size / 2, low)) / size);
}

public float box(float2 at, float2 size, float2 low, float2 high) {
	return between(at.x, size.x, low.x, high.x) * between(at.y, size.y, low.y, high.y);
}

// The same for periodic stripes of the given width and period, starting at 0.
public float stripes(float x, float size, float width, float period) {
	float2 ends  = float2(x - size / 2, x + size / 2);
	float2 whole = floor(ends / period);
	float2 paint = whole * width + min(ends - whole * period, width); // integral of the paint coverage from 0 to each end
	return saturate((paint.y - paint.x) / size);
}

// Stroke font: polylines in a box of 3 x 9 m. -1 starts a new stroke.
static const float2 UP = float2(-1, -1);
static const int    LETTER_POINTS = 12;
static const float2 LETTERS[36][LETTER_POINTS] = {
	{ {0.4,1.4}, {0.4,7.6}, {1.1,8.6}, {1.9,8.6}, {2.6,7.6}, {2.6,1.4}, {1.9,0.4}, {1.1,0.4}, {0.4,1.4}, UP, UP, UP }, // 0
	{ {0.7,7.3}, {1.6,8.6}, {1.6,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {0.4,7.0}, {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,6.2}, {0.4,1.6}, {0.4,0.4}, {2.6,0.4}, UP, UP, UP },
	{ {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.6}, {1.8,4.7}, {2.6,3.8}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, UP },
	{ {2.0,0.4}, {2.0,8.6}, {0.4,2.7}, {2.7,2.7}, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {2.5,8.6}, {0.5,8.6}, {0.5,4.9}, {1.1,5.5}, {1.9,5.5}, {2.6,4.6}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, UP, UP },
	{ {2.4,8.6}, {1.5,8.2}, {0.4,5.6}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,4.1}, {1.9,5.0}, {1.1,5.0}, {0.4,4.1}, UP },
	{ {0.4,8.6}, {2.6,8.6}, {1.2,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {1.1,4.7}, {0.4,5.6}, {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.6}, {0.4,3.6}, {0.4,1.3}, {1.5,0.4}, {2.6,1.3}, {2.6,3.6} }, // 8, with a closed lower loop
	{ {0.6,0.4}, {1.5,0.8}, {2.6,3.4}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,4.9}, {1.1,4.0}, {1.9,4.0}, {2.6,4.9}, UP },
	{ {0.3,0.4}, {1.5,8.6}, {2.7,0.4}, UP, {0.8,3.2}, {2.2,3.2}, UP, UP, UP, UP, UP, UP }, // A
	{ {0.4,4.7}, {0.4,8.6}, {1.9,8.6}, {2.5,7.6}, {2.5,5.5}, {1.8,4.7}, {0.4,4.7}, {0.4,0.4}, {1.9,0.4}, {2.6,1.4}, {2.6,3.8}, {1.8,4.7} }, // B
	{ {2.6,6.9}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,2.1}, UP, UP }, // C
	{ {0.4,0.4}, {0.4,8.6}, {1.7,8.6}, {2.6,7.4}, {2.6,1.6}, {1.7,0.4}, {0.4,0.4}, UP, UP, UP, UP, UP }, // D
	{ {2.6,8.6}, {0.4,8.6}, {0.4,0.4}, {2.6,0.4}, UP, {0.4,4.7}, {2.1,4.7}, UP, UP, UP, UP, UP }, // E
	{ {2.6,8.6}, {0.4,8.6}, {0.4,0.4}, UP, {0.4,4.7}, {2.1,4.7}, UP, UP, UP, UP, UP, UP }, // F
	{ {2.6,7.2}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,4.3}, {1.6,4.3}, UP }, // G
	{ {0.4,0.4}, {0.4,8.6}, UP, {0.4,4.6}, {2.6,4.6}, UP, {2.6,8.6}, {2.6,0.4}, UP, UP, UP, UP }, // H
	{ {1.5,0.4}, {1.5,8.6}, UP, UP, UP, UP, UP, UP, UP, UP, UP, UP }, // I
	{ {2.6,8.6}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, {0.4,2.2}, UP, UP, UP, UP, UP, UP }, // J
	{ {0.4,0.4}, {0.4,8.6}, UP, {2.6,8.6}, {0.4,3.8}, UP, {1.1,5.3}, {2.6,0.4}, UP, UP, UP, UP }, // K
	{ {0.4,8.6}, {0.4,0.4}, {2.6,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP }, // L
	{ {0.3,0.4}, {0.4,8.6}, {1.5,4.2}, {2.6,8.6}, {2.7,0.4}, UP, UP, UP, UP, UP, UP, UP }, // M
	{ {0.4,0.4}, {0.4,8.6}, {2.6,0.4}, {2.6,8.6}, UP, UP, UP, UP, UP, UP, UP, UP }, // N
	{ {0.4,1.4}, {0.4,7.6}, {1.1,8.6}, {1.9,8.6}, {2.6,7.6}, {2.6,1.4}, {1.9,0.4}, {1.1,0.4}, {0.4,1.4}, UP, UP, UP }, // O
	{ {0.4,0.4}, {0.4,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.3}, {1.9,4.4}, {0.4,4.4}, UP, UP, UP, UP, UP }, // P
	{ {0.4,1.4}, {0.4,7.6}, {1.1,8.6}, {1.9,8.6}, {2.6,7.6}, {2.6,1.4}, {1.9,0.4}, {1.1,0.4}, {0.4,1.4}, UP, {1.7,2.2}, {2.7,0.2} }, // Q
	{ {0.4,0.4}, {0.4,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.4}, {1.9,4.5}, {0.4,4.5}, UP, {1.4,4.5}, {2.6,0.4}, UP, UP }, // R
	{ {2.6,7.1}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,5.8}, {2.6,3.4}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, {0.4,2.0} }, // S
	{ {0.3,8.6}, {2.7,8.6}, UP, {1.5,8.6}, {1.5,0.4}, UP, UP, UP, UP, UP, UP, UP }, // T
	{ {0.4,8.6}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,8.6}, UP, UP, UP, UP, UP, UP }, // U
	{ {0.3,8.6}, {1.5,0.4}, {2.7,8.6}, UP, UP, UP, UP, UP, UP, UP, UP, UP }, // V
	{ {0.2,8.6}, {0.8,0.4}, {1.5,5.2}, {2.2,0.4}, {2.8,8.6}, UP, UP, UP, UP, UP, UP, UP }, // W
	{ {0.3,0.4}, {2.7,8.6}, UP, {0.3,8.6}, {2.7,0.4}, UP, UP, UP, UP, UP, UP, UP }, // X
	{ {0.3,8.6}, {1.5,4.6}, {2.7,8.6}, UP, {1.5,4.6}, {1.5,0.4}, UP, UP, UP, UP, UP, UP }, // Y
	{ {0.4,8.6}, {2.6,8.6}, {0.4,0.4}, {2.6,0.4}, UP, UP, UP, UP, UP, UP, UP, UP }, // Z
};

public int letter_index(uint c) {
	return c >= '0' && c <= '9' ? int(c - '0') : c >= 'A' && c <= 'Z' ? int(c - 'A') + 10 : -1;
}

public float line_distance(float2 at, float2 a, float2 b) {
	float2 along = b - a;
	return length(at - a - along * saturate(dot(at - a, along) / dot(along, along)));
}

// `at` is relative to the lower left corner of the glyph.
public float letter(float2 at, float2 size, int index) {
	if (index < 0 || any(at < -size) || any(at > float2(3, 9) + size)) { return 0; }
	const float THICK = 0.8;
	float2 nearest = 100; // separate distances for x and y, as the pixel footprint is anisotropic
	float  distance = 100;
	for (int i = 0; i + 1 < LETTER_POINTS; i++) {
		float2 a = LETTERS[index][i], b = LETTERS[index][i + 1];
		if (a.x < 0 || b.x < 0) { continue; }
		distance = min(distance, line_distance(at, a, b));
	}
	if (index == 8) { distance = min(distance, line_distance(at, float2(2.6, 3.6), float2(0.4, 5.6))); }
	// Antialiased over about one pixel. Weighted towards the width, as most strokes are parallel to the runway.
	float pixel = clamp(size.x * 0.8 + size.y * 0.2, 0.01, 3);
	return saturate(0.5 + (THICK / 2 - distance) / pixel) * min(1, THICK / pixel * 1.2);
}
