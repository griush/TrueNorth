/*
A runway with its markings, as the ICAO wants them. There is no image: every pixel calculates which lines and numbers it's
on, so they are sharp from any distance.

The hard part is that a pixel far away covers many meters of runway, a lot more along it than across. Only checking its
middle would make lines flicker. So we calculate which part of the pixel is painted: for rectangles that is exact.
*/
import frame;
import exposure;
import atmosphere;
import noise;
import screen;
import ground_material;
import ground_color;
import road_surface;

// Must match runways.odin.
struct Runway_Point {
	float3 position;
	float  along;
};

struct Runway_Constants {
	Frame_Constants *frame;
	Runway_Point    *points;
	float3           center;
	float3           across;
	float3           up;
	float            half_width;
	float            length;
	float2           displaced;
	uint2            names;
	uint             surface;
	uint             layer;
	float2           other_start;     // x is along, and y across
	float2           other_direction;
	float2           other_size;
	Road_Tile       *pavement; // what is next to it, or null. See pavement_for_runway.
};
[[vk::push_constant]] ConstantBuffer<Runway_Constants> constants;

// As in airports/airports.odin.
static const float SLOPE_WIDTH = 12, SLOPE_DROP = 0.6;
static const uint  SLOPES = 0, SURFACE = 1, CROSSING = 2;
static const uint  ASPHALT = 0, CONCRETE = 1, GRASS = 2, GRAVEL = 3;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // to the camera
	float2 at       : AT;       // meters: x is across, y is along from end 0
};

// Between every two points are 3 rectangles: the slope on the left, the runway, and the slope on the right.
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	uint2 corner = square_corner(index);
	uint  column = index / 6 % 3 + corner.x;
	Runway_Point point = constants.points[index / 18 + corner.y];

	float side    = column < 2 ? -1 : 1;
	bool  outside = column == 0 || column == 3;
	float across  = side * (constants.half_width + (outside ? SLOPE_WIDTH : 0));

	Varyings output;
	output.relative = constants.center + point.position + constants.across * across - constants.up * (outside ? SLOPE_DROP : 0);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	// Closer to the camera, but only for the depth test. Far away the terrain is coarse, and would stick through.
	output.position.z *= 1.003;
	output.at = float2(across, point.along);
	return output;
}

// Which part of a pixel is between `low` and `high`, if it covers `size` around `x`.
float between(float x, float size, float low, float high) {
	return saturate((min(x + size / 2, high) - max(x - size / 2, low)) / size);
}

float box(float2 at, float2 size, float2 low, float2 high) {
	return between(at.x, size.x, low.x, high.x) * between(at.y, size.y, low.y, high.y);
}

// The same for stripes of `width`, one every `period`, the first starting at 0.
float stripes(float x, float size, float width, float period) {
	float2 ends  = float2(x - size / 2, x + size / 2);
	float2 whole = floor(ends / period);
	float2 paint = whole * width + min(ends - whole * period, width); // how much paint there is from 0 to each end
	return saturate((paint.y - paint.x) / size);
}

// Letters are lines from point to point, in a box of 3 by 9 m. -1 lifts the pen.
static const float2 UP = float2(-1, -1);
static const int    LETTER_POINTS = 12;
static const float2 LETTERS[13][LETTER_POINTS] = {
	{ {0.4,1.4}, {0.4,7.6}, {1.1,8.6}, {1.9,8.6}, {2.6,7.6}, {2.6,1.4}, {1.9,0.4}, {1.1,0.4}, {0.4,1.4}, UP, UP, UP }, // 0
	{ {0.7,7.3}, {1.6,8.6}, {1.6,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {0.4,7.0}, {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,6.2}, {0.4,1.6}, {0.4,0.4}, {2.6,0.4}, UP, UP, UP },
	{ {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.6}, {1.8,4.7}, {2.6,3.8}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, UP },
	{ {2.0,0.4}, {2.0,8.6}, {0.4,2.7}, {2.7,2.7}, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {2.5,8.6}, {0.5,8.6}, {0.5,4.9}, {1.1,5.5}, {1.9,5.5}, {2.6,4.6}, {2.6,1.3}, {1.9,0.4}, {1.1,0.4}, {0.4,1.3}, UP, UP },
	{ {2.4,8.6}, {1.5,8.2}, {0.4,5.6}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,4.1}, {1.9,5.0}, {1.1,5.0}, {0.4,4.1}, UP },
	{ {0.4,8.6}, {2.6,8.6}, {1.2,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP },
	{ {1.1,4.7}, {0.4,5.6}, {0.4,7.7}, {1.1,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.6}, {0.4,3.6}, {0.4,1.3}, {1.5,0.4}, {2.6,1.3}, {2.6,3.6} }, // 8, closed below
	{ {0.6,0.4}, {1.5,0.8}, {2.6,3.4}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,4.9}, {1.1,4.0}, {1.9,4.0}, {2.6,4.9}, UP },
	{ {0.4,8.6}, {0.4,0.4}, {2.6,0.4}, UP, UP, UP, UP, UP, UP, UP, UP, UP }, // L
	{ {0.4,0.4}, {0.4,8.6}, {1.9,8.6}, {2.6,7.7}, {2.6,5.4}, {1.9,4.5}, {0.4,4.5}, UP, {1.4,4.5}, {2.6,0.4}, UP, UP }, // R
	{ {2.6,6.9}, {2.6,7.7}, {1.9,8.6}, {1.1,8.6}, {0.4,7.7}, {0.4,1.3}, {1.1,0.4}, {1.9,0.4}, {2.6,1.3}, {2.6,2.1}, UP, UP }, // C
};

int letter_index(uint c) {
	if (c >= '0' && c <= '9') { return int(c - '0'); }
	return c == 'L' ? 10 : c == 'R' ? 11 : c == 'C' ? 12 : -1;
}

float line_distance(float2 at, float2 a, float2 b) {
	float2 along = b - a;
	return length(at - a - along * saturate(dot(at - a, along) / dot(along, along)));
}

// `at` is from the bottom left corner of the letter.
float letter(float2 at, float2 size, int index) {
	if (index < 0 || any(at < -size) || any(at > float2(3, 9) + size)) { return 0; }
	const float THICK = 0.8;
	float2 nearest = 100; // how far away, separately for x and y as a pixel is not square
	float  distance = 100;
	for (int i = 0; i + 1 < LETTER_POINTS; i++) {
		float2 a = LETTERS[index][i], b = LETTERS[index][i + 1];
		if (a.x < 0 || b.x < 0) { continue; }
		distance = min(distance, line_distance(at, a, b));
	}
	if (index == 8) { distance = min(distance, line_distance(at, float2(2.6, 3.6), float2(0.4, 5.6))); }
	// Smooth over about a pixel. Letters are mostly made of lines along the runway, so its width counts most.
	float pixel = clamp(size.x * 0.8 + size.y * 0.2, 0.01, 3);
	return saturate(0.5 + (THICK / 2 - distance) / pixel) * min(1, THICK / pixel * 1.2);
}

// The markings for whoever lands or starts at one end. `at.y` is from there, and `at.x` to the right.
float end_markings(float2 at, float2 size, float displaced, uint name) {
	float width = constants.half_width * 2, long = constants.length;
	float x = abs(at.x);
	float paint = 0;

	if (displaced > 0) {
		// Arrows up to where landing is allowed, and a line there.
		paint = box(at, size, float2(-constants.half_width, displaced - 1.8), float2(constants.half_width, displaced));
		float from_line = displaced - 10 - at.y; // 0 at the tip of the last arrow
		if (at.y > 0 && from_line > 0 && at.y > fmod(displaced - 10, 60)) {
			float y    = fmod(from_line, 60);
			float head = y < 10 ? between(x, size.x, 0, y * 0.22) : between(x, size.x, 0, 0.45) * between(y, size.y, 10, 32);
			paint = max(paint, head);
		}
	}
	float y = at.y - displaced; // from here on, from the threshold

	// Stripes for the threshold: more of them on wide runways, so that you know how wide it is.
	int   count  = width >= 60 ? 8 : width >= 45 ? 6 : width >= 30 ? 4 : width >= 23 ? 3 : 2; // on each side
	float period = min(3.6, (constants.half_width - 1.5) / count);
	float keys   = stripes(x - period / 4, size.x, period / 2, period) * between(x, size.x, 0, period * count);
	paint = max(paint, keys * between(y, size.y, 6, 36));

	// The number, and closer to the threshold the letter for airports with parallel runways.
	float scale = clamp(width / 30, 0.6, 1.5);
	uint3 c     = uint3(name, name >> 8, name >> 16) & 0xFF;
	bool  two   = c.y >= '0' && c.y <= '9';
	uint  side  = two ? c.z : c.y; // L, R or C
	float2 p    = float2(at.x, y - 48) / scale, s = size / scale;
	if (side != 0) {
		paint = max(paint, letter(p - float2(-1.5, 0), s, letter_index(side)));
		p.y -= 15;
	}
	if (two) {
		paint = max(paint, letter(p - float2(-3.75, 0), s, letter_index(c.x)));
		paint = max(paint, letter(p - float2(0.75, 0),  s, letter_index(c.y)));
	} else {
		paint = max(paint, letter(p - float2(-1.5, 0), s, letter_index(c.x)));
	}

	// Where to aim for when landing, and how far you are when you touch the ground.
	float landing = long - displaced;
	if (landing > 800 && width >= 20) {
		float aim   = landing >= 2400 ? 400 : landing >= 1200 ? 300 : 250;
		float inner = width * 0.2, thick = clamp(width * 0.2, 4, 10);
		paint = max(paint, between(x, size.x, inner, inner + thick) * between(y, size.y, aim, aim + (landing >= 1200 ? 50 : 35)));
		if (landing >= 1500 && width >= 40) {
			// 3 stripes at 150 m, then 2, then 1.
			for (int i = 1; i <= (landing >= 2400 ? 6 : 4); i++) {
				float start = i * 150;
				if (abs(start - aim) < 60 || y < start - size.y || y > start + 23 + size.y) { continue; }
				int bars = i <= 1 ? 3 : i <= 4 ? 2 : 1;
				paint = max(paint, stripes(x - inner, size.x, 1.8, 3.3) * between(x, size.x, inner, inner + 3.3 * bars - 0.75) * between(y, size.y, start, start + 22.5));
			}
		}
	}
	return paint;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 at   = input.at;
	float2 size = max(abs(ddx(at)) + abs(ddy(at)), 0.005); // of this pixel on the runway, in meters
	float  half_width = constants.half_width, long = constants.length;
	bool   paved = constants.surface <= CONCRETE;

	// See Runway_Layer in runways.odin. The slopes continue a bit below the surface, so that there is no gap.
	float outside = max(max(-at.y, at.y - long), abs(at.x) - half_width);
	if (constants.layer == SLOPES ? outside < -1 - size.x : outside > 0) { discard; }
	if (constants.layer == CROSSING) {
		float2 from   = at.yx - constants.other_start;
		float  along  = dot(from, constants.other_direction);
		float  across = from.x * constants.other_direction.y - from.y * constants.other_direction.x;
		if (along < 0 || along > constants.other_size.x || abs(across) > constants.other_size.y) { discard; }
	}

	float patches = ground_noise(f, input.relative, 256);
	float spots   = ground_noise(f, input.relative, 16);

	float3 color;
	switch (constants.surface) {
	case ASPHALT:  color = float3(0.062, 0.062, 0.065); break;
	case CONCRETE: color = float3(0.23, 0.22, 0.2);     break;
	case GRASS:    color = float3(0.085, 0.12, 0.034);  break; // mowed, so brighter than what is around it
	case GRAVEL:   color = float3(0.2, 0.18, 0.15);     break;
	default:       color = float3(0.17, 0.125, 0.08);   break;
	}
	color *= 1 + patches * 0.12 + spots * (paved ? 0.06 : 0.15);

	float from_start = at.y - constants.displaced.x, from_end = long - constants.displaced.y - at.y;
	if (paved) {
		// Tires leave rubber where planes touch the ground, mostly on long runways.
		float busy   = smoothstep(1000, 2500, long);
		float middle = exp(-at.x * at.x / 40);
		float touch  = smoothstep(100, 300, from_start) * smoothstep(900, 500, from_start) + smoothstep(100, 300, from_end) * smoothstep(900, 500, from_end);
		color *= 1 - 0.5 * busy * middle * saturate(touch);

		float paint = 0;
		// Center line: 30 m, and 20 m nothing, from after the numbers.
		float first = 90;
		float line  = half_width >= 20 ? 0.9 : 0.45;
		if (from_start > first && from_end > first) {
			paint = between(at.x, size.x, -line / 2, line / 2) * stripes(from_start - first, size.y, 30, 50);
		}
		// Lines at the edges, on runways that are wide enough to need them.
		if (half_width >= 11 && constants.layer != CROSSING) {
			paint = max(paint, between(abs(at.x), size.x, half_width - 0.5 - line, half_width - 0.5) * between(at.y, size.y, 0, long));
		}
		paint = max(paint, end_markings(at, size, constants.displaced.x, constants.names.x));
		paint = max(paint, end_markings(float2(-at.x, long - at.y), size, constants.displaced.y, constants.names.y));

		float worn = 0.85 + 0.15 * spots;
		color = lerp(color, float3(0.62, 0.62, 0.6), saturate(paint * worn));
	} else {
		// White boards along the edges, every 60 m.
		float board = between(abs(at.x), size.x, half_width - 1, half_width - 0.2) * stripes(at.y, size.y, 3, 60);
		color = lerp(color, float3(0.6, 0.6, 0.58), board);
	}

	// The slope next to it is grass, like most of what is around it.
	bool slope = constants.layer == SLOPES;
	if (slope) { color = float3(0.072, 0.078, 0.039) * (1 + patches * 0.1); }

	const float QUAD = 19.09; // m, see ground_material.slang
	const uint  MATERIALS[5] = { ASPHALTS, ASPHALTS, GRASSES, STONES, SOIL };
	Ground_Sample s = sample_material(f, slope ? GRASSES : MATERIALS[min(constants.surface, 4)], 0, at / QUAD, ddx(at) / QUAD, ddy(at) / QUAD);
	// From the middle of the slope on, the terrain is higher. There our grass ends, a bit more ragged than a straight line.
	if (slope && outside > SLOPE_WIDTH / 2 * (0.55 + 0.45 * saturate(s.height + spots * 0.5))) discard;
	float3 along  = cross(constants.up, constants.across);
	float3 normal = normalize(constants.up - constants.across * s.slope.x - along * s.slope.y);

	Surface surface = { color * s.color, normal, constants.surface <= CONCRETE ? 0.55 : 0.9, slope ? 0 : 1 };
	if (slope && constants.pavement != nullptr) {
		const float QUADS = 256;
		float size = long + 2 * (SLOPE_WIDTH + 2); // of its square map
		Ground_Place on;
		on.relative = input.relative;
		on.origin   = 0;
		on.at       = at / QUAD;
		on.dx       = ddx(at) / QUAD;
		on.dy       = ddy(at) / QUAD;
		on.axis_x   = constants.across;
		on.axis_y   = along;
		on.up       = constants.up;
		on.patches  = ground_noise(f, input.relative, 1024);
		float water = 0;
		Paved_Here paved = paved_at(constants.pavement, (at + float2(size / 2, SLOPE_WIDTH + 2)) / size * QUADS, ddx(at) / size * QUADS, ddy(at) / size * QUADS, 0);
		add_roads(f, paved, constants.up, on, surface, water, 0);
	}
	float4 light = surface_light(f, surface, input.relative);
	return stored(f, through_air(air_until(f, input.relative), light));
}
