/*
Makes the noise for the clouds, once at the start. Two kinds together look like real clouds:

	- Gradient noise ("Perlin"): smooth random waves.
	- Cells ("Worley"): random points, and how far the nearest one is. Upside down, that looks like cauliflower.

Both have to repeat without a visible edge, so the last cell is a neighbor of the first.
*/

struct Noise_Constants {
	uint *shape;  // SHAPE_SIZE³ bytes, 4 in each uint
	uint *detail;
};
[[vk::push_constant]] ConstantBuffer<Noise_Constants> constants;

// Must match clouds.odin.
static const uint SHAPE_SIZE  = 128;
static const uint DETAIL_SIZE = 64;

uint3 scramble(uint3 v) { // "pcg3d", by Mark Jarzynski and Marc Olano
	v = v * 1664525u + 1013904223u;
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	v ^= v >> 16;
	v.x += v.y * v.z; v.y += v.z * v.x; v.z += v.x * v.y;
	return v;
}

// Three random numbers from 0 to 1, for a corner of a grid that repeats after `cells`.
float3 random3(int3 corner, int cells, uint seed) {
	return float3(scramble(uint3((corner + cells) % cells) + seed * 71u) & 0xFFFFFF) / 16777216.0;
}

float gradient_noise(float3 place, int cells, uint seed) {
	float3 p = place * cells, corner = floor(p), t = p - corner;
	float3 s = t * t * t * (t * (t * 6 - 15) + 10);
	float  sum = 0;
	for (int i = 0; i < 8; i++) {
		int3   o = int3(i & 1, i >> 1 & 1, i >> 2);
		float3 g = random3(int3(corner) + o, cells, seed) * 2 - 1;
		float3 w = lerp(1 - s, s, float3(o));
		sum += dot(g, t - o) * w.x * w.y * w.z;
	}
	return sum; // about -0.7 to 0.7
}

// 1 at the points, 0 far from them.
float cells_noise(float3 place, int cells, uint seed) {
	float3 p = place * cells, corner = floor(p), t = p - corner;
	float  nearest = 1;
	for (int z = -1; z <= 1; z++) {
		for (int y = -1; y <= 1; y++) {
			for (int x = -1; x <= 1; x++) {
				int3   o = int3(x, y, z);
				float3 d = o + random3(int3(corner) + o, cells, seed) - t;
				nearest = min(nearest, dot(d, d));
			}
		}
	}
	return 1 - sqrt(nearest);
}

float shape_at(float3 p) {
	float waves = 0, size = 0.6;
	for (int i = 0; i < 4; i++) {
		waves += gradient_noise(p, 4 << i, i) * size;
		size  *= 0.55;
	}
	float bumps = cells_noise(p, 5, 10) * 0.55 + cells_noise(p, 11, 11) * 0.3 + cells_noise(p, 23, 12) * 0.15;
	return saturate(0.12 + waves * 0.55 + bumps * 0.95);
}

float detail_at(float3 p) {
	return saturate(cells_noise(p, 4, 20) * 0.55 + cells_noise(p, 9, 21) * 0.3 + cells_noise(p, 18, 22) * 0.15);
}

[shader("compute")]
[numthreads(4, 4, 4)]
void shape(uint3 at : SV_DispatchThreadID) {
	uint four = 0;
	for (uint i = 0; i < 4; i++) four |= uint(shape_at((float3(at.x * 4 + i, at.yz) + 0.5) / SHAPE_SIZE) * 255 + 0.5) << (8 * i);
	constants.shape[(at.z * SHAPE_SIZE + at.y) * SHAPE_SIZE / 4 + at.x] = four;
}

[shader("compute")]
[numthreads(4, 4, 4)]
void detail(uint3 at : SV_DispatchThreadID) {
	uint four = 0;
	for (uint i = 0; i < 4; i++) four |= uint(detail_at((float3(at.x * 4 + i, at.yz) + 0.5) / DETAIL_SIZE) * 255 + 0.5) << (8 * i);
	constants.detail[(at.z * DETAIL_SIZE + at.y) * DETAIL_SIZE / 4 + at.x] = four;
}
