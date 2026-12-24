/*
Two maps of the clouds, seen from above. They repeat, and only the part around the camera counts. So when it moves, everything
that is still in reach stays where it is in the texture, and we only have to renew a few rows per frame.
*/
import frame;
import bindless;
import cloud_field;
import numbers;
import screen;

[[vk::push_constant]] ConstantBuffer<Only_Frame> constants;

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

// The place on the endless map that is closest to the camera, for one on the repeating map. Relative to the camera.
float2 nearest(float2 place, float size) {
	float2 from = place - constants.frame->clouds->place;
	return from - size * round(from / size);
}

// ---- Where the clouds are

static const float THERMAL_SPACING = 1800; // m, as in weather/thermals.odin

// The same random numbers as `thermal_in` in weather/thermals.odin, so that every cumulus is on top of a thermal.
float thermal_random(int2 square, int seed) {
	uint h = uint(square.x) * 0x8DA6B343u + uint(square.y) * 0xD8163841u + uint(seed) * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h = (h ^ (h >> 12)) * 0x297A2D39u;
	return ((h ^ (h >> 15)) & 0xFFFFFF) / 16777216.0;
}

float2 cumulus(Clouds *c, float2 from, float patches, float cover) {
	float2 p      = c->in_square + from;
	int2   square = int2(floor(p / THERMAL_SPACING));
	float  middle = 0, tall = 0, sum = 1e-4;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			int2  s    = square + int2(x, y);
			int2  id   = c->square + s;
			float now  = c->lives + thermal_random(id, 0);
			int   life = int(now) * 3;
			// The cloud grows while the thermal is alive, and then dissolves.
			float strength = sin(frac(now) * PI) * (0.4 + 0.6 * thermal_random(id, life + 1));
			float2 center  = (float2(s) + 0.2 + 0.6 * float2(thermal_random(id, life + 2), thermal_random(id, life + 3))) * THERMAL_SPACING;

			float radius = 1550 * sqrt(cover) * (0.35 + 0.85 * strength) * patches * smoothstep(0, 0.15, strength);
			if (radius < 60) continue;
			float2 away = (p - center) / radius;
			float  here = 1 - dot(away, away);
			if (here <= 0) continue;
			middle = max(middle, here);
			// Large clouds are also tall.
			tall += here * saturate(radius / 1100) * (0.6 + 0.4 * strength);
			sum  += here;
		}
	}
	// With a lot of clouds, the space between them fills up as well.
	float between = saturate((cover - 0.65) / 0.35);
	return float2(max(middle, between), lerp(tall / sum, 0.8, between));
}

// Mixes the 4 closest cells.
Cloud_Cell weather_at(Clouds *c, float2 place) {
	float2 p    = place / (CLOUD_WRAP / CLOUD_CELLS) - 0.5;
	int2   low  = int2(floor(p));
	float2 part = smoothstep(0, 1, p - low);
	Cloud_Cell sum = {};
	for (int i = 0; i < 4; i++) {
		int2  o      = int2(i & 1, i >> 1), at = (low + o) & (CLOUD_CELLS - 1);
		float weight = (o.x == 1 ? part.x : 1 - part.x) * (o.y == 1 ? part.y : 1 - part.y);
		Cloud_Cell cell = c->cells[at.y * CLOUD_CELLS + at.x];
		sum.cover     += cell.cover     * weight;
		sum.thickness += cell.thickness * weight;
		sum.layered   += cell.layered   * weight;
		sum.flat      += cell.flat      * weight;
	}
	return sum;
}

[shader("fragment")]
float4 map_fragment(Screen_Varyings input) : SV_Target {
	Clouds *c    = constants.frame->clouds;
	float2 place = input.uv * CLOUD_WRAP;
	float2 from  = nearest(place, CLOUD_WRAP);

	// Large areas with more or with less, so that not the whole world is the same.
	float large = shape_noise(c, float3(place / 8, 700), 0) * 0.6 + shape_noise(c, float3(place / 16, 2900), 0) * 0.4;
	float small = shape_noise(c, float3(place / 2.5, 1500), 0) * 0.65 + shape_noise(c, float3(place, 3500), 0) * 0.35;
	Cloud_Cell here = weather_at(c, place);
	float2 result = cumulus(c, from, lerp(0.55, 1.45, smoothstep(0.35, 0.75, large)), here.cover);
	if (here.flat > 0) {
		// Flat rolls, close together.
		float amount = small * 0.75 + large * 0.35 - lerp(0.85, 0.12, here.cover);
		result = lerp(result, float2(saturate(amount * 3), 0.55 + 0.45 * saturate(amount * 2)), here.flat);
	}
	if (here.layered > 0) {
		// One gray layer, with holes only when there is little of it.
		float amount = large * 0.8 + small * 0.3 - lerp(0.75, -0.6, here.cover);
		result = lerp(result, float2(saturate(amount * 1.6), 0.7 + 0.3 * small), here.layered);
	}
	result.y *= here.thickness / c->thickness;
	float end = smoothstep(CLOUD_REACH, CLOUD_REACH * 0.5, length(from));
	return float4(result.x * end, result.y, 0, 1);
}

// ---- Their shadows: how much sunlight comes out at the bottom

[shader("fragment")]
float4 shadow_fragment(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	Clouds *c     = f->clouds;
	float2  place = c->place + nearest(input.uv * SHADOW_WIDTH, SHADOW_WIDTH);
	float3  sun   = float3(dot(f->sun_direction, f->east), dot(f->sun_direction, f->north), dot(f->sun_direction, f->local_up));
	float   slope = max(sun.z, 0.05);

	const int STEPS = 14;
	float step  = c->thickness / STEPS;
	float water = 0;
	for (int i = 0; i < STEPS; i++) {
		float  above = (i + 0.5) * step;
		float2 at    = place + sun.xy / slope * above;
		water += cloud_density(c, at, c->base + above, cloud_map(c, at), 60, false);
	}
	// Water drops mostly send light onwards, so more gets through than you would think.
	return float4(exp(-water * step / slope * EXTINCTION * 0.25), 0, 0, 1);
}
