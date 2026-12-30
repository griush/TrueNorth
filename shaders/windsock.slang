/*
Windsock: a fabric cone on a mast, with a rigid ring that rotates with the wind. See windsocks.odin.

The fabric is modeled as a chain of segments that are lifted progressively from the ring, so the extended length indicates the wind speed: 3 knots for
each of the five bands.
*/
import frame;
import exposure;
import atmosphere;
import shadow;
import noise;
import lamps;
import numbers;

// Must match windsocks.odin.
struct Windsock_Constants {
	Frame_Constants *frame;
	float3 base; // camera-relative
	float3 up;
	float3 along;
	float  lift;
	float  phase;
	uint   shadow;
	uint   lit;    // illuminated at night
};
[[vk::push_constant]] ConstantBuffer<Windsock_Constants> constants;

static const int   PIECES = 28, SIDES = 20;      // segments of the fabric
static const int   RING_PIECES = 20, RING_SIDES = 6;
static const int   MAST_SIDES = 12;
static const float LENGTH = 3.7, WIDE = 0.45, NARROW = 0.24; // m. The last two are the radii at both ends.
static const float HEIGHT = 6, FROM_MAST = 0.62; // m, position of the ring center
static const float TURN = 6.2831853;
static const uint  CLOTH = 0, METAL = 1, PAINTED = 2, CONCRETE = 3;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE;
	float3 normal   : NORMAL;
	float2 at       : AT; // normalized length along the fabric, and angle around it
	nointerpolation uint kind : KIND;
};

struct Place { float3 at, normal; };

// Extension of the fabric at `s`: 1 is fully extended, 0 is limp.
float full(float s) { return 1 - smoothstep(-0.14, 0.14, s - constants.lift * 1.1); }

// Surface point at the length `s` and the given `angle`.
Place cloth(float s, float angle, float3 start, float3 along, float3 up) {
	float3 side = cross(along, up);
	float  t    = constants.phase, lift = min(constants.lift, 1.6);
	// Flutter, with an amplitude increasing towards the end, and with frequency and wave number increasing with wind speed.
	float  wild = 0.03 + 0.09 * lift;

	float3 middle = start, direction = along;
	float  steps  = s * PIECES, turned = 0;
	for (int i = 0; i <= int(ceil(steps)); i++) {
		float here = min(float(i), steps) / PIECES;
		float down = 1.48 * (1 - full(here)) + 0.05 + wild * here * sin(4.5 * here - t * 0.83 + 1);
		turned     = wild * 1.8 * here * sin(5.5 * here - t) + 0.05 * sin(t * 0.13) * (1 - 0.6 * saturate(lift));
		direction  = (along * cos(turned) + side * sin(turned)) * cos(down) - up * sin(down);
		if (i > 0) middle += direction * (min(1, steps - (i - 1)) / PIECES * LENGTH);
	}

	float3 right = side * cos(turned) - along * sin(turned);
	float3 top   = cross(right, direction);
	// Collapsed cross-section with folds at low wind speed.
	float  open  = lerp(1, full(s), smoothstep(0, 0.12, s));
	float2 shape = float2(lerp(0.8, 1, open), lerp(0.3, 1, open)) * lerp(WIDE, NARROW, s);
	float  fold  = 1 + (1 - open) * 0.16 * sin(3 * angle + 5 * s) + 0.025 * smoothstep(0, 0.2, s) * sin(4 * angle + 9 * s - t * 1.7);
	float2 around = float2(cos(angle), sin(angle));
	Place place;
	place.at     = middle + (right * around.x * shape.x + top * around.y * shape.y) * fold;
	place.normal = normalize(right * around.x / shape.x + top * around.y / shape.y + direction * (WIDE - NARROW) / LENGTH / shape.y);
	return place;
}

// Point on a torus with this radius.
Place ring(float2 turn, float radius, float thick, float3 center, float3 right, float3 up) {
	float3 out_ = right * cos(turn.x) + up * sin(turn.x);
	Place place;
	place.normal = out_ * cos(turn.y) + cross(right, up) * sin(turn.y);
	place.at     = center + out_ * radius + place.normal * thick;
	return place;
}

Varyings place(uint index) {
	const uint2 CORNERS[6] = { uint2(0, 0), uint2(1, 0), uint2(1, 1), uint2(0, 0), uint2(1, 1), uint2(0, 1) };
	uint2  corner = CORNERS[index % 6];
	int    square = index / 6;
	float3 up = constants.up, along = constants.along, side = cross(along, up);
	float3 start = constants.base + up * HEIGHT + along * FROM_MAST;

	Varyings output;
	Place p;
	output.at = 0;
	if (square < PIECES * SIDES) {
		float2 at = float2(square / SIDES + corner.x, square % SIDES + corner.y) / float2(PIECES, SIDES);
		p = cloth(at.x, at.y * TURN, start, along, up);
		output.at   = at;
		output.kind = CLOTH;
	} else if ((square -= PIECES * SIDES) < 2 * RING_PIECES * RING_SIDES) {
		// The ring at the opening, and the smaller bearing ring around the mast.
		bool   first = square < RING_PIECES * RING_SIDES;
		square      %= RING_PIECES * RING_SIDES;
		float2 at    = float2(square / RING_SIDES + corner.x, square % RING_SIDES + corner.y) / float2(RING_PIECES, RING_SIDES) * TURN;
		if (first) p = ring(at, WIDE + 0.005, 0.016, start, side, up);
		else       p = ring(at, 0.075, 0.035, constants.base + up * (HEIGHT + 0.02), side, along);
		output.kind  = METAL;
	} else {
		square -= 2 * RING_PIECES * RING_SIDES;
		// Base, base cap, mast, and the two arms of the ring.
		int    part  = square / MAST_SIDES;
		float  angle = (square % MAST_SIDES + corner.y) * TURN / MAST_SIDES;
		if (part < 3) {
			float3 out_   = side * cos(angle) + along * sin(angle);
			float  radius = part == 0 ? 0.35 : part == 1 ? lerp(0.35, 0, corner.x) : lerp(0.075, 0.045, corner.x);
			float  high   = part == 0 ? lerp(-0.5, 0.2, corner.x) : part == 1 ? 0.2 : lerp(0.1, HEIGHT + 0.12, corner.x);
			p.at        = constants.base + out_ * radius + up * high;
			p.normal    = part == 1 ? up : out_;
			output.at   = float2(high, 0);
			output.kind = part < 2 ? CONCRETE : PAINTED;
		} else {
			int    which = square % MAST_SIDES / 6; // six sides per part
			float  turn  = (square % 6 + corner.y) * TURN / 6;
			float3 from  = constants.base + up * (HEIGHT + 0.02), to = start + up * (which == 0 ? WIDE : -WIDE);
			float3 way   = normalize(to - from);
			float3 out_  = side * cos(turn) + cross(way, side) * sin(turn);
			p.at        = lerp(from, to, corner.x) + out_ * 0.014;
			p.normal    = out_;
			output.kind = METAL;
		}
	}
	output.relative = p.at;
	output.normal   = p.normal;
	return output;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Varyings output = place(index);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	return output;
}

[shader("vertex")]
float4 shadow_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return near_shadow_position(constants.frame, constants.shadow, place(index).relative);
}

[shader("fragment")]
void shadow_fragment() {}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float3 normal = normalize(input.normal);
	bool   inside = dot(normal, input.relative) > 0; // inner surface
	if (inside) normal = -normal;

	const float3 RED = float3(0.62, 0.035, 0.02), WHITE = float3(0.72, 0.71, 0.68);
	float3 color, through = 0;
	switch (input.kind) {
	case CLOTH: {
		float band = input.at.x * 5, size = max(fwidth(band), 1e-4);
		// Bands in alternating colors, red at both ends, with antialiased seams that are darker due to the overlap.
		float red  = 0;
		for (int i = 0; i < 5; i += 2) red += saturate((min(band + size / 2, i + 1) - max(band - size / 2, i)) / size);
		color      = lerp(WHITE, RED, saturate(red));
		float seam = abs(band - round(band)) * LENGTH / 5; // m
		color     *= 1 - 0.25 * smoothstep(0.03, 0.015, seam) * saturate(0.06 / (size * LENGTH / 5));
		// Bleaching by sunlight, and dirt at the bottom.
		color      = lerp(color, dot(color, 1.0 / 3), 0.08) * (1 - 0.12 * saturate(-sin(input.at.y * TURN)));
		through    = color * 0.45;
		// Wrinkles, mostly longitudinal, and stronger where the fabric is limp.
		float  near_  = saturate(1.5 - length(input.relative) / 40);
		float  empty  = 1 - full(input.at.x);
		float  turn   = input.at.y * TURN;
		float  bumps  = cos(7 * turn + 9 * sin(5 * input.at.x + turn)) * 0.5 + cos(13 * turn - 21 * input.at.x + 2 * sin(3 * turn)) * 0.35
			+ cos(60 * input.at.x + 3 * sin(4 * turn)) * 0.4 * smoothstep(0.12, 0.02, seam);
		normal = normalize(normal + cross(normal, constants.up + constants.along * 0.5) * bumps * (0.1 + 0.2 * empty) * near_);
		if (inside) color *= 0.6; // less light in the interior
		break;
	}
	case METAL:    color = float3(0.5, 0.51, 0.52); break; // weathered zinc
	case PAINTED:  color = float3(0.6, 0.6, 0.58) * (input.at.x < 0.9 ? 0.85 : 1); break;
	default:       color = float3(0.27, 0.26, 0.24); break;
	}
	float4 light;
	if (input.kind == CLOTH) {
		light = surface_light(f, color, input.relative, normal, through);
	} else {
		Surface surface = { color, normal, 0.4, 1, 0, 1 }; // paint
		if (input.kind == METAL)    { surface.roughness = 0.5; surface.metalness = 1; }
		if (input.kind == CONCRETE) { surface.roughness = 0.85; }
		light = surface_light(f, surface, input.relative);
	}
	if (constants.lit != 0) {
		// Four lamps at the ring, with intensity decreasing towards the end. As they are static, the reflected light is added directly.
		float lux = 30 * lamps_on(f, constants.up, 0.3);
		if (input.kind == CLOTH)        light.rgb += color * lux / (1 + 6 * input.at.x) * CANDELA / PI;
		else if (input.kind == PAINTED) light.rgb += color * lux * 0.3 * smoothstep(3, HEIGHT, input.at.x) * CANDELA / PI;
	}
	return stored(f, through_air(air_until(f, input.relative), light));
}
