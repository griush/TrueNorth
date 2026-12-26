module lamps;

import frame;

// In our units, a surface that gets all sunlight from space has 1. That is about 128,000 lux, so this is what one candela per m² is.
public static const float CANDELA = 1.0 / 128000;

// From 0 to 1: lamps turn on when it gets dark, but not all at the same moment.
public float lamps_on(Frame_Constants *f, float3 up, float random) {
	float late = lerp(0.02, -0.035, random); // from 1 degree above the horizon to 2 below it
	return smoothstep(late + 0.004, late - 0.004, dot(up, f->sun_direction));
}
