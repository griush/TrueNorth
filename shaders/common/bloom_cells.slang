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
A cell is 4 halves. Transforming adds up a whole line of them, so with the Sun in it that gets too large for a half. It's still too large
after this when the picture is nearly all Sun, and then a bit less light is better than infinite light.
*/
static const float SMALLER = 1.0 / 256;
public uint2  pack_cell(float4 v)  { return pack_halves(clamp(v * SMALLER, -65000, 65000)); }
public float4 unpack_cell(uint2 v) { return unpack_halves(v) / SMALLER; }
