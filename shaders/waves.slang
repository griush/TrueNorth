/*
Ocean waves by FFT synthesis, according to Tessendorf. The statistics follow empirical wave spectra, which describe the energy per wavelength as a function
of the wind. Runs once per frame:

	1. rows:    evaluates the amplitude and phase of 256 x 256 waves per cascade, and transforms the rows.
	2. columns: transforms the columns, with the same FFT as bloom.slang.
	3. maps:    writes displacement, slopes and foam to textures.

Water particles follow circular orbits, so horizontal displacement is included as well, which sharpens the crests.
*/
import frame;
import bindless;
import numbers;
import screen;

// Must match Waves_Constants in sea.odin.
struct Waves_Constants {
	float4 *cells;         // 2 layers of 256 x 256 per cascade
	float2  wind;          // m/s, direction of motion
	float2  swell;         // direction of motion, scaled by its height in m
	float3  sizes;         // m, of the cascades
	float   time;          // s
	float   keep;          // remaining fraction of the foam of the previous frame
	uint    square;        // cascade index, for `maps`
	uint    before;        // texture: slopes of the previous frame
};
[[vk::push_constant]] ConstantBuffer<Waves_Constants> constants;

static const float GRAVITY = 9.81;
static const uint  N       = WAVE_PIXELS;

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

// Dispersion relation: angular frequency in rad/s for the wave number `k` in rad/m. Includes surface tension, which dominates for wavelengths of a few
// centimeters.
float frequency(float k) { return sqrt(GRAVITY * k * (1 + k * k / (363.0 * 363.0))); }

/*
Energy density for the wave vector `k`. Wind waves use the JONSWAP spectrum, measured in the North Sea in 1973, for a fully developed sea.

Swell originates in distant storms, and has a narrow spectrum due to dispersion.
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
		// Directional spreading: narrow for long waves, and wide for short ones.
		float narrow = clamp(9 * pow(r, 2.5), 0.7, 9);
		float toward = 0.5 + 0.5 * dot(direction, constants.wind / wind); // cos² of half the angle
		float spread = sqrt(narrow + 0.3) / (2 * sqrt(PI)) * pow(max(toward, 1e-6), narrow);
		// Jacobian from frequency to wave vector.
		float change = GRAVITY * (1 + 3 * size * size / (363.0 * 363.0)) / (2 * w);
		sum += s * spread * change / size;
	}

	float swell = length(constants.swell);
	if (swell > 0.01) {
		const float LENGTH = 140; // m
		float2 off = (k - constants.swell / swell * (2 * PI / LENGTH)) / 0.005;
		sum += swell * swell / 16 / (2 * PI * 0.005 * 0.005) * exp(-0.5 * dot(off, off));
	}
	return sum;
}

// Complex amplitude of a wave. Each cascade covers a separate wavelength band.
float2 start(int2 wave, uint square) {
	float  step = 2 * PI / constants.sizes[square];
	float2 k    = wave * step;
	float  size = length(k);
	const float LONGEST = 6; // minimum number of waves per cascade, to hide the repetition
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
FFT of 4 complex signals. Cells must be in the order of `place`. The outputs are real, so each complex signal contains two of them, in x and y.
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

	// Frequencies are quantized to a common period, which keeps the time bounded. The conjugate wave vector is added, for a real result.
	const float PERIOD = 2048;
	float  w = floor(frequency(size) * PERIOD / (2 * PI)) * constants.time / PERIOD;
	float  angle = 2 * PI * frac(w);
	float2 t = float2(cos(angle), -sin(angle));
	float2 there = start(-wave, square);
	float2 h = multiply(start(wave, square), t) + multiply(float2(there.x, -there.y), float2(t.x, -t.y));

	// The slope is the amplitude times i * k. The horizontal displacement has a phase offset of 90 degrees.
	float2 side = times_i(h) / size;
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
	return float4(screen_corner(index), 0, 1);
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

	// Correction of the slope for the horizontal displacement.
	float2 slope = b.xy / max(1 + b.zw, 0.3);

	// Jacobian of the displacement. Low values indicate folding, where the wave breaks. Strong wind lowers the threshold.
	float space  = (1 + b.z) * (1 + b.w) - a.w * a.w;
	float breaks = saturate((0.61 + 0.022 * length(constants.wind) - space) * 2.5);
	float before = sample_texture_mipmap(constants.before, Sampler.Nearest_Clamp, position.xy / N, 0).w;

	Maps maps;
	maps.offsets = float4(a.xyz, 0);
	maps.slopes  = float4(slope, dot(slope, slope), max(min(before, 1) * constants.keep, breaks));
	return maps;
}
