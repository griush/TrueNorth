/*
Makes the waves of the sea, once per frame, as real simulators do since Jerry Tessendorf's work for Titanic and Waterworld.

The sea looks random, but it has rules. Long waves are fast and short ones slow. And oceanographers measured how much energy waves of
each length have, for every wind: the "spectrum". So:

	1. rows:    decide how strong each wave is now, and in which direction it goes. A square has 256 x 256 of them.
	2. columns: add them all up. That is the same transform as in bloom.slang, the FFT.
	3. maps:    write the result to textures: how far the water moves, how steep it is, and where it breaks.

A wave doesn't just go up and down. Water goes around in circles, so it also moves towards the crests, and that makes them sharp.
*/
import frame;
import bindless;

// Must match Waves_Constants in sea.odin.
struct Waves_Constants {
	float4 *cells;         // for each square, 2 layers of 256 x 256
	float2  wind;          // m/s, where it blows to
	float2  swell;         // direction where it goes to, times its height in meters
	float3  sizes;         // of the squares, in meters
	float   time;          // s
	float   height;        // of the waves: 1 is what the wind makes
	float   sharpness;     // how much water moves towards the crests
	float   keep;          // part of the foam of the last frame that is still there
	float   foam;
	uint    square;        // for `maps`
	uint    before;        // texture: slopes of the last frame
};
[[vk::push_constant]] ConstantBuffer<Waves_Constants> constants;

static const float PI      = 3.14159265;
static const float GRAVITY = 9.81;
static const uint  N       = WAVE_PIXELS;

float2 multiply(float2 a, float2 b) { return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x); }
float2 times_i(float2 a) { return float2(-a.y, a.x); }

// ---- 1

float2 random(uint3 at) {
	uint h = at.x * 0x8DA6B343u + at.y * 0xD8163841u + at.z * 0xCB1AB31Fu;
	h = (h ^ (h >> 15)) * 0x2C1B3C6Du;
	h = (h ^ (h >> 12)) * 0x297A2D39u;
	h ^= h >> 15;
	uint g = (h ^ 0x9E3779B9u) * 0x85EBCA6Bu;
	g ^= g >> 13;
	return float2((h & 0xFFFFFF) + 1, g & 0xFFFFFF) / 16777216.0;
}

// How often a wave of this length passes, in radians per second. `k` is how many radians it has per meter. Ripples of a few
// centimeters are held flat by the skin of the water, and not by gravity, which makes them faster.
float frequency(float k) { return sqrt(GRAVITY * k * (1 + k * k / (363.0 * 363.0))); }

/*
The energy of waves in direction `k`. For the wind it's the "JONSWAP" spectrum, from measurements in the North Sea in 1973, for wind
that has blown for long over a large sea.

Swell comes from storms far away. On the way, waves of other lengths fell behind, so it's all alike.
*/
float energy(float2 k) {
	float size = length(k);
	float2 direction = k / size;

	float sum  = 0;
	float wind = length(constants.wind);
	if (wind > 0.1) {
		float w    = frequency(size);
		float peak = 0.855 * GRAVITY / wind;
		float r    = peak / w;
		float near = (w - peak) / ((w > peak ? 0.09 : 0.07) * peak);
		float bump = pow(1.7, exp(-0.5 * near * near));
		float s    = 0.0081 * GRAVITY * GRAVITY / pow(w, 5) * exp(-1.25 * r * r * r * r) * bump;
		// Long waves all go with the wind, and short ones in many directions.
		float narrow = clamp(9 * pow(r, 2.5), 0.7, 9);
		float toward = 0.5 + 0.5 * dot(direction, constants.wind / wind); // cos² of half the angle
		float spread = sqrt(narrow + 0.3) / (2 * sqrt(PI)) * pow(max(toward, 1e-6), narrow);
		// From "per frequency" to "per square of k": see how much the frequency changes with k.
		float change = GRAVITY * (1 + 3 * size * size / (363.0 * 363.0)) / (2 * w);
		sum += s * spread * change / size * constants.height * constants.height;
	}

	float swell = length(constants.swell);
	if (swell > 0.01) {
		const float LENGTH = 140; // m
		float2 off = (k - constants.swell / swell * (2 * PI / LENGTH)) / 0.005;
		sum += swell * swell / 16 / (2 * PI * 0.005 * 0.005) * exp(-0.5 * dot(off, off));
	}
	return sum;
}

// Strength and starting point of a wave, as a complex number. Every square only has waves that the others don't have.
float2 start(int2 wave, uint square) {
	float  step = 2 * PI / constants.sizes[square];
	float2 k    = wave * step;
	float  size = length(k);
	const float LONGEST = 6; // waves in a square, or you'd see that it repeats
	float lowest  = square == 0 ? 1e-6 : LONGEST * 2 * PI / constants.sizes[square];
	float highest = square == WAVE_SQUARES - 1 ? 1e6 : LONGEST * 2 * PI / constants.sizes[square + 1];
	if (size < lowest || size >= highest || any(wave == -int(N) / 2)) return 0;

	float2 r = random(uint3(wave & (N - 1), square));
	float2 normal = sqrt(-2 * log(r.x)) * float2(cos(2 * PI * r.y), sin(2 * PI * r.y));
	return normal * sqrt(energy(k)) * step / 2;
}


groupshared float4 line_a[N];
groupshared float4 line_b[N];

/*
The transform, for 4 complex numbers at once. Cells must be in the order of `place`. Our waves are real numbers, so one complex
transform gives two of them: one in x, and one in y.
*/
void inverse(uint thread) {
	for (uint size = 2; size <= N; size *= 2) {
		GroupMemoryBarrierWithGroupSync();
		uint   half = size / 2;
		uint   i = thread;
		if (i < N / 2) {
			uint   a = i / half * size + i % half, b = a + half;
			float  angle = 2 * PI * float(i % half) / float(size);
			float2 t = float2(cos(angle), sin(angle));
			float4 xa = line_a[a], xb = line_b[a];
			float4 ya = float4(multiply(line_a[b].xy, t), multiply(line_a[b].zw, t));
			float4 yb = float4(multiply(line_b[b].xy, t), multiply(line_b[b].zw, t));
			line_a[a] = xa + ya; line_a[b] = xa - ya;
			line_b[a] = xb + yb; line_b[b] = xb - yb;
		}
	}
	GroupMemoryBarrierWithGroupSync();
}

uint place(uint i) { return reversebits(i) >> (32 - 8); }

[shader("compute")]
[numthreads(256, 1, 1)]
void rows(uint3 group : SV_GroupID, uint thread : SV_GroupIndex) {
	uint square = group.y;
	int2 wave   = int2(thread, group.x);
	wave -= int2(wave.x >= int(N) / 2 ? N : 0, wave.y >= int(N) / 2 ? N : 0);

	float2 k    = wave * 2 * PI / constants.sizes[square];
	float  size = max(length(k), 1e-6);

	// Every wave starts over after this time, so that numbers stay small. Waves in the opposite direction are the other half of
	// each complex number: with both, the result is real.
	const float PERIOD = 2048;
	float  w = floor(frequency(size) * PERIOD / (2 * PI)) * constants.time / PERIOD;
	float  angle = 2 * PI * frac(w);
	float2 t = float2(cos(angle), -sin(angle));
	float2 there = start(-wave, square);
	float2 h = multiply(start(wave, square), t) + multiply(float2(there.x, -there.y), float2(t.x, -t.y));

	// Multiplying by i * k gives the slope. The movement to the side is a quarter of a wave behind the height.
	float2 side = times_i(h) / size * constants.sharpness;
	float2 east = side * k.x, north = side * k.y;
	float2 slope_x = times_i(h) * k.x, slope_y = times_i(h) * k.y;
	float2 xx = times_i(east) * k.x, yy = times_i(north) * k.y, xy = times_i(east) * k.y;
	uint i = place(thread);
	line_a[i] = float4(east + times_i(north), h + times_i(xy));
	line_b[i] = float4(slope_x + times_i(slope_y), xx + times_i(yy));

	inverse(thread);
	uint row = square * 2 * N * N + group.x * N;
	constants.cells[row + thread]         = line_a[thread];
	constants.cells[row + N * N + thread] = line_b[thread];
}

// ---- 2

[shader("compute")]
[numthreads(256, 1, 1)]
void columns(uint3 group : SV_GroupID, uint thread : SV_GroupIndex) {
	uint first = group.y * 2 * N * N + group.x;
	line_a[place(thread)] = constants.cells[first + thread * N];
	line_b[place(thread)] = constants.cells[first + N * N + thread * N];
	inverse(thread);
	constants.cells[first + thread * N]         = line_a[thread];
	constants.cells[first + N * N + thread * N] = line_b[thread];
}

// ---- 3

[shader("vertex")]
float4 maps_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return float4(index == 1 ? 3 : -1, index == 2 ? 3 : -1, 0, 1);
}

struct Maps {
	float4 offsets : SV_Target0; // see `wave_offset`
	float4 slopes  : SV_Target1; // see `wave_surface`
};

[shader("fragment")]
Maps maps_fragment(float4 position : SV_Position) {
	uint2  at = uint2(position.xy);
	uint   i  = constants.square * 2 * N * N + at.y * N + at.x;
	float4 a  = constants.cells[i], b = constants.cells[i + N * N];

	// The surface is stretched, so the slope changes too.
	float2 slope = b.xy / max(1 + b.zw, 0.3);

	// How much space a piece of water has left, after moving to the crest. If it's too little, the wave breaks.
	// Strong wind blows the tops off, so then it happens sooner.
	float space  = (1 + b.z) * (1 + b.w) - a.w * a.w;
	float breaks = saturate((0.55 + 0.012 * length(constants.wind) - space) * 2.5) * constants.foam;
	float before = sample_texture_mipmap(constants.before, Sampler.Nearest_Clamp, position.xy / N, 0).w;

	Maps maps;
	maps.offsets = float4(a.xyz, 0);
	maps.slopes  = float4(slope, dot(slope, slope), max(min(before, 1) * constants.keep, breaks));
	return maps;
}
