// How bloom.slang stores its images.
module bloom_cells;

import numbers;

// Powers of 2, and WIDTH must be HEIGHT * 2: see `line` in bloom.slang. Must match BLOOM_GRID in bloom.odin.
public static const uint WIDTH  = 2048;
public static const uint HEIGHT = 1024;

/*
Row after row would be simple, but then the next cell of a column is 16 KB away. GPUs read memory in pieces of at least 64 bytes, or 8
cells, and would throw away 7 of them. So we put 8 cells of the same column together, and rows still work well, as the GPU does
many of them at the same time.
*/
public uint cell_at(uint x, uint y) {
	return (y / 8 * WIDTH + x) * 8 + y % 8;
}

/*
A cell is 4 numbers in 64 bits. As 4 halves, each would have only 11 bits for its digits. That's too coarse when the Sun is in the picture: next to it
there would be a line of colored noise. So all 4 share the exponent (8 bits) of the largest one, and have 14 bits each.
*/
public uint2 pack_cell(float4 v) {
	float4 size     = abs(v);
	uint   exponent = clamp(asuint(max(max(size.x, size.y), max(size.z, size.w))) >> 23, 20, 250);
	uint4  digits   = uint4(int4(round(v / asfloat((exponent + 1) << 23) * 8191))) & 0x3fff;
	return uint2(digits.x | digits.y << 14 | exponent << 28, digits.z | digits.w << 14 | (exponent >> 4) << 28);
}

public float4 unpack_cell(uint2 v) {
	uint exponent = v.x >> 28 | (v.y >> 28) << 4;
	int4 digits   = int4(uint4(v.x << 18, v.x << 4, v.y << 18, v.y << 4)) >> 18; // with their sign
	return digits * (asfloat((exponent + 1) << 23) / 8191);
}
