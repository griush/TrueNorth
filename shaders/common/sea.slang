module sea;

import frame;
import atmosphere;
import shadow;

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
What `sea_light` needs to draw lines. Call this for every pixel, before deciding whether it's sea: ddx and ddy are
the difference with the neighboring pixel, which must have calculated the same.
*/
public Sea_Point sea_point(Frame_Constants *f, float3 relative) {
	Sea_Point point;
	point.map       = map_offset(f, relative);
	point.size      = max(length(ddx(relative)), length(ddy(relative)));
	point.footprint = max(max(abs(ddx(point.map)), abs(ddy(point.map))), 1e-7);
	return point;
}

// Light from a point on the sea, `relative` to the camera.
public float3 sea_light(Frame_Constants *f, float3 relative, Sea_Point point) {
	return water_light(f, relative, f->sea_grid != 0 ? lerp(WATER, LINE, sea_lines(f, point)) : WATER);
}

// Lagoons next to the sea look like the sea.
public float3 water_color(float height) {
	return lerp(WATER, LAKE, saturate(height / 10));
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

// Light from any flat water. `color` is what you see when looking straight down.
public float3 water_light(Frame_Constants *f, float3 relative, float3 color) {
	float3 direction = normalize(relative);
	float3 up        = normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
	float3 sun       = f->sun_direction;
	float  slope     = dot(up, sun);
	float3 sunlight  = sunlight_at(f, 0, slope) * sun_visible(f, relative);
	float3 light     = color * (sunlight * max(slope, 0) / 3.14159 * 2 + skylight_at(0, slope, f->moon_light));

	// Water mirrors the sky, more so at a shallow angle, and waves blur the Sun into a bright patch.
	float  fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, -direction)), 5);
	float3 halfway = normalize(sun - direction);
	light += skylight_at(0, slope, f->moon_light) * fresnel * 0.35;
	light += sunlight * pow(saturate(dot(up, halfway)), 400) * fresnel * 4;
	return light;
}
