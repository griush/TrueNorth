module sea;

import frame;
import atmosphere;
import numbers;
import shadow;
import waves;
import noise;
import bindless;

static const float3 WATER = float3(0.012, 0.035, 0.06);
static const float3 LAKE  = float3(0.014, 0.034, 0.036); // and rivers: a bit greener

// Longitude and latitude of a point on the sea, in degrees relative to the camera.
public float2 map_offset(Frame_Constants *f, float3 relative) {
	float3 p     = relative + f->local_up * f->height; // from the point at sea level below the camera
	float  east  = dot(p, f->east);
	float  away  = dot(p, f->from_axis);
	float  start = f->axis_distance;

	float  now   = sqrt((start + away) * (start + away) + east * east);
	float  dx    = (2 * start * away + away * away + east * east) / (now + start); // now - start
	float  dy    = p.z * 1.00673949674;                                            // 1 / (1 - eccentricity²)
	return degrees(float2(
		atan2(east, start + away),
		atan2(f->cos_latitude * dy - f->sin_latitude * dx, f->normal_radius + f->cos_latitude * dx + f->sin_latitude * dy)));
}

/*
Where a line from the camera hits the sea, as a multiple of `direction`, or -1.

In stretched space the Earth is a sphere, and this is the usual quadratic equation a*t² + 2*b*t + c = 0.
`surface_term` is c, which is a difference of two huge numbers, so it comes from the CPU. Dividing by the root
instead of subtracting it also avoids losing precision.
*/
public float hit_sea(Frame_Constants *f, float3 direction) {
	float3 d = stretch(direction);

	// From space even that is not precise enough. There we use the point of the line that is closest to
	// the center of the Earth, and go back from it.
	if (f->stretched_height > TOP) {
		float  l       = length(d);
		float  slope   = dot(d / l, f->stretched_up);
		float3 closest = (f->stretched_up - d / l * slope) * f->stretched_radius;
		float  c       = length(closest);
		if (slope >= 0 || c > RADIUS) { return -1; }
		return (-f->stretched_radius * slope - sqrt((RADIUS - c) * (RADIUS + c))) / l;
	}

	float a = dot(d, d);
	float b = dot(d, f->stretched_up) * f->stretched_radius;
	float c = f->surface_term;
	float discriminant = b * b - a * c;
	if (discriminant < 0 || b >= 0 || c < 0) { return -1; }
	return c / (-b + sqrt(discriminant));
}

public struct Sea_Point {
	public float2 map;  // see `map_offset`
	public float  size; // of the pixel, in meters
};

/*
Where a pixel is on the map, and how large it is. Call this for every pixel, before deciding whether it's sea: ddx and ddy
are the difference with the neighboring pixel, which must have calculated the same.
*/
public Sea_Point sea_point(Frame_Constants *f, float3 relative) {
	Sea_Point point;
	point.map  = map_offset(f, relative);
	point.size = max(length(ddx(relative)), length(ddy(relative)));
	return point;
}

/*
What we see of water is a sum of two things:

	- Light from inside of it, `light_below`: the blue of deep water, or the bottom where it's shallow.
	- Its surface, `water_surface`: a mirror of the sky and the Sun, and foam. The surface also hides what is below it, by
	  `opacity`. Looking down it hides 2%, and at a shallow angle nearly everything.

The terrain draws the first, as it is the bottom of the sea. The second is on top: near the camera it's a separate surface with
real waves (shaders/sea_surface.slang), and far away the terrain draws both.
*/
public struct Water_Surface {
	public float3 light; // to multiply by the opacity
	public float  opacity;
};

// Colors that disappear in water, per meter: red first. That is why shallow water over sand is turquoise.
static const float3 ABSORBED = float3(0.5, 0.16, 0.16);
static const float3 SAND     = float3(0.26, 0.215, 0.145);

// `depth` is in meters, and `bottom` the color of the ground there. On a lake it gets murky.
public float3 light_below(Frame_Constants *f, float3 relative, float depth, float3 bottom, bool is_sea, Sea_Point point) {
	float3 up       = up_at(f, relative);
	float  slope    = dot(up, f->sun_direction);
	float3 sunlight = sunlight_at(f, 0, up) * sun_visible(f, relative) * max(slope, 0);
	float3 light    = (sunlight + skylight_at(f, 0, up)) / PI;

	float3 water  = is_sea ? WATER : LAKE;
	depth += max(point.size - 30, 0) * 0.02; // from far away, the few meters next to the coast are less than a pixel
	float3 passes = exp(-2 * depth * (is_sea ? ABSORBED : ABSORBED * 4)) * smoothstep(11, 5, depth);
	return lerp(water * 1.4, bottom, passes) * light;
}

public float3 sand() { return SAND; }

// The sky, looking in this direction from the water.
float3 mirrored_sky(Frame_Constants *f, float3 direction, float3 up, float3 skylight) {
	float  height = saturate(dot(direction, up));
	float2 uv     = float2(atan2(dot(direction, f->east), dot(direction, f->north)) / (2 * PI), clamp(sqrt(height), 0.01, 0.99));
	float3 mirror = sample_texture_mipmap(f->sea->mirror, Sampler.Linear_Repeat, uv, 0).rgb;
	return lerp(skylight / PI, mirror, f->sea->use_mirror);
}

/*
Foam seen from above is a net: walls of tiny bubbles around holes with clear water. To draw one, every square of a grid gets a point
at a random place. The walls are where the two closest points are equally far, and the holes are around the points. After `count` squares it
repeats.

x is how thick the foam is, from 0 in a hole to 1 on a wall. yz is how fast that changes to the east and north, for the light on it.
*/
float3 foam_net(float2 place, int count, float pixel) {
	const float AVERAGE = 0.45;
	float size    = float(FOAM_PERIOD) / count;
	float visible = saturate(2 - 5 * pixel / size);
	if (visible == 0) return float3(AVERAGE, 0, 0);
	float2 p = place / size, cell = floor(p);
	float  first = 9, second = 9;
	float2 to_first = 0, to_second = 0;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			int2   c    = int2(cell) + int2(x, y);
			int2   id   = (c % count + count) % count;
			float2 from = p - float2(c) - float2(random(int3(id, 5)), random(int3(id, 9)));
			float  d    = length(from);
			if (d < first) { second = first; to_second = to_first; first = d; to_first = from / d; }
			else if (d < second) { second = d; to_second = from / d; }
		}
	}
	float  t     = saturate((second - first) / 0.6);
	float2 slope = -(to_second - to_first) * (2 * (1 - t) / 0.6 / size);
	return float3(lerp(AVERAGE, (1 - t) * (1 - t), visible), slope * visible);
}

/*
Three nets of different sizes, and the larger ones are bent, as real ones have no straight walls.

Foam floats, so the pattern must stay at its place on the water when the camera moves. `foam_start` says where we are, and starts over after
FOAM_PERIOD meters, because f32 is not exact with large numbers. So everything here has to repeat after that distance.
*/
static const int FOAM_PERIOD = 1024; // m, as in sea.odin

float3 foam_nets(Sea *sea, float2 place, float pixel) {
	place += sea->foam_start;
	float2 turns = place * (2 * PI / FOAM_PERIOD);
	float2 bend  = float2(sin(turns.y * 310 + 1.3 * sin(turns.x * 114)), sin(turns.x * 375 + 1.7 * sin(turns.y * 147)));
	return foam_net(place + bend * 0.22, 353, pixel) * 0.45
	     + foam_net(place + bend * 0.08 + 31, 1078, pixel) * 0.35
	     + foam_net(place + 77, 3793, pixel) * float3(0.2, 0.06, 0.06); // too fine for much light and shadow
}

/*
Waves that reach a beach. The bottom slows them down, so they get higher and closer together, always turn towards the beach, and in
the end fall over. There they make a thick roll of foam, and leave a net of it behind that slowly disappears. What is left of the
wave runs up the sand, and slides back.
*/
static const float SURF_LENGTH = 22;            // m, between two waves
static const float SURF_PERIOD = 2048.0 / 292;  // s. After 2048 the time starts over, so a whole number of waves must fit in it.

public struct Surf_Wave {
	public float number; // of the wave that came by last
	public float since;  // how long ago: 0 is now, and at 1 the next one comes
};

// `offshore` is how far the beach is, in meters. Negative is on the beach.
public Surf_Wave surf_wave(Frame_Constants *f, float3 relative, float offshore) {
	float bend = ground_waves(f, relative, 128) * 0.9 + ground_waves(f, relative, 32) * 0.25; // no wave is perfectly straight
	float way  = offshore / SURF_LENGTH + f->sea->time / SURF_PERIOD + bend;
	return { floor(way), frac(way) };
}

// How far out waves break, in meters.
public float surf_width(Sea *sea) { return 8 + 18 * sea->wave_height; }

// How far water is up the beach now, in meters. It goes up fast, and back slowly.
public float surf_reach(Frame_Constants *f, float3 relative) {
	float since = surf_wave(f, relative, 0).since;
	return 2.5 + (2 + 5 * f->sea->wave_height) * smoothstep(0, 0.3, since) * smoothstep(1.05, 0.3, since);
}

// How much higher the water is because of such a wave, in meters: a steep front, and a long back.
public float surf_height(Frame_Constants *f, float3 relative, float offshore) {
	float width = surf_width(f->sea);
	if (offshore <= 0 || offshore > width * 2.2) return 0;
	float since = surf_wave(f, relative, offshore).since;
	float shape = max(exp(-since * 6), smoothstep(0.9, 1, since));
	return shape * f->sea->wave_height * 0.55 * smoothstep(width * 2.2, width, offshore) * smoothstep(0, 10, offshore);
}

/*
How much foam there is, from 0 to 1. `pixel` is its size in meters. `cliff` is 1 where the coast is steep rock: there the water is too deep for
waves to break before they arrive. Instead every wave hits the rock, and leaves white water at its foot.
*/
public float surf(Frame_Constants *f, float3 relative, float offshore, float exposed, float cliff, float pixel) {
	Sea  *sea   = f->sea;
	float width = surf_width(sea);
	if (offshore > width * 1.4 || exposed <= 0) return 0;

	Surf_Wave wave = surf_wave(f, relative + ground_waves(f, relative, 8) * 0.8, offshore);
	// Every wave is higher in other places. Higher ones already break in deeper water.
	float high  = smoothstep(-0.6, 0.7, ground_waves(f, relative + (int(wave.number) & 63) * float3(37, 91, 53), 64));
	float broke = smoothstep(0, 5, width * lerp(0.35, 1.35, high) - offshore);
	float roll  = smoothstep(0, 0.03, wave.since) * exp(-wave.since * 7);
	float left  = 0.5 * exp(-wave.since * 1.6) * smoothstep(0, 0.03, wave.since);
	float foam  = broke * lerp(0.7, 1, high) * (roll + left);
	// From high up, a pixel has several waves.
	foam = lerp(foam, broke * 0.35, smoothstep(0.2, 0.6, pixel / SURF_LENGTH));

	// The edge of the water on the sand.
	if (offshore < 2) {
		float edge = offshore + surf_reach(f, relative) * 0.75;
		foam = max(foam * smoothstep(-8, 0, offshore), 0.75 * exp(-abs(edge) / 0.9) * min(1.5 / pixel, 1));
	}
	if (cliff > 0) {
		float since = frac(sea->time / SURF_PERIOD + ground_waves(f, relative, 64) * 1.5);
		float hit   = exp(-since * 2.5) * smoothstep(0, 0.08, since);
		float reach = (2 + 4 * sea->wave_height) * lerp(0.55, 1, hit) * (0.9 + 0.7 * ground_waves(f, relative, 16) + 0.4 * ground_waves(f, relative, 4));
		foam = lerp(foam, smoothstep(reach, reach * 0.1, max(offshore, 0)) * lerp(0.5, 0.95, hit), cliff);
	}
	return saturate(foam * smoothstep(0.3, 0.9, exposed) * min(sea->wave_height * 1.6, 1));
}

/*
`more_foam` is what doesn't come from waves out at sea, from 0 to 1. `pixel` is its size in meters.

Reflections follow Cox and Munk, who took photos of the Sun on the sea from an airplane in 1951. Each ripple is a tiny mirror. We
see the Sun in those that happen to have the right slope, so its glitter shows how many there are of each slope: a bell curve,
wider with more wind.
*/
public Water_Surface water_surface(Frame_Constants *f, float3 relative, float2 place, Wave_Surface waves, float more_foam, float pixel) {
	float3 to_us = -normalize(relative);
	float3 up    = up_at(f, relative);
	float3 east  = normalize(f->east - up * dot(f->east, up)), north = cross(up, east);
	float3 view  = float3(dot(to_us, east), dot(to_us, north), max(dot(to_us, up), 1e-4));
	float  spread = sqrt(waves.roughness);

	// Ripples that face away are hidden behind others, so at a shallow angle we see more of those that face us.
	float3 normal = normalize(float3(-waves.slope, 1));
	float  facing = max(dot(normal, view), 0.02);
	float  mirror = 0.02 + 0.98 * pow(1 - facing, 5 * exp(-2.69 * spread)) / (1 + 22.7 * pow(spread, 1.5));

	float3 sun      = f->sun_direction;
	float  slope    = dot(up, sun);
	float3 sunlight = sunlight_at(f, 0, up);
	if (any(sunlight > 0)) sunlight *= sun_visible(f, relative);
	float3 skylight = skylight_at(f, 0, up);

	float3 back = reflect(-view, normal);
	back.z = abs(back.z) + spread * 0.5;
	back   = normalize(back);
	float3 light = mirrored_sky(f, back.x * east + back.y * north + back.z * up, up, skylight) * mirror;

	// The Sun, and the Moon at night.
	float3 glitter = 0;
	for (int i = 0; i < 2; i++) {
		float3 source = i == 0 ? sun : f->moon_direction;
		float3 bright = i == 0 ? sunlight : 0;
		if (i == 1 && is_dark(slope)) bright = f->moon_light * sunlight_at(f, 0, dot(up, source));
		if (all(bright <= 0)) continue;
		float3 l     = float3(dot(source, east), dot(source, north), dot(source, up));
		float3 h     = normalize(l + view);
		if (h.z <= 0.01) continue;
		float2 off   = -h.xy / h.z - waves.slope;
		float  width = waves.roughness + 4e-5; // the Sun is not a point
		float  part  = exp(-dot(off, off) / width) / (PI * width);
		float  bends = 0.02 + 0.98 * pow(1 - saturate(dot(h, view)), 5);
		glitter += bright * bends * part / (4 * pow(h.z, 4) * max(view.z, 0.05 + spread * 0.3));
	}
	light += glitter;

	/*
	Fresh foam is a thick layer. Getting older it opens up: first the holes get larger, and in the end only the thickest walls are
	left. Where it's thin you see the water through it.
	*/
	float amount = saturate(waves.foam + more_foam);
	float cover  = 0;
	float3 white = 0;
	float3 lit   = sunlight * max(slope, 0) + skylight;
	if (amount > 0.05) { // less is not visible
		float3 net   = foam_nets(f->sea, place, pixel);
		float  thick = max(amount * 1.5 + net.x - 1, 0);
		cover = lerp((1 - exp(-3.5 * thick)) * smoothstep(0.05, 0.4, amount), amount * amount * (3 - 2 * amount), saturate(pixel / 1.2 - 0.25)); // far away, the average

		// It's a soft pile of bubbles: light also comes in from the side, and its valleys are a bit darker.
		float3 bumps  = normalize(float3(-waves.slope - net.yz * 0.16 * min(thick * 4, 1), 1));
		float3 to_sun = float3(dot(sun, east), dot(sun, north), slope);
		float  facing_sun = saturate((dot(bumps, to_sun) + 0.25) / 1.25);
		white = (sunlight * facing_sun + skylight * lerp(0.6, 1, net.x)) * lerp(0.5, 0.8, saturate(thick)) / PI;
	}
	// Breaking waves also push bubbles under water, where they don't make a net but a cloud: it scatters light like milk.
	float  milk  = 0.6 * smoothstep(0, 1, amount) * (1 - mirror);
	float3 milky = float3(0.2, 0.42, 0.42) * lit / PI;

	Water_Surface surface;
	surface.opacity = 1 - (1 - cover) * (1 - mirror - milk);
	surface.light   = (white * cover + (light + milky * milk) * (1 - cover)) / surface.opacity;
	return surface;
}

// Everything at once, for water that is far away or small.
public float3 water_light(Frame_Constants *f, float3 relative, float3 below, float2 place, float2 dx, float2 dy, float size, float more_foam, float pixel) {
	Wave_Surface  waves   = wave_surface(f->sea, place, dx, dy, size);
	Water_Surface surface = water_surface(f, relative, place, waves, more_foam, pixel);
	return lerp(below, surface.light, surface.opacity);
}
