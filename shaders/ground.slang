/*
An endless flat ground with a grid, and the sky. There is no geometry: for every pixel we follow
the line of sight, and calculate where it hits the ground.
*/

struct Ground_Constants {
	float3 right;
	float3 up;
	float3 forward;
	float2 grid_offset;
	float  height;
	float  near;
};

[[vk::push_constant]] ConstantBuffer<Ground_Constants> constants;

static const float3 GROUND  = float3(0.10, 0.13, 0.08);
static const float3 LINE    = float3(0.35, 0.40, 0.30);
static const float3 HORIZON = float3(0.55, 0.68, 0.80);
static const float3 ZENITH  = float3(0.10, 0.25, 0.60);

static const float VISIBILITY = 15000; // meters
static const float LINE_WIDTH = 0.02;  // meters, from the center to the edge

struct Varyings {
	float4 position  : SV_Position;
	float3 direction : DIRECTION; // line of sight. Advances 1 meter along `forward`, so it is not of length 1.
};

// One triangle, large enough to cover the whole screen: corners at (-1, -1), (3, -1) and (-1, 3).
[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	float2 corner = float2(index == 1 ? 3 : -1, index == 2 ? 3 : -1);

	Varyings output;
	output.position  = float4(corner, 0, 1);
	output.direction = constants.forward + constants.right * corner.x + constants.up * corner.y;
	return output;
}

struct Pixel {
	float4 color : SV_Target;
	float  depth : SV_Depth;
};

/*
How much of this pixel is covered by lines that are `spacing` apart, from 0 to 1. `footprint` is the size
of the pixel on the ground. Lines are always at least a pixel wide, or they would flicker. They fade out
in the distance before there are so many per pixel that they blur together.
*/
float grid(float2 position, float2 footprint, float spacing) {
	float2 width    = max(footprint, LINE_WIDTH);
	float2 distance = abs(frac(position / spacing + 0.5) - 0.5) * spacing; // to the nearest line
	float2 cover    = saturate(1 - distance / width) * saturate(spacing / (footprint * 8) - 0.5);
	return max(cover.x, cover.y);
}

[shader("fragment")]
Pixel fragment_main(Varyings input) {
	float3 direction = input.direction;
	float  steepness = normalize(direction).z;

	Pixel output;
	float3 sky   = lerp(HORIZON, ZENITH, sqrt(saturate(steepness)));
	output.color = float4(sky, 1);
	output.depth = 0; // infinitely far

	// Distance along `forward` to the ground. Negative is behind us: this pixel shows the sky.
	float distance = -constants.height / direction.z;

	// ddx and ddy are the difference with the neighboring pixel. They must be calculated before
	// any branch, because the neighbor could take the other one.
	float2 relative  = direction.xy * distance;
	float2 footprint = max(abs(ddx(relative)), abs(ddy(relative)));

	if (distance > constants.near) {
		float2 position = relative + constants.grid_offset;
		float  lines = 0;
		lines = max(lines, grid(position, footprint, 1)    * 0.3);
		lines = max(lines, grid(position, footprint, 10)   * 0.5);
		lines = max(lines, grid(position, footprint, 100)  * 0.75);
		lines = max(lines, grid(position, footprint, 1000));

		// Air scatters light: the further away, the more everything takes the color of the horizon.
		float haze = 1 - exp(-length(direction) * distance / VISIBILITY);

		output.color = float4(lerp(lerp(GROUND, LINE, lines), HORIZON, haze), 1);
		output.depth = constants.near / distance; // the same as camera_matrix in camera.odin
	}
	return output;
}
