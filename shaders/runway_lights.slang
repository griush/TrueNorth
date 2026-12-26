/*
The lights of runways. Unlike street lamps, they shine in a direction, and often with another color to each side. See airports/lights.odin.
*/
import frame;
import exposure;
import atmosphere;
import screen;
import lamps;
import spot;

// These must match runways.odin.
struct Runway_Light {
	float3 position; // relative to the center of the runway
	uint   kind;
	float  candela;
	float  angle;    // radians
};

struct Runway_Light_Constants {
	Frame_Constants *frame;
	Runway_Light    *lights;
	float3           center; // of the runway, relative to the camera
	float3           along;
	float3           up;
};
[[vk::push_constant]] ConstantBuffer<Runway_Light_Constants> constants;

// As in airports/lights.odin.
static const uint EDGE = 0, FLUSH = 1, PAPI = 2;
// What the colored glass lets through of a white lamp: none, white, yellow, red, green, blue.
static const float3 COLORS[6] = { float3(0), float3(1, 0.88, 0.7), float3(1, 0.5, 0.05), float3(1, 0.03, 0.015), float3(0.03, 0.8, 0.3), float3(0.03, 0.1, 1) };

struct Varyings {
	float4 position : SV_Position;
	float2 corner   : CORNER; // -1 to 1
	nointerpolation float3 color : COLOR;
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	Runway_Light light = constants.lights[index / 6];
	float3 relative    = constants.center + light.position;
	float  distance    = length(relative);
	float3 to_us       = -relative / distance;
	uint   kind        = light.kind & 0xFF;

	// The color for who comes from this side, and how well the light points to us.
	float  toward = -dot(to_us, constants.along); // 1 if we come from end 0
	float3 color  = COLORS[light.kind >> (toward > 0 ? 8 : 16) & 0xFF];
	float  high   = dot(to_us, constants.up);     // sine of the angle above the horizon
	float  front  = abs(toward) / sqrt(max(1 - high * high, 1e-6));
	float  sun    = dot(constants.up, f->sun_direction);
	float  shine, on = smoothstep(0.08, 0.03, sun); // 5 to 2 degrees above the horizon
	if (kind == PAPI) {
		// Two beams, white above and red below. Between them are only 3 minutes of arc, or 1 m from 1 km away.
		const float HALF_CHANGE = 0.00044; // radians
		float above = asin(clamp(high, -1, 1));
		if (color.r > 0) color = lerp(COLORS[3], COLORS[1], smoothstep(-HALF_CHANGE, HALF_CHANGE, above - light.angle));
		shine = smoothstep(0.93, 0.985, front) * smoothstep(0.35, 0.15, above) * lerp(35, 1, smoothstep(0.1, -0.05, sun)); // by day it needs a lot more
		on    = 1;
	} else {
		bool  strong = light.candela > 200;
		float side   = kind == FLUSH ? 0.02 : strong ? 0.08 : 0.7; // small ones shine to all sides
		shine = lerp(side, 1, smoothstep(0.8, 0.98, front)) * lerp(1, 0.15, smoothstep(0.15, 0.5, high));
	}

	Varyings output;
	output.corner   = float2(square_corner(index)) * 2 - 1;
	output.position = asfloat(0x7FC00000); // then the GPU skips it
	output.color    = 0;
	if (on * shine * color.r + on * shine * color.b == 0) return output;

	const float LAMP = 0.12; // m
	Spot spot = spot_at(f, distance, LAMP);
	float3 candela      = color * light.candela * shine * on;
	output.color        = candela * close_light(candela, distance) * CANDELA / spot.area * air_until(f, relative).transmitted;
	// A bit closer to us, as far away the terrain isn't exact. This doesn't change where it is on the screen.
	output.position     = mul(f->camera, float4(relative * 0.998, 1));
	output.position.xy += output.corner * spot.size * 2 / f->screen_size * output.position.w;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * spot_shape(input.corner)), 0);
}
