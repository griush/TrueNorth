/*
Runway surface with ICAO markings, evaluated analytically per pixel instead of using textures.

At a distance the pixel footprint is strongly anisotropic, and covers many meters along the runway. To prevent aliasing, the paint coverage of the
footprint is computed, which is exact for rectangles.
*/
import frame;
import exposure;
import atmosphere;
import noise;
import screen;
import ground_material;
import ground_color;
import road_surface;
import asphalt;
import paint;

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
	float2           other_start;     // x is longitudinal, and y lateral
	float2           other_direction;
	float2           other_size;
	Road_Tile       *pavement; // adjacent pavement, or null. See pavement_for_runway.
};
[[vk::push_constant]] ConstantBuffer<Runway_Constants> constants;

// As in airports/airports.odin.
static const float SLOPE_WIDTH = 12, SLOPE_DROP = 0.6;
static const uint  SLOPES = 0, SURFACE = 1, CROSSING = 2;
static const uint  ASPHALT = 0, CONCRETE = 1, GRASS = 2, GRAVEL = 3;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // camera-relative
	float2 at       : AT;       // m: x is lateral, y is longitudinal from end 0
};

// Three quads per segment: left slope, runway, and right slope.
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
	// Depth bias, as coarse distant terrain would intersect the runway.
	output.position.z *= 1.003;
	output.at = float2(across, point.along);
	return output;
}

// Markings for one runway direction. `at.y` is the distance from its end, and `at.x` is positive to the right.
float end_markings(float2 at, float2 size, float displaced, uint name) {
	float width = constants.half_width * 2, long = constants.length;
	float x = abs(at.x);
	float paint = 0;

	if (displaced > 0) {
		// Displaced threshold: arrows, and the threshold line.
		paint = box(at, size, float2(-constants.half_width, displaced - 1.8), float2(constants.half_width, displaced));
		float from_line = displaced - 10 - at.y; // 0 at the tip of the last arrow
		if (at.y > 0 && from_line > 0 && at.y > fmod(displaced - 10, 60)) {
			float y    = fmod(from_line, 60);
			float head = y < 10 ? between(x, size.x, 0, y * 0.22) : between(x, size.x, 0, 0.45) * between(y, size.y, 10, 32);
			paint = max(paint, head);
		}
	}
	float y = at.y - displaced; // relative to the threshold

	// Threshold stripes. Their number depends on the runway width.
	int   count  = width >= 60 ? 8 : width >= 45 ? 6 : width >= 30 ? 4 : width >= 23 ? 3 : 2; // per side
	float period = min(3.6, (constants.half_width - 1.5) / count);
	float keys   = stripes(x - period / 4, size.x, period / 2, period) * between(x, size.x, 0, period * count);
	paint = max(paint, keys * between(y, size.y, 6, 36));

	// Runway number, preceded by the letter for parallel runways.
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

	// Aiming point and touchdown zone markings.
	float landing = long - displaced;
	if (landing > 800 && width >= 20) {
		float aim   = landing >= 2400 ? 400 : landing >= 1200 ? 300 : 250;
		float inner = width * 0.2, thick = clamp(width * 0.2, 4, 10);
		paint = max(paint, between(x, size.x, inner, inner + thick) * between(y, size.y, aim, aim + (landing >= 1200 ? 50 : 35)));
		if (landing >= 1500 && width >= 40) {
			// 3 stripes at 150 m, followed by 2, and 1.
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
	float2 size = max(abs(ddx(at)) + abs(ddy(at)), 0.005); // m, pixel footprint on the runway
	float  half_width = constants.half_width, long = constants.length;
	bool   paved = constants.surface <= CONCRETE;

	// See Runway_Layer in runways.odin. The slopes extend below the surface, to prevent gaps.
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

	float age     = asphalt_age(ground_noise(f, input.relative, 1024));

	float3 color;
	switch (constants.surface) {
	case ASPHALT:  color = asphalt_color(age);          break;
	case CONCRETE: color = float3(0.23, 0.22, 0.2);     break;
	case GRASS:    color = float3(0.085, 0.12, 0.034);  break; // mowed, therefore brighter than the surroundings
	case GRAVEL:   color = float3(0.2, 0.18, 0.15);     break;
	default:       color = float3(0.17, 0.125, 0.08);   break;
	}
	color *= 1 + patches * 0.12 + spots * (paved ? 0.06 : 0.15);

	float from_start = at.y - constants.displaced.x, from_end = long - constants.displaced.y - at.y;
	if (paved) {
		// Rubber deposits in the touchdown zone, mostly on long runways.
		float busy   = smoothstep(1000, 2500, long);
		float middle = exp(-at.x * at.x / 40);
		float touch  = smoothstep(100, 300, from_start) * smoothstep(900, 500, from_start) + smoothstep(100, 300, from_end) * smoothstep(900, 500, from_end);
		color *= 1 - 0.5 * busy * middle * saturate(touch);

		float paint = 0;
		// Centerline: 30 m stripes with 20 m gaps, after the numbers.
		float first = 90;
		float line  = half_width >= 20 ? 0.9 : 0.45;
		if (from_start > first && from_end > first) {
			paint = between(at.x, size.x, -line / 2, line / 2) * stripes(from_start - first, size.y, 30, 50);
		}
		// Side stripes, on wide runways only.
		if (half_width >= 11 && constants.layer != CROSSING) {
			paint = max(paint, between(abs(at.x), size.x, half_width - 0.5 - line, half_width - 0.5) * between(at.y, size.y, 0, long));
		}
		paint = max(paint, end_markings(at, size, constants.displaced.x, constants.names.x));
		paint = max(paint, end_markings(float2(-at.x, long - at.y), size, constants.displaced.y, constants.names.y));

		float worn = 0.85 + 0.15 * spots;
		color = lerp(color, float3(0.62, 0.62, 0.6), saturate(paint * worn));
	} else {
		// White edge markers, every 60 m.
		float board = between(abs(at.x), size.x, half_width - 1, half_width - 0.2) * stripes(at.y, size.y, 3, 60);
		color = lerp(color, float3(0.6, 0.6, 0.58), board);
	}

	// Grass on the slopes, similar to the surroundings.
	bool slope = constants.layer == SLOPES;
	if (slope) { color = float3(0.072, 0.078, 0.039) * (1 + patches * 0.1); }

	const float QUAD = 19.09; // m, see ground_material.slang
	const uint  MATERIALS[5] = { ASPHALTS, ASPHALTS, GRASSES, STONES, SOIL };
	Ground_Sample s;
	uint  material = slope ? GRASSES : MATERIALS[min(constants.surface, 4)];
	float shine    = paved && !slope ? 1 : material_shine(material);
	if (paved && !slope) {
		Asphalt a = asphalt_at(f, age, 0, at / QUAD, ddx(at) / QUAD, ddy(at) / QUAD);
		s = { a.color, a.slope * (constants.surface == CONCRETE ? 0.5 : 1), 0.5, float3(a.occlusion, a.roughness, 0) };
	} else {
		s = sample_material(f, material, 0, at / QUAD, ddx(at) / QUAD, ddy(at) / QUAD);
	}
	// Beyond the center of the slope the terrain is on top. The transition is irregular.
	if (slope && outside > SLOPE_WIDTH / 2 * (0.55 + 0.45 * saturate(s.height + spots * 0.5))) discard;
	float3 along  = cross(constants.up, constants.across);
	float3 normal = normalize(constants.up - constants.across * s.slope.x - along * s.slope.y);

	color *= s.color;
	Surface surface = { paved && !slope ? color : diffuse_part(color, shine), normal, s.orm.y, shine, s.orm.z, s.orm.x };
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
