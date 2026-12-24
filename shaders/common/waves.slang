module waves;

import frame;
import bindless;

/*
How the surface of the water moves. shaders/waves.slang makes textures of it, and this reads them.

There are 3 squares of water, each with waves of other lengths, and each repeats forever. Together they look like they never
repeat, as their sizes have nothing in common.

Places on the water are in meters to the east and north of the camera. That is a flat map, so it's only right near the camera,
but further away nobody can tell.
*/
public float2 water_place(Frame_Constants *f, float3 relative) {
	return float2(dot(relative, f->east), dot(relative, f->north));
}

// How much a place moves east, north and up. Waves shorter than 2 * `spacing` meters are left out.
public float3 wave_offset(Sea *sea, float2 place, float spacing) {
	float3 sum = 0;
	for (int i = 0; i < WAVE_SQUARES; i++) {
		Wave_Square square = sea->squares[i];
		float mipmap = log2(max(spacing * WAVE_PIXELS / square.size, 1));
		if (mipmap > 7) continue;
		sum += sample_texture_mipmap(square.offsets, Sampler.Linear_Repeat, square.start + place / square.size, mipmap).xyz;
	}
	return sum;
}

// What light meets in one pixel.
public struct Wave_Surface {
	public float2 slope;     // of the surface on average, to the east and to the north: 1 is 45 degrees
	public float  roughness; // how much slopes differ inside of the pixel: the average of their squared difference
	public float  foam;      // how much there is, from breaking waves
};

/*
`dx` and `dy` are ddx and ddy of `place`. `size` makes waves lower: 1 for the sea, less on small water, where the wind has no space
to build up large waves.

Far away, a pixel has many waves. On average they are flat, but they don't reflect like a mirror: that is what `roughness` is for.
We know it because the texture also has the squares of the slopes. The average of the squares, minus the square of the average, is
the variance.
*/
public Wave_Surface wave_surface(Sea *sea, float2 place, float2 dx, float2 dy, float size) {
	Wave_Surface surface;
	surface.slope     = 0;
	surface.roughness = sea->roughness;
	surface.foam      = 0;
	for (int i = 0; i < WAVE_SQUARES; i++) {
		Wave_Square square = sea->squares[i];
		float  amount = i == 0 ? size * size : size; // long waves need the most space
		float4 texel  = sample_texture_gradient(square.slopes, Sampler.Sharp_Repeat, square.start + place / square.size, dx / square.size, dy / square.size);
		surface.slope     += texel.xy * amount;
		surface.roughness += max(texel.z - dot(texel.xy, texel.xy), 0) * amount * amount;
		surface.foam      += texel.w * amount * (i == WAVE_SQUARES - 1 ? 0.5 : 1); // the smallest waves only make a few bubbles
	}
	return surface;
}
