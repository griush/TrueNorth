// How bloom.slang stores its images.
module bloom_cells;

// Powers of 2, and WIDTH must be HEIGHT * 2: see `line` in bloom.slang. Must match BLOOM_GRID in bloom.odin.
public static const uint WIDTH  = 2048;
public static const uint HEIGHT = 1024;

/*
Row after row would be simple, but then the next cell of a column is 32 KB away. GPUs read memory in pieces of 128 bytes, or 8
cells, and would throw away 7 of them. So we put 8 cells of the same column together, and rows still work well, as the GPU does
many of them at the same time.
*/
public uint cell_at(uint x, uint y) {
	return (y / 8 * WIDTH + x) * 8 + y % 8;
}
