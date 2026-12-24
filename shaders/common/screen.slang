// For drawing over the whole screen, or a whole texture, and other things about pixels.
module screen;

public struct Screen_Varyings {
	public float4 position : SV_Position;
	public float2 uv       : UV;
};

// One triangle, large enough to cover the whole screen: corners at (-1, -1), (3, -1) and (-1, 3).
public float2 screen_corner(uint index) {
	return float2(index == 1 ? 3 : -1, index == 2 ? 3 : -1);
}

public Screen_Varyings screen_vertex(uint index) {
	float2 corner = screen_corner(index);
	return { float4(corner, 0, 1), float2(0.5 + corner.x / 2, 0.5 - corner.y / 2) };
}

// A square is two triangles, with these 6 corners.
public uint2 square_corner(uint index) {
	const uint2 CORNERS[6] = { uint2(0, 0), uint2(1, 0), uint2(0, 1), uint2(0, 1), uint2(1, 0), uint2(1, 1) };
	return CORNERS[index % 6];
}

// From 0 to 1. It looks random, but it's spread more evenly over neighboring pixels than real random numbers, so it's harder to
// see. "Interleaved gradient noise", by Jorge Jimenez.
public float pixel_noise(float2 pixel) {
	return frac(52.9829189 * frac(dot(pixel, float2(0.06711056, 0.00583715))));
}
