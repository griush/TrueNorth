module sea;

import frame;
import atmosphere;

static const float3 WATER = float3(0.012, 0.035, 0.06);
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

// How much of this pixel is covered by lines that are `spacing` apart. `footprint` is the size of the pixel.
// Lines are at least a pixel wide, or they would flicker, and fade out before they blur together.
float grid(float2 position, float2 footprint, float spacing) {
	float2 distance = abs(frac(position / spacing + 0.5) - 0.5) * spacing; // to the nearest line
	float2 cover    = saturate(1 - distance / footprint) * saturate(spacing / (footprint * 8) - 0.5);
	return max(cover.x, cover.y);
}

/*
Light from a point on the sea, `relative` to the camera. Call it for every pixel, and only then decide whether
to use it: ddx and ddy are the difference with the neighboring pixel, which must have calculated the same.
*/
public float3 sea_light(Frame_Constants *f, float3 relative) {
	float2 map       = map_offset(f, relative);
	float2 footprint = max(max(abs(ddx(map)), abs(ddy(map))), 1e-7);

	// Lines at every 0.001 to 10 degrees, for a sense of speed.
	float lines = 0;
	lines = max(lines, grid(map + f->map_fine,   footprint, 0.001) * 0.25); // 111 m
	lines = max(lines, grid(map + f->map_fine,   footprint, 0.01)  * 0.5);  // 1.1 km
	lines = max(lines, grid(map + f->map_coarse, footprint, 0.1)   * 0.7);
	lines = max(lines, grid(map + f->map_coarse, footprint, 1));
	lines = max(lines, grid(map + f->map_coarse, footprint, 10));
	float3 color = lerp(WATER, LINE, lines);

	float3 direction = normalize(relative);
	float3 up        = normalize(stretch(relative) + f->stretched_up * f->stretched_radius);
	float3 sun       = f->sun_direction;
	float  slope     = dot(up, sun);
	float3 sunlight  = sunlight_at(f, 0, slope);
	float3 light     = color * (sunlight * max(slope, 0) / 3.14159 * 2 + skylight_at(0, slope, f->moon_light));

	// Water mirrors the sky, more so at a shallow angle, and waves blur the Sun into a bright patch.
	float  fresnel = 0.02 + 0.98 * pow(1 - saturate(dot(up, -direction)), 5);
	float3 halfway = normalize(sun - direction);
	light += skylight_at(0, slope, f->moon_light) * fresnel * 0.35;
	light += sunlight * pow(saturate(dot(up, halfway)), 400) * fresnel * 4;
	return light;
}
