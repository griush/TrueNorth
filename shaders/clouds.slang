/*
Volumetric clouds by ray marching: the density field is sampled along each view ray, with a secondary march towards the light at each sample for
the incident radiance.

The cost is reduced by temporal upsampling:

	1. march:  1 of every 16 screen pixels per frame, which is 1 of 4 at half resolution, in a rotating pattern.
	2. gather: at half resolution, reprojects the history and blends in the new samples.
	3. show:   upsamples and composites the result.

The start of each ray is jittered, which replaces banding by noise. The noise is removed by the accumulation in pass 2.
*/
import lamps;
import frame;
import exposure;
import bindless;
import atmosphere;
import cloud_field;
import numbers;
import screen;

struct Cloud_Constants {
	Frame_Constants *frame;
	uint   depth;       // scene depth
	uint   light;       // cloud radiance: input of pass 2 from pass 1, and of pass 3 from pass 2
	uint   distances;   // x is the cloud distance, and y the scene distance
	uint   last_light;  // history
	uint   last_distances;
	uint2  size;        // of the render target
	uint2  turn;        // index of the pixel within its 2 x 2 block in this frame
	float  keep;        // history weight, 0 if invalid
	uint   number;      // frame index
};
[[vk::push_constant]] ConstantBuffer<Cloud_Constants> constants;

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

static const float FAR = 1e9; // m, distance value for the sky

// Limits distances for averaging. Clouds seen from space are actually far away.
float not_too_far(Frame_Constants *f, float distance) { return min(distance, max(200000, f->height * 4)); }

/*
The TAA jitter is not applied to the clouds, as repeated resampling of the history would blur them. The cloud pixel at `uv` therefore corresponds to
`uv + f->shift` in the scene. In these functions `uv` refers to the scene.
*/
float3 view_through(Frame_Constants *f, float2 uv) {
	return f->forward + f->right * (uv.x * 2 - 1) + f->up * (1 - uv.y * 2);
}

// Distance of the scene geometry. `length` is that of `view_through`.
float scene_distance(Frame_Constants *f, float2 uv, float length) {
	float depth = sample_texture_mipmap(constants.depth, Sampler.Nearest_Clamp, uv, 0).x;
	return depth > 0 ? min(f->near / depth * length, FAR) : FAR;
}

// ---- 1

// The interval of the ray below this height. Empty if x is larger than y.
float2 below(Frame_Constants *f, float slope, float height) {
	// camera height + slope * t + curve * t² = height
	float curve = max((1 - slope * slope) / (2 * (EARTH_RADIUS + f->height)), 1e-12);
	float c     = f->height - height;
	float root  = slope * slope - 4 * curve * c;
	if (root <= 0) return float2(1, 0);
	float q = -0.5 * (slope + (slope < 0 ? -1 : 1) * sqrt(root));
	float a = q / curve, b = c / (abs(q) < 1e-9 ? 1e-9 : q);
	return float2(min(a, b), max(a, b));
}

float phase(float angle, float g) { // Henyey-Greenstein phase function, with the asymmetry parameter g
	return (1 - g * g) / (4 * PI * pow(max(1 + g * g - 2 * g * angle, 1e-4), 1.5));
}

// Optical depth towards the light.
float water_towards(Clouds *c, float2 place, float height, float3 light, float blur) {
	const float STEPS[7] = { 18, 40, 80, 160, 320, 640, 1600 };
	float sum = 0, from = 0;
	for (int i = 0; i < 7; i++) {
		float  t  = from + STEPS[i] / 2;
		float2 at = place + light.xy * t;
		sum  += cloud_density(c, at, height + light.z * t, cloud_map(c, at), max(blur, STEPS[i] / 2), i < 2 && blur < 12) * STEPS[i];
		from += STEPS[i];
	}
	return sum * EXTINCTION;
}

/*
Approximation of multiple scattering by Magnus Wrenninge: a sum of octaves with decreasing radiance, extinction and anisotropy. Multiple scattering
is the reason for the high albedo of clouds.
*/
float scattered(float water, float angle) {
	float sum = 0, strength = 1.9, reach = 1, forwards = 1;
	for (int i = 0; i < 4; i++) {
		sum += strength * exp(-water * reach) * lerp(phase(angle, 0.8 * forwards), phase(angle, -0.25 * forwards), 0.35);
		strength *= 0.58;
		reach    *= 0.3;
		forwards *= 0.5;
	}
	return sum;
}

// Cirrus: a single thin layer of ice crystals.
float high_clouds(Clouds *c, float2 place, float blur) {
	if (c->high <= 0) return 0;
	float mipmap = log2(max(blur / 300, 1));
	float2 p     = place + c->high_moved;
	// Stretched along the wind direction.
	float2 along = c->high_wind, across = float2(-along.y, along.x);
	float2 s     = float2(dot(p, along) * 0.16, dot(p, across));
	float bend   = shape_noise(c, float3(p / 14, 400), mipmap - 4);
	s.y += bend * 3500;
	float large   = shape_noise(c, float3(p / 20, 2000), max(mipmap - 4, 0));
	float threads = shape_noise(c, float3(s / 3, 900), max(mipmap - 1, 0)) * 0.6 + shape_noise(c, float3(s / 0.9, 3100), mipmap) * 0.4;
	float amount  = saturate((large * 0.75 + threads * 0.65 - lerp(1.0, 0.45, c->high)) * 2.2);
	return amount * amount * 0.9;
}

struct Planet_View {
	float3 light;
	float  left, distance;
};

// Global clouds, for views from space: a single layer without volume.
Planet_View planet_seen(Frame_Constants *f, float3 direction, float behind) {
	Planet_View result = { 0, 1, 0 };
	const float LAYER = 4000; // m
	// Stretched space, as in the atmosphere, in which the Earth is a sphere.
	float3 stretched = stretch(direction);
	float  scale     = length(stretched);
	stretched /= scale;
	float  b    = f->stretched_radius * dot(stretched, f->stretched_up);
	float  c    = (f->stretched_height - LAYER) * (f->stretched_radius + RADIUS + LAYER);
	float  root = b * b - c;
	if (root <= 0 || b >= 0 || c <= 0) return result;
	float  t = -b - sqrt(root);
	if (t / scale > behind * 1.001 + 100) return result;

	float3 at     = normalize(f->stretched_up * f->stretched_radius + stretched * t);
	float  blur   = t / scale * 0.0025;
	float2 clouds = planet_clouds(f, at, blur);
	clouds.x *= smoothstep(0, 0.08, sqrt(root) / (RADIUS + LAYER)); // fade at the limb
	if (clouds.x <= 0) return result;
	// Approximate shading from the height gradient, most visible at low sun elevations.
	float slope  = dot(at, f->sun_direction);
	float relief = clouds.y - planet_clouds(f, normalize(at + f->sun_direction * 0.0035), blur).y;
	float bright = saturate(slope + 0.02) * (1 + clamp(relief * 2.5, -0.5, 0.5) * (1 - 0.6 * saturate(slope)));
	float3 white = (sunlight_at(f, LAYER, at) * bright + skylight_at(f, LAYER, at)) * (0.72 / PI);
	result.left     = 1 - clouds.x * 0.94;
	result.light    = white * (1 - result.left);
	result.distance = t / scale;
	return result;
}

struct March {
	float4 light     : SV_Target0; // alpha is the transmittance
	float4 distances : SV_Target1;
};

[shader("fragment")]
March march_fragment(Screen_Varyings input) {
	Frame_Constants *f = constants.frame;
	Clouds *c = f->clouds;
	// Center of the half-resolution pixel that is sampled in this frame.
	int2   pixel  = int2(input.position.xy) * 2 + int2(constants.turn);
	float2 uv     = (float2(pixel) + 0.5) / (constants.size * 2);
	float3 view   = view_through(f, uv + f->shift);
	float  length_ = length(view);
	float3 direction = view / length_;
	float  behind = scene_distance(f, uv + f->shift, length_);
	float  slope  = dot(direction, f->local_up);

	March result;
	result.light     = float4(0, 0, 0, 1);
	result.distances = float4(FAR, behind, 0, 0);

	// The dominant light: the Sun, or the Moon after sunset at this height.
	float  middle   = c->base + c->thickness * 0.6;
	float  sun_up   = dot(f->sun_direction, f->local_up), moon_up = dot(f->moon_direction, f->local_up);
	float3 sunlight = sunlight_at(f, middle, sun_up), moonlight = f->moon_light * sunlight_at(f, middle, moon_up);
	bool   is_day   = sunlight.r > moonlight.r;
	float3 source   = is_day ? f->sun_direction : f->moon_direction;
	float  angle    = dot(direction, source);
	float3 to_light = float3(dot(source, f->east), dot(source, f->north), dot(source, f->local_up));
	// Jittered per frame, which prevents banding during camera rotation.
	float  random   = pixel_noise(float2(pixel) + 5.588238 * (constants.number % 64));

	float3 light = 0;
	float  left  = 1;                     // transmittance
	float  distances = 0, weights = 0;

	float2 under_top = below(f, slope, c->base + c->thickness), under_base = below(f, slope, c->base);
	bool   has_base  = under_base.x < under_base.y;
	float  start, end;
	if (has_base && under_base.x > 0) { // from above the cloud layer to its base
		start = max(under_top.x, 0);
		end   = under_base.x;
	} else {
		start = has_base ? max(under_base.y, 0) : max(under_top.x, 0);
		end   = under_top.y;
	}
	if (under_top.x >= under_top.y || c->cover <= 0) end = -1;
	end = min(end, min(behind, CLOUD_REACH));

	if (start < end) {
		float3 skylight = 0, below_light = 0;
		{
			float3 up = up_at(f, direction * start);
			sunlight   *= sun_left(f, direction * start).x;
			skylight    = skylight_at(f, c->base + c->thickness, up) / (2 * PI);
			below_light = (skylight_at(f, 0, up) + sunlight * max(sun_up, 0) * (1 - c->cover * 0.8)) * 0.25 / (2 * PI);
		}
		bool  dark   = sun_up < 0.1;
		float bright = 0;
		float thin   = c->thickness * 0.07 / max(abs(slope), 0.07); // smaller steps for thin layers
		float t      = start;
		bool  first  = true;
		for (int i = 0; i < 140; i++) {
			// Step size proportional to distance, with a limited number of steps.
			float size = min(max(clamp(6 + t * 0.12, 6, 55), t * 0.009), max(thin, 6)) * (1 + max(i - 60, 0) * 0.04);
			if (first) { t += size * random; first = false; }
			if (t >= end) break;

			float3 relative = direction * t;
			float  height   = altitude(f, relative);
			float2 place    = cloud_place(f, relative);
			float2 map      = cloud_map(c, place);
			if (map.x <= 0) { t += size * 2.5; continue; }

			float blur  = t * 0.0015;
			float water = cloud_density(c, place, height, map, blur, t < 40000);
			if (water > 0) {
				float dims  = water * EXTINCTION;
				float sun   = scattered(water_towards(c, place, height, to_light, blur), angle);
				float part  = saturate((height - c->base) / (c->thickness * map.y));
				// Reduced in-scattering at low depth (powder effect), which enhances surface detail.
				float powder = 1 - 0.45 * exp(-dims * 90) * saturate(0.6 - angle * 0.6);
				float3 around = lerp(below_light, skylight, saturate(0.25 + part * 0.75)) * (1 - 0.55 * saturate(map.x * 1.3) * (1 - part));
				float3 here   = (is_day ? sunlight : moonlight) * sun * powder + around;
				if (dark) {
					float city = city_light(f, relative, height, dot(up_at(f, relative), f->sun_direction));
					here += CITY_COLOR * city * (1 - part * 0.8) / (2 * PI); // city light from below, strongest at the base
				}
				// Analytical integral over the step, for constant density.
				float passes = exp(-dims * size);
				light     += left * (1 - passes) * here;
				distances += left * (1 - passes) * t;
				weights   += left * (1 - passes);
				left      *= passes;
				if (left < 0.01) break;
			}
			t += size;
		}
		left = saturate((left - 0.01) / 0.99);
	}

	// Cirrus is composited behind the other clouds, or in front of them if the camera is above it.
	const float HIGH = 9000;
	float high_t = f->height < HIGH ? below(f, slope, HIGH).y : (below(f, slope, HIGH).x < below(f, slope, HIGH).y ? below(f, slope, HIGH).x : -1);
	if (high_t > 0 && high_t < min(behind, CLOUD_REACH * 1.5) && c->high > 0) {
		float  thick  = high_clouds(c, cloud_place(f, direction * high_t), high_t * 0.0015 / max(abs(slope), 0.05)) * smoothstep(CLOUD_REACH * 1.5, CLOUD_REACH * 0.8, high_t);
		float  passes = exp(-thick / max(abs(slope), 0.25));
		float3 sun    = sunlight_at(f, HIGH, sun_up) * sun_left(f, direction * high_t).x, moon = f->moon_light * sunlight_at(f, HIGH, moon_up);
		float3 here   = sun * (phase(dot(direction, f->sun_direction), 0.7) * 0.6 + 0.045) + moon * 0.08 + skylight_at(f, HIGH, f->local_up) / (2 * PI);
		float3 high   = here * (1 - passes);
		bool   front  = f->height >= HIGH;
		light = front ? high + passes * light : light + left * high;
		float weight = (front ? 1 : left) * (1 - passes);
		distances += weight * high_t;
		weights   += weight;
		left      *= passes;
	}

	float visible = clouds_visible(f);
	if (visible < 1) {
		Planet_View planet = planet_seen(f, direction, behind);
		light      = lerp(planet.light, light, visible);
		left       = lerp(planet.left, left, visible);
		distances  = lerp(planet.distance * (1 - planet.left), distances, visible);
		weights    = lerp(1 - planet.left, weights, visible);
	}

	if (weights > 0) {
		float away = distances / weights;
		// Aerial perspective of the clouds. The background already includes it, so it is weighted by opacity.
		Air air = air_until(f, direction * max(away, 1));
		result.light       = float4(light * air.transmitted + air.light * (1 - left), left);
		result.distances.x = away;
	}
	return result;
}

// ---- 2

// Similarity of two pixels by depth, to separate the aircraft from the background.
float alike(float a, float b) { return exp(-3 * abs(log2(max(a, 1) / max(b, 1)))) + 1e-5; }

struct Same_Behind {
	float4 light;
	float  valid; // 0 if no sample was similar
};

// Bilateral upsampling: bilinear weights multiplied by depth similarity, which prevents halos around the aircraft.
Same_Behind same_behind(uint light, uint distances, float2 uv, float behind) {
	float2 size = float2(constants.size);
	float2 p    = uv * size - 0.5, corner = floor(p), part = p - corner;
	float4 sum  = 0;
	float  weights = 0, valid = 0;
	for (int i = 0; i < 4; i++) {
		float2 o    = float2(i & 1, i >> 1);
		float2 at   = (corner + o + 0.5) / size;
		float2 w    = lerp(1 - part, part, o);
		float  same = alike(sample_texture_mipmap(distances, Sampler.Nearest_Clamp, at, 0).y, behind);
		float  weight = (w.x * w.y + 1e-3) * same;
		sum     += sample_texture_mipmap(light, Sampler.Nearest_Clamp, at, 0) * weight;
		weights += weight;
		valid    = max(valid, same);
	}
	return { sum / weights, valid };
}

[shader("fragment")]
March gather_fragment(Screen_Varyings input) {
	Frame_Constants *f = constants.frame;
	int2   pixel  = int2(input.position.xy);
	int2   small  = int2(constants.size) / 2;
	float3 view   = view_through(f, input.uv + f->shift);
	float  behind = scene_distance(f, input.uv + f->shift, length(view));

	// Neighborhood of new samples.
	int2   middle = pixel / 2;
	bool   is_new = all(pixel - middle * 2 == int2(constants.turn));
	float4 sum = 0, mean = 0, square = 0;
	float  weights = 0, away = 0, sames = 0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			int2   at     = clamp(middle + int2(x, y), 0, small - 1);
			float2 uv     = (float2(at) + 0.5) / small;
			float4 light  = sample_texture_mipmap(constants.light, Sampler.Nearest_Clamp, uv, 0);
			float2 d      = sample_texture_mipmap(constants.distances, Sampler.Nearest_Clamp, uv, 0).xy;
			float2 from   = float2(at * 2 + int2(constants.turn) - pixel);
			float  weight = exp(-dot(from, from) * 0.5) * alike(d.y, behind);
			sum     += light * weight;
			away    += not_too_far(f, d.x) * weight;
			weights += weight;
			float same = alike(d.y, behind);
			mean    += light * same;
			square  += light * light * same;
			sames   += same;
		}
	}
	float4 now = sum / weights;
	away   /= weights;
	mean   /= sames;
	square /= sames;

	March result;
	result.light     = now;
	result.distances = float4(away, behind, 0, 0);
	if (constants.keep <= 0) return result;

	// Reprojection of the cloud position.
	float3 relative = normalize(view) * away + f->clouds->camera_moved;
	float4 position = mul(f->clouds->last_camera, float4(relative, 1));
	float2 uv       = position.xy / position.w * float2(0.5, -0.5) + 0.5;
	if (position.w <= 0 || any(uv < 0) || any(uv > 1)) return result;

	float4 before = sample_texture_mipmap(constants.last_light, Sampler.Linear_Clamp, uv, 0);
	float2 d      = sample_texture_mipmap(constants.last_distances, Sampler.Nearest_Clamp, uv, 0).xy;
	float  valid  = alike(d.y, behind);
	// History samples covered by the aircraft contain no clouds, and would cause an outline.
	if (abs(sample_texture_mipmap(constants.last_distances, Sampler.Linear_Clamp, uv, 0).y - behind) > behind * 0.02) {
		Same_Behind old = same_behind(constants.last_light, constants.last_distances, uv, behind);
		before = old.light;
		valid  = old.valid;
	}
	// Clips the history to the range of the neighborhood.
	float4 spread = sqrt(max(square - mean * mean, 0)) * 1.75 + abs(mean) * 0.03;
	before = clamp(before, min(mean - spread, now), max(mean + spread, now));

	float keep = constants.keep * valid;
	// Reduces the history weight during fast camera rotation, to prevent streaks.
	float speed = length((uv - input.uv) * constants.size); // px per frame
	if (is_new) keep *= 0.86; else keep = lerp(keep, 1, 0.5 * valid) * lerp(1, 0.8, saturate(speed / 8 - 0.1));
	result.light       = lerp(now, before, saturate(keep));
	result.distances.x = lerp(away, not_too_far(f, d.x), saturate(keep) * 0.5);
	return result;
}

// ---- 3

[shader("fragment")]
float4 show_fragment(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float2 uv = input.uv - f->shift; // in the cloud texture
	// Early out for pixels without clouds or depth discontinuities.
	float4 smooth = sample_texture_mipmap(constants.light, Sampler.Linear_Clamp, uv, 0);
	if (smooth.a > 0.9995) discard;
	float3 view   = view_through(f, input.uv);
	float  behind = scene_distance(f, input.uv, length(view));
	float  mean   = sample_texture_mipmap(constants.distances, Sampler.Linear_Clamp, uv, 0).y;
	if (abs(mean - behind) < behind * 0.02) return float4(stored(f, smooth.rgb / max(1 - smooth.a, 1e-5)), 1 - smooth.a);

	float4 cloud = same_behind(constants.light, constants.distances, uv, behind).light;
	float  solid = 1 - cloud.a;
	return float4(stored(f, cloud.rgb / max(solid, 1e-5)), solid);
}
