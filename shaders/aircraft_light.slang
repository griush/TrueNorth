/*
A lamp on the outside of an aircraft, such as a position or landing light, as a sprite. See aircraft_lights.odin.
*/
import frame;
import exposure;
import atmosphere;
import screen;
import lamps;
import spot;
import numbers;

// Must match aircraft_lights.odin.
struct Aircraft_Light_Constants {
	Frame_Constants *frame;
	float2           sector;   // middle and half width, radians clockwise from the nose
	float4           rotation; // of the aircraft
	float3           position; // camera-relative
	uint             beam;     // 1 if it has a beam instead of a sector
	float3           candela;
	float3           forward, right; // of the beam, as in `Beam`
	float2           spread;
};
[[vk::push_constant]] ConstantBuffer<Aircraft_Light_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float2 corner   : CORNER; // -1 to 1
	nointerpolation float3 color : COLOR;
};

// Relative intensity at an angle above or below the horizontal plane of the aircraft, in degrees: the minimum of 14 CFR 25.1393 for position lights.
float vertical(float angle) {
	static const float ANGLES[8] = { 0, 5, 10, 15, 20, 30, 40, 90 };
	static const float PARTS[8]  = { 1, 0.9, 0.8, 0.7, 0.5, 0.3, 0.1, 0.05 };
	for (int i = 1; i < 8; i++) {
		if (angle <= ANGLES[i]) return lerp(PARTS[i - 1], PARTS[i], (angle - ANGLES[i - 1]) / (ANGLES[i] - ANGLES[i - 1]));
	}
	return PARTS[7];
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Frame_Constants *f = constants.frame;
	float  distance = length(constants.position);
	float4 back     = float4(-constants.rotation.xyz, constants.rotation.w);
	float3 to_us    = rotate(back, -constants.position / distance); // in the axes of the aircraft: right, forward, up
	float  shine;

	if (constants.beam != 0) {
		// The lens also scatters a bit, so the lamp is visible from the side.
		const float SCATTERED = 0.0005;
		shine = max(beam_part(constants.forward, constants.right, constants.spread, -constants.position), SCATTERED * smoothstep(-0.1, 0.3, -dot(constants.position / distance, constants.forward)));
	} else {
		// It fades beyond the edges of the sector. 14 CFR 25.1395 allows position lights 10 cd from 10 degrees beyond them, and 1 cd from 20 degrees.
		const float EDGE = radians(7);
		float around = atan2(to_us.x, to_us.y) - constants.sector.x;
		around      -= 2 * PI * round(around / (2 * PI));
		float beyond = max(abs(around) - constants.sector.y, 0) / EDGE;
		shine        = exp(-beyond * beyond) * vertical(degrees(asin(clamp(abs(to_us.z), 0, 1))));
	}

	Varyings output;
	output.corner   = float2(square_corner(index)) * 2 - 1;
	output.position = asfloat(0x7FC00000); // NaN, discarded by the rasterizer
	output.color    = 0;
	if (shine < 1e-4) return output;

	const float LAMP = 0.05; // m
	Spot   spot      = spot_at(f, distance, LAMP);
	float3 candela   = constants.candela * shine;
	float  day       = smoothstep(-0.1, 0.05, dot(rotate(constants.rotation, float3(0, 0, 1)), f->sun_direction));
	output.color     = candela * lerp(close_light(candela, distance), 1, day) * CANDELA / spot.area * air_until(f, constants.position).transmitted;
	// In front of its lens. Doesn't affect the screen position.
	float3 relative     = constants.position * max(1 - 0.05 / distance, 0.5);
	output.position     = mul(f->camera, float4(relative, 1));
	output.position.xy += output.corner * spot.size * 2 / f->screen_size * output.position.w;
	return output;
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	return float4(stored(constants.frame, input.color * spot_shape(input.corner)), 0);
}
