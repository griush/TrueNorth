module sea;

import frame;
import atmosphere;
import shadow;
import waves;
import noise;
import bindless;

static const float3 WATER = float3(0.012, 0.035, 0.06);
static const float3 LAKE  = float3(0.014, 0.034, 0.036); // and rivers: a bit greener
static const float3 LINE  = float3(0.08, 0.12, 0.14);

// Longitude and latitude of a point on the sea, in degrees relative to the camera.
float2 map_offset(Frame_Constants *f, float3 relative) {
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
	const float RADIUS = 6378137;
	float3 d = stretch(direction);

	// From space even that is not precise enough. There we use the point of the line that is closest to
	// the center of the Earth, and go back from it.
	if (f->stretched_height > 100000) {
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

// How much of this pixel is covered by lines that are `spacing` apart. `footprint` is the size of the pixel.
// Lines are at least a pixel wide, or they would flicker, and fade out before they blur together.
float grid(float2 position, float2 footprint, float spacing) {
	float2 distance = abs(frac(position / spacing + 0.5) - 0.5) * spacing; // to the nearest line
	float2 cover    = saturate(1 - distance / footprint) * saturate(spacing / (footprint * 8) - 0.5);
	return max(cover.x, cover.y);
}

public struct Sea_Point {
	public float2 map;       // see `map_offset`
	float2 footprint; // size of the pixel, on that map
	public float  size;      // of the pixel, in meters
};

/*
What `light_below` needs to draw lines. Call this for every pixel, before deciding whether it's sea: ddx and ddy are
the difference with the neighboring pixel, which must have calculated the same.
*/
public Sea_Point sea_point(Frame_Constants *f, float3 relative) {
	Sea_Point point;
	point.map       = map_offset(f, relative);
	point.size      = max(length(ddx(relative)), length(ddy(relative)));
	point.footprint = max(max(abs(ddx(point.map)), abs(ddy(point.map))), 1e-7);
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
	float3 up       = normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
	float  slope    = dot(up, f->sun_direction);
	float3 sunlight = sunlight_at(f, 0, slope) * sun_visible(f, relative) * max(slope, 0);
	float3 light    = (sunlight + skylight_at(f, 0, up)) / PI;

	float3 water  = is_sea ? WATER : LAKE;
	depth += max(point.size - 30, 0) * 0.02; // from far away, the few meters next to the coast are less than a pixel
	float3 passes = exp(-2 * depth * (is_sea ? ABSORBED : ABSORBED * 4)) * smoothstep(11, 5, depth);
	float3 color  = lerp(water * 1.4, bottom, passes);
	if (is_sea && f->sea_grid != 0) color = lerp(color, LINE, sea_lines(f, point));
	return color * light;
}

public float3 sand() { return SAND; }

// The sky, looking in this direction from the water.
float3 mirrored_sky(Frame_Constants *f, float3 direction, float3 up, float3 skylight) {
	float  height = saturate(dot(direction, up));
	float2 uv     = float2(atan2(dot(direction, f->east), dot(direction, f->north)) / (2 * PI), clamp(sqrt(height), 0.01, 0.99));
	float3 mirror = sample_texture_mipmap(f->sea->mirror, Sampler.Linear_Repeat, uv, 0).rgb;
	return lerp(skylight / PI, mirror, f->sea->use_mirror);
}

// Bubbles: the lines between them are where two centers are equally far. From 0 to 1, with 0.5 on average when it's far away.
float bubbles(float2 place, float size, float pixel) {
	float visible = saturate(2 - 5 * pixel / size);
	if (visible == 0) return 0.5;
	float2 p = place / size, cell = floor(p);
	float  first = 9, second = 9;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			int2   c = int2(cell) + int2(x, y);
			float2 center = float2(c) + float2(random(int3(c & 1023, 5)), random(int3(c & 1023, 9)));
			float  d = length(p - center);
			if (d < first) { second = first; first = d; } else if (d < second) { second = d; }
		}
	}
	return lerp(0.5, 1 - smoothstep(0.02, 0.45, second - first), visible);
}

/*
Waves that reach a beach. The bottom slows them down, so they get higher and closer together, always turn towards the beach, and in
the end fall over. `offshore` is how far the beach is, in meters. Negative is on the beach, where water runs up and back.
*/
public float surf(Frame_Constants *f, float3 relative, float2 place, float offshore, float exposed, float pixel) {
	Sea  *sea   = f->sea;
	float width = 8 + 18 * sea->wave_height;
	if (offshore > width * 1.5 || exposed <= 0 || sea->foam <= 0) return 0;

	const float LENGTH = 22, PERIOD = 7; // m, s
	float bend   = ground_waves(f, relative, 128) * 0.9 + ground_waves(f, relative, 32) * 0.25; // no wave is perfectly straight
	float phase  = frac(offshore / LENGTH + sea->time / PERIOD + bend);
	float line   = pow(1 - phase, 3) * smoothstep(0, 0.06, phase); // a sharp front, and it fades behind it
	float broken = 0.55 + 0.45 * ground_waves(f, relative + 57, 64);
	float zone   = smoothstep(width * 1.4, width * 0.3, offshore);
	float edge   = 0.45 * exp(-abs(offshore) / 2.5); // what stays on the sand
	return saturate((line * zone * broken * 1.1 + edge) * exposed * min(sea->wave_height * 1.6, 1) * sea->foam * min(15 / pixel, 1));
}

/*
`more_foam` is what doesn't come from waves out at sea, from 0 to 1. `pixel` is its size in meters.

Reflections follow Cox and Munk, who took photos of the Sun on the sea from an airplane in 1951. Each ripple is a tiny mirror. We
see the Sun in those that happen to have the right slope, so its glitter shows how many there are of each slope: a bell curve,
wider with more wind.
*/
public Water_Surface water_surface(Frame_Constants *f, float3 relative, float2 place, Wave_Surface waves, float more_foam, float pixel) {
	float3 to_us = -normalize(relative);
	float3 up    = normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
	float3 east  = normalize(f->east - up * dot(f->east, up)), north = cross(up, east);
	float3 view  = float3(dot(to_us, east), dot(to_us, north), max(dot(to_us, up), 1e-4));
	float  spread = sqrt(waves.roughness);

	// Ripples that face away are hidden behind others, so at a shallow angle we see more of those that face us.
	float3 normal = normalize(float3(-waves.slope, 1));
	float  facing = max(dot(normal, view), 0.02);
	float  mirror = 0.02 + 0.98 * pow(1 - facing, 5 * exp(-2.69 * spread)) / (1 + 22.7 * pow(spread, 1.5));

	float3 sun      = f->sun_direction;
	float  slope    = dot(up, sun);
	float3 sunlight = sunlight_at(f, 0, slope);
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
		if (i == 1 && slope < 0.05) bright = f->moon_light * sunlight_at(f, 0, dot(up, source));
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

	// Foam is white, but full of holes.
	float amount = saturate(waves.foam * f->sea->foam + more_foam);
	float cover  = 0;
	if (amount > 0.004) {
		float holes = bubbles(place + waves.slope, 2.6, pixel) * 0.55 + bubbles(place + 31, 0.7, pixel) * 0.45;
		cover = lerp(saturate((amount * 1.6 + holes - 1) * 2.5), amount * 0.8, saturate(pixel / 0.8));
	}
	float3 white = 0.75 * (sunlight * max(slope, 0) + skylight) / PI;

	Water_Surface surface;
	surface.opacity = 1 - (1 - mirror) * (1 - cover);
	surface.light   = (light * (1 - cover) + white * cover) / surface.opacity;
	return surface;
}

// Everything at once, for water that is far away or small.
public float3 water_light(Frame_Constants *f, float3 relative, float3 below, float2 place, float2 dx, float2 dy, float size, float more_foam, float pixel) {
	Wave_Surface  waves   = wave_surface(f->sea, place, dx, dy, size);
	Water_Surface surface = water_surface(f, relative, place, waves, more_foam, pixel);
	return lerp(below, surface.light, surface.opacity);
}

float sea_lines(Frame_Constants *f, Sea_Point point) {
	float2 map       = point.map;
	float2 footprint = point.footprint;

	// Lines at every 0.001 to 10 degrees, for a sense of speed.
	float lines = 0;
	lines = max(lines, grid(map + f->map_fine,   footprint, 0.001) * 0.25); // 111 m
	lines = max(lines, grid(map + f->map_fine,   footprint, 0.01)  * 0.5);  // 1.1 km
	lines = max(lines, grid(map + f->map_coarse, footprint, 0.1)   * 0.7);
	lines = max(lines, grid(map + f->map_coarse, footprint, 1));
	lines = max(lines, grid(map + f->map_coarse, footprint, 10));
	return lines;
}
