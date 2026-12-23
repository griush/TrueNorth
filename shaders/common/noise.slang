module noise;

import frame;

/*
Random but smooth patches, fixed to the ground. Every corner of a grid of cubes gets a random number, and
between corners we mix them. One grid looks like blurry blocks, so we add up several, each with cubes of a
quarter of the size and less influence. Together those look natural, like clouds.
*/

// The noise repeats after this many meters, as positions on the Earth are too large to be precise in f32.
// Must match NOISE_PERIOD in scene.odin, and be a multiple of all cube sizes.
static const int PERIOD = 65536;

// Any mess of multiplications and shifts will do, as long as the result looks random. From 0 to 1.
public float random(int3 corner) {
	uint h = uint(corner.x) * 0x8DA6B343u + uint(corner.y) * 0xD8163841u + uint(corner.z) * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h ^= h >> 12;
	return (h & 0xFFFFFF) / 16777216.0;
}

float blocks(float3 position, int size) {
	float3 p      = position / size;
	int3   corner = int3(floor(p));
	float3 t      = p - corner;
	t = t * t * (3 - 2 * t); // no visible edges between cubes

	int  mask = PERIOD / size - 1; // starts over at the end of the period
	int3 a = corner & mask, b = (corner + 1) & mask;
	float4 near = float4(random(int3(a.x, a.y, a.z)), random(int3(b.x, a.y, a.z)), random(int3(a.x, b.y, a.z)), random(int3(b.x, b.y, a.z)));
	float4 far  = float4(random(int3(a.x, a.y, b.z)), random(int3(b.x, a.y, b.z)), random(int3(a.x, b.y, b.z)), random(int3(b.x, b.y, b.z)));
	float4 z = lerp(near, far, t.z);
	return lerp(lerp(z.x, z.y, t.x), lerp(z.z, z.w, t.x), t.y);
}

// From -1 to 1: only the largest patches of `ground_noise`, for bending straight lines.
public float ground_waves(Frame_Constants *f, float3 relative, int size) {
	return blocks(f->noise_offset + relative, size) * 2 - 1;
}

/*
A random number from 0 to 1 for everything inside the same cube of `size` meters. The ground cuts through those cubes
at an angle, which makes blocks of different sizes: like fields. Fades to 0.5 when they get smaller than a pixel.
*/
public float ground_blocks(Frame_Constants *f, float3 relative, int size) {
	float pixel   = length(relative) * 2 * length(f->up) / f->screen_height;
	float visible = saturate(2 - 6 * pixel / size);
	if (visible == 0) { return 0.5; }
	int3 corner = int3(floor((f->noise_offset + relative) / size)) & (PERIOD / size - 1);
	return lerp(0.5, random(corner), visible);
}

/*
From about -1 to 1, 0 on average. The largest patches are `size` meters: 4096, 1024, 256...
`relative` is the position relative to the camera.
*/
public float ground_noise(Frame_Constants *f, float3 relative, int size) {
	float pixel    = length(relative) * 2 * length(f->up) / f->screen_height; // its size in meters
	float3 position = f->noise_offset + relative;

	float sum = 0, influence = 1;
	for (int i = 0; i < 4 && size >= 4; i++) {
		// Patches smaller than a pixel would flicker, and we can't see them anyway.
		float visible = saturate(2 - 4 * pixel / size);
		if (visible == 0) { break; }
		sum += (blocks(position, size) * 2 - 1) * influence * visible;
		influence *= 0.6;
		size      /= 4;
	}
	return sum;
}
