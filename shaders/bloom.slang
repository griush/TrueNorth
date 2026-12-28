/*
Physically based bloom: light diffracts at the aperture of the camera or the pupil, which spreads a point light into a pattern of glow and streaks.
A 7-bladed aperture causes 14 streaks, and particles and fibers in the eye cause fine needles.

In the Fraunhofer approximation the point spread function is the squared magnitude of the Fourier transform of the aperture. When the aperture changes:

	1. opening: rasterizes the aperture, and transforms it.
	2. pattern: computes the PSF. Diffraction scales with wavelength, so it is accumulated over the visible spectrum. The result is transformed for
	            step 4.

Each frame, the image is convolved with the PSF. Direct convolution is infeasible at this kernel size, but in the frequency domain it is a
multiplication:

	3. rows:    downsamples the image, and transforms its rows.
	4. columns: transforms the columns, multiplies them by the PSF, and applies the inverse transform.
	5. back:    inverse transform of the rows. The result contains only the scattered light.

The FFT implies periodic boundaries, so the image is zero-padded to prevent wraparound.
*/
import bindless;
import bloom_cells;
import numbers;

// Must match bloom.odin.
struct Bloom_Constants {
	uint2  *cells;     // WIDTH * HEIGHT, see bloom_cells.slang. Red, green, blue and coverage of the image.
	uint2  *pattern;   // transformed PSF
	uint2   size;      // size of the downsampled image, in cells
	uint    image;     // texture
	uint    is_eye;
	float   blades;    // number of aperture blades
	float   roundness; // blade curvature: 0 is straight, 1 is circular
	float   reach;     // radius of the PSF, in cells
};
[[vk::push_constant]] ConstantBuffer<Bloom_Constants> constants;

// ---- FFT

/*
Complex numbers are pairs of floats, so a float4 holds two independent signals. The threads of a group process one line in groupshared memory: either
one row, or two consecutive columns.
*/
static const uint THREADS = 256;
groupshared float4 line[WIDTH];

float4 turn(float4 value, float angle) {
	float2 t = float2(cos(angle), sin(angle));
	return float4(multiply(value.xy, t), multiply(value.zw, t));
}

/*
Forward FFT over `length` elements with radix-2 decimation in frequency: log2(n) passes instead of n². The output is in bit-reversed order, as
expected by `inverse`.
*/
void forward(uint thread, uint length) {
	for (uint size = length; size >= 2; size /= 2) {
		GroupMemoryBarrierWithGroupSync();
		uint half = size / 2;
		for (uint i = thread; i < WIDTH / 2; i += THREADS) {
			uint   a = i / half * size + i % half, b = a + half;
			float4 x = line[a], y = line[b];
			line[a] = x + y;
			line[b] = turn(x - y, -2 * PI * float(i % half) / float(size));
		}
	}
	GroupMemoryBarrierWithGroupSync();
}

// Inverse FFT, with the passes in reverse order.
void inverse(uint thread, uint length) {
	for (uint size = 2; size <= length; size *= 2) {
		GroupMemoryBarrierWithGroupSync();
		uint half = size / 2;
		for (uint i = thread; i < WIDTH / 2; i += THREADS) {
			uint   a = i / half * size + i % half, b = a + half;
			float4 x = line[a], y = turn(line[b], 2 * PI * float(i % half) / float(size));
			line[a] = x + y;
			line[b] = x - y;
		}
	}
	GroupMemoryBarrierWithGroupSync();
}

// Bit-reversed position of frequency `i`.
uint place(uint i, uint length) { return reversebits(i) >> (32 - firstbithigh(length)); }

// ---- 1

float random(float2 seed) { return frac(sin(dot(seed, float2(127.1, 311.7))) * 43758.5453); }

// Random circular obstructions, one per cell of `spacing`, and their transmittance.
float dust(float2 p, float spacing, float largest, float amount) {
	float2 cell = floor(p / spacing);
	float  open = 1;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			float2 c      = cell + float2(x, y);
			float2 center = (c + 0.5 + 0.8 * (float2(random(c), random(c + 57)) - 0.5)) * spacing;
			float  radius = largest * (0.4 + 0.6 * random(c + 113));
			if (random(c + 211) < amount) open *= smoothstep(-0.7, 0.7, length(p - center) - radius);
		}
	}
	return open;
}

static const float OPENING = 240; // radius, in cells

float pupil(float2 p) {
	float distance = length(p);
	float angle    = atan2(p.y, p.x);
	// The pupil is slightly irregular.
	float edge = OPENING * (0.97 + 0.012 * sin(angle * 5 + 1) + 0.008 * sin(angle * 13 + 2) + 0.005 * sin(angle * 31));
	float open = smoothstep(0.7, -0.7, distance - edge);

	// Lens fibers, visible near the edge of the pupil, cause the ciliary corona.
	float fibers = smoothstep(0.55, 0.8, distance / OPENING);
	open *= 1 - 0.1 * fibers * smoothstep(0.2, 0.8, sin(angle * 200) * 0.5 + 0.5);

	return open * dust(p, 23, 3.5, 0.6) * dust(p + 500, 61, 6, 0.4);
}

float diaphragm(float2 p) {
	// Distance to the nearest blade edge.
	float sector = 2 * PI / constants.blades;
	float angle  = atan2(p.y, p.x) + 0.35;
	angle -= sector * round(angle / sector);
	float straight = length(p) * cos(angle) / cos(sector / 2);
	float distance = lerp(straight, length(p), constants.roundness);
	return smoothstep(0.7, -0.7, distance - OPENING) * dust(p, 97, 3, 0.3); // dust on the lens
}

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void opening_rows(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	for (uint x = thread; x < WIDTH; x += THREADS) {
		float2 p = float2(x, group.x) - float2(WIDTH, HEIGHT) / 2;
		line[x] = float4(constants.is_eye != 0 ? pupil(p) : diaphragm(p), 0, 0, 0);
	}
	forward(thread, WIDTH);
	for (uint x = thread; x < WIDTH; x += THREADS) constants.cells[cell_at(x, group.x)] = pack_cell(line[x]);
}

// Two columns per group, for the aperture and for the PSF.
void transform_columns(uint2 *cells, uint thread, uint group) {
	for (uint i = thread; i < WIDTH; i += THREADS) line[i] = unpack_cell(cells[cell_at(group * 2 + i / HEIGHT, i % HEIGHT)]);
	forward(thread, HEIGHT);
	for (uint i = thread; i < WIDTH; i += THREADS) cells[cell_at(group * 2 + i / HEIGHT, i % HEIGHT)] = pack_cell(line[i]);
}

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void opening_columns(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	transform_columns(constants.cells, thread, group.x);
}

// ---- 2

float power(int2 wave) {
	uint2  w     = uint2(wave) & uint2(WIDTH - 1, HEIGHT - 1); // negative frequencies are at the end
	float2 value = unpack_cell(constants.cells[cell_at(place(w.x, WIDTH), place(w.y, HEIGHT))]).xy;
	return dot(value, value);
}

float bell(float x, float center, float before, float after) {
	float d = (x - center) * (x < center ? before : after);
	return exp(-0.5 * d * d);
}

// CIE color matching functions for a wavelength in nanometers. Fit by Wyman et al., 2013.
float3 wavelength_color(float w) {
	float3 xyz = float3(
		0.362 * bell(w, 442.0, 0.0624, 0.0374) + 1.056 * bell(w, 599.8, 0.0264, 0.0323) - 0.065 * bell(w, 501.1, 0.0490, 0.0382),
		0.821 * bell(w, 568.8, 0.0213, 0.0247) + 0.286 * bell(w, 530.9, 0.0613, 0.0322),
		1.217 * bell(w, 437.0, 0.0845, 0.0278) + 0.681 * bell(w, 459.0, 0.0385, 0.0725));
	return float3(
		dot(xyz, float3( 3.2406, -1.5372, -0.4986)),
		dot(xyz, float3(-0.9689,  1.8758,  0.0415)),
		dot(xyz, float3( 0.0557, -0.2040,  1.0570)));
}

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void pattern_rows(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	const int   STEPS  = 96;
	const float LONGEST = 690, SHORTEST = 400;

	for (uint x = thread; x < WIDTH; x += THREADS) {
		// Radial falloff with the center at (0, 0).
		float2 p = float2(x, group.x);
		if (p.x >= WIDTH / 2)  p.x -= WIDTH;
		if (p.y >= HEIGHT / 2) p.y -= HEIGHT;

		float  distance = length(p);
		float3 sum      = 0;
		if (distance < constants.reach) {
			for (int i = 0; i < STEPS; i++) {
				float  wavelength = lerp(SHORTEST, LONGEST, (i + 0.5) / STEPS);
				float  scale      = 0.49 / constants.reach * SHORTEST / wavelength; // limited to the Nyquist frequency
				float2 wave       = p * scale * float2(WIDTH, HEIGHT);
				int2   corner     = int2(floor(wave));
				float2 part       = wave - corner;
				float  light      = lerp(
					lerp(power(corner),              power(corner + int2(1, 0)), part.x),
					lerp(power(corner + int2(0, 1)), power(corner + int2(1, 1)), part.x), part.y);
				sum += light * scale * scale * wavelength_color(wavelength);
			}
			// The undiffracted central peak is the image itself, so it is excluded.
			sum = max(sum, 0) * smoothstep(1, 4, distance) * smoothstep(1, 0.7, distance / constants.reach);
		}
		line[x] = float4(sum, 0);
	}
	forward(thread, WIDTH);
	for (uint x = thread; x < WIDTH; x += THREADS) constants.pattern[cell_at(x, group.x)] = pack_cell(line[x]);
}

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void pattern_columns(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	transform_columns(constants.pattern, thread, group.x);
}

// ---- 3

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void picture_rows(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	uint2 full;
	texture_size(constants.image, full);
	// 2 x 2 bilinear samples that cover all pixels, to prevent flickering of small highlights.
	int2 taps = int2(ceil(float2(full) / constants.size / 2));

	for (uint x = thread; x < WIDTH; x += THREADS) {
		float4 cell = 0;
		if (x < constants.size.x) {
			for (int j = 0; j < taps.y; j++) {
				for (int i = 0; i < taps.x; i++) {
					float2 uv    = (float2(x, group.x) + (float2(i, j) + 0.5) / taps) / constants.size;
					float3 light = sample_texture_mipmap(constants.image, Sampler.Linear_Clamp, uv, 0).rgb;
					if (all(isfinite(light))) cell.rgb += light; // a single NaN would contaminate the whole transform
				}
			}
			cell = float4(cell.rgb / (taps.x * taps.y), 1);
		}
		line[x] = cell;
	}
	forward(thread, WIDTH);
	for (uint x = thread; x < WIDTH; x += THREADS) constants.cells[cell_at(x, group.x)] = pack_cell(line[x]);
}

// ---- 4

/*
The PSF is point-symmetric, so its transform is real. Red and green are packed into one complex signal. Separating them requires the frequencies x
and -x, so each group processes both columns.
*/
[shader("compute")]
[numthreads(THREADS, 1, 1)]
void columns(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	uint a = place(group.x, WIDTH);
	uint b = place((WIDTH - group.x) % WIDTH, WIDTH);

	for (uint i = thread; i < WIDTH; i += THREADS) {
		uint y = i % HEIGHT;
		line[i] = y < constants.size.y ? unpack_cell(constants.cells[cell_at(i < HEIGHT ? a : b, y)]) : 0;
	}
	forward(thread, HEIGHT);

	// The DC component is the total energy, which normalizes the PSF.
	float3 total = unpack_cell(constants.pattern[0]).xyz * (float(WIDTH) * float(HEIGHT));
	for (uint y = thread; y < HEIGHT; y += THREADS) {
		uint   i = place(y, HEIGHT), j = place((HEIGHT - y) % HEIGHT, HEIGHT);
		float3 p = unpack_cell(constants.pattern[cell_at(a, i)]).xyz / total;

		float4 one = line[i], other = line[HEIGHT + j];
		float2 mirrored = float2(other.x, -other.y);
		float2 red      = (one.xy + mirrored) / 2 * p.x;
		float2 green    = (one.xy - mirrored) / 2 * p.y; // times i
		line[i]          = float4(red + green, one.zw * p.z);
		line[HEIGHT + j] = float4((red - green) * float2(1, -1), other.zw * p.z);
	}
	inverse(thread, HEIGHT);

	for (uint i = thread; i < (a == b ? HEIGHT : WIDTH); i += THREADS) {
		uint y = i % HEIGHT;
		if (y < constants.size.y) constants.cells[cell_at(i < HEIGHT ? a : b, y)] = pack_cell(line[i]);
	}
}

// ---- 5

[shader("compute")]
[numthreads(THREADS, 1, 1)]
void back(uint thread : SV_GroupIndex, uint3 group : SV_GroupID) {
	for (uint x = thread; x < WIDTH; x += THREADS) line[x] = unpack_cell(constants.cells[cell_at(x, group.x)]);
	inverse(thread, WIDTH);
	for (uint x = thread; x < constants.size.x; x += THREADS) constants.cells[cell_at(x, group.x)] = pack_cell(max(line[x], 0));
}
