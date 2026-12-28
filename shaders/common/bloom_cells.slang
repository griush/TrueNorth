// Storage format of the images in bloom.slang.
module bloom_cells;

import numbers;

// Powers of 2, with WIDTH = HEIGHT * 2, see `line` in bloom.slang. Must match BLOOM_GRID in bloom.odin.
public static const uint WIDTH  = 2048;
public static const uint HEIGHT = 1024;

/*
Memory layout: in row-major order, vertically adjacent cells are 16 KB apart, so 7 of 8 cells per 64-byte cache line would be wasted in column passes.
Blocks of 8 cells of the same column are stored contiguously. Row passes remain efficient, as many rows are processed in parallel.
*/
public uint cell_at(uint x, uint y) {
	return (y / 8 * WIDTH + x) * 8 + y % 8;
}

/*
A cell stores 4 values in 64 bits with a shared exponent of 8 bits and mantissas of 14 bits. Half floats only have 11 bits of precision, which causes
visible color noise next to the Sun.
*/
public uint2 pack_cell(float4 v) {
	float4 size     = abs(v);
	uint   exponent = clamp(asuint(max(max(size.x, size.y), max(size.z, size.w))) >> 23, 20, 250);
	uint4  digits   = uint4(int4(round(v / asfloat((exponent + 1) << 23) * 8191))) & 0x3fff;
	return uint2(digits.x | digits.y << 14 | exponent << 28, digits.z | digits.w << 14 | (exponent >> 4) << 28);
}

public float4 unpack_cell(uint2 v) {
	uint exponent = v.x >> 28 | (v.y >> 28) << 4;
	int4 digits   = int4(uint4(v.x << 18, v.x << 4, v.y << 18, v.y << 4)) >> 18; // sign extended
	return digits * (asfloat((exponent + 1) << 23) / 8191);
}
