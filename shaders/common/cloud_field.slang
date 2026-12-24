module cloud_field;

import frame;
import bindless;

/*
Clouds are a field in space: for every point there is a number that says how much water is there. It comes from two things:

	- A map from above, made by shaders/cloud_map.slang: where there are clouds, and how tall each is.
	- Noise in 3D textures, which gives them their shape: large bumps, and small ones that eat away the edges.

Everything is measured in meters on a map that moves along with the wind, so the clouds do too. It starts over after CLOUD_WRAP
meters, and so does everything in it. See clouds.odin.
*/

public static const uint STRATOCUMULUS = 1, STRATUS = 2; // and 0 is cumulus. Must match weather.Cloud_Kind.

public static const float CLOUD_WRAP   = 409600; // m, also the size of the map
public static const float SHADOW_WIDTH = 40960;  // m, of the map of shadows
public static const float CLOUD_REACH  = 195000; // m. Further away there are none, as the map ends.
static const float SHAPE  = 3200; // m, after which the noise repeats. The large one,
static const float DETAIL = 400;  // and the small one.

public static const float EXTINCTION = 0.045; // per meter, in the middle of a cloud: you can see about 60 m

// Above the sea. The Earth curves away below a straight line, so far away it's higher than it seems.
public float altitude(Frame_Constants *f, float3 relative) {
	float up = dot(relative, f->local_up);
	return f->height + up + (dot(relative, relative) - up * up) / (2 * (EARTH_RADIUS + f->height));
}

// On the map, in meters.
public float2 cloud_place(Frame_Constants *f, float3 relative) {
	return f->clouds->place + float2(dot(relative, f->east), dot(relative, f->north));
}

// x: 0 at the edge of a cloud and 1 in the middle, seen from above. y: how tall it is, compared to `thickness`.
public float2 cloud_map(Clouds *c, float2 place) {
	return sample_texture_mipmap(c->map, Sampler.Linear_Repeat, place / CLOUD_WRAP, 0).xy;
}

public float shape_noise(Clouds *c, float3 at, float mipmap) {
	return sample_volume(c->shape, Sampler.Linear_Repeat, at / SHAPE, mipmap).x;
}

/*
How dense a cloud is at a place on the map, from 0 to 1. `blur` is the size in meters of what we don't have to see, for far away.
Without `detail` it's faster, for light.
*/
public float cloud_density(Clouds *c, float2 place, float height, float2 map, float blur, bool detail) {
	float above = height - c->base;
	float tall  = c->thickness * map.y;
	if (map.x <= 0 || above <= 0 || above >= tall) return 0;

	// A dome: less wide the higher we are. The bottom is flat, as that is the height where water starts to condense.
	float part  = above / tall;
	float body  = map.x - pow(part, 1.7);
	float3 at   = float3(place, height * 1.1 - c->rising);
	body += (shape_noise(c, at, log2(max(blur / 25, 1))) - 0.68) * c->rough;
	if (body <= 0) return 0;

	if (detail) {
		float small = sample_volume(c->detail, Sampler.Linear_Repeat, (at + float3(0, 0, -c->rising)) / DETAIL, log2(max(blur / 6, 1))).x;
		// Round bumps at the top, where the air rises, and wisps at the bottom.
		small = lerp(1 - small, small, saturate(part * 4));
		body -= small * 0.42 * saturate(1 - body * 0.9);
	}
	return saturate(body * 5) * smoothstep(0, 50, above);
}

// Seen from space, the map would be a small square on a large planet. So the higher the camera is, the less there is of the clouds.
public float clouds_visible(Frame_Constants *f) { return 1 - smoothstep(20000, 45000, f->height); }

/*
Which part of the sunlight gets through the clouds to a place, 0 to 1. The first map (`shadow`) says that for places at the bottom of
the clouds, so follow the light until there. It's only for what is near. Further away, just look whether there is a cloud.
*/
public float cloud_shadow(Frame_Constants *f, float3 relative) {
	Clouds *c = f->clouds;
	if (c->cover <= 0) return 1;
	float height = altitude(f, relative);
	if (height >= c->base + c->thickness) return 1;

	float slope = dot(f->sun_direction, f->local_up) + dot(relative, f->sun_direction) / EARTH_RADIUS;
	float low   = smoothstep(0.015, 0.07, slope); // when the Sun sets, it shines below them
	if (low <= 0) return 1;
	float2 place = cloud_place(f, relative + f->sun_direction * ((c->base - height) / max(slope, 0.015)));

	float  away  = length(place - c->place) / (SHADOW_WIDTH / 2);
	float  near  = smoothstep(0.95, 0.75, away);
	float  light = 0;
	if (near > 0) light += near * sample_texture_mipmap(c->shadow, Sampler.Linear_Repeat, place / SHADOW_WIDTH, 0).x;
	if (near < 1) light += (1 - near) * (1 - 0.95 * smoothstep(0.1, 0.6, cloud_map(c, place).x));

	float inside = saturate((height - c->base) / c->thickness);
	return lerp(1, lerp(light, 1, inside), low * clouds_visible(f));
}

/*
Below clouds the sky isn't blue, but gray: they hide it, and spread the sunlight that gets through in all directions. x is how much of
the sky is left, and y which part of the sunlight comes from the whole sky instead.
*/
public float2 under_clouds(Frame_Constants *f, float height) {
	Clouds *c = f->clouds;
	float below = 1 - smoothstep(c->base, c->base + c->thickness, height);
	return float2(1 - 0.8 * c->overcast * below, 0.11 * c->overcast * below);
}
