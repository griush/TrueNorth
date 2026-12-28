module noise;

import frame;
import bindless;

/*
World-space value noise with several octaves: random values at the points of a cubic lattice, with smooth interpolation. Each octave has a quarter of the
cell size, and a lower amplitude.

The random values are stored in a small periodic 3D texture, so that trilinear interpolation is done in hardware.
*/

// m, period of the noise, as Earth-scale positions exceed the precision of f32. Must match NOISE_PERIOD in scene.odin, and be a multiple of all cell
// sizes.
static const int PERIOD = 131072;
static const int NOISE_SIZE = 128; // cells per axis

// Integer hash, 0 to 1.
public float random(int3 corner) {
	uint h = uint(corner.x) * 0x8DA6B343u + uint(corner.y) * 0xD8163841u + uint(corner.z) * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h ^= h >> 12;
	return (h & 0xFFFFFF) / 16777216.0;
}

float blocks(Frame_Constants *f, float3 position, int size) {
	float3 p      = position / size;
	float3 corner = floor(p);
	float3 t      = p - corner;
	t = t * t * (3 - 2 * t); // smoothstep, for a continuous derivative
	return sample_volume(f->noise, Sampler.Linear_Repeat, (corner + t + 0.5) / NOISE_SIZE, 0).x;
}

// From -1 to 1: only the lowest octave of `ground_noise`, for domain warping.
public float ground_waves(Frame_Constants *f, float3 relative, int size) {
	return blocks(f, f->noise_offset + relative, size) * 2 - 1;
}

/*
About -1 to 1, with zero mean. `size` is the cell size of the lowest octave in meters: 4096, 1024, 256... `relative` is camera-relative.
*/
public float ground_noise(Frame_Constants *f, float3 relative, int size) {
	float pixel    = length(relative) * 2 * length(f->up) / f->screen_height; // m, pixel footprint
	float3 position = f->noise_offset + relative;

	float sum = 0, influence = 1;
	for (int i = 0; i < 4 && size >= 4; i++) {
		// Octaves below the pixel footprint are omitted, to prevent aliasing.
		float visible = saturate(2 - 4 * pixel / size);
		if (visible == 0) { break; }
		sum += (blocks(f, position, size) * 2 - 1) * influence * visible;
		influence *= 0.6;
		size      /= 4;
	}
	return sum;
}
