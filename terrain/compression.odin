package terrain

import "base:runtime"
import "core:compress/deflate"

// Everything in our files is compressed with "deflate", as in zip files and PNG images.

@(private, require_results)
_compress :: proc(bytes: []u8, allocator: runtime.Allocator, strategy := deflate.Strategy.Default) -> (compressed: []u8, err: Error) {
	out := make([dynamic]u8, allocator)
	if deflate_err := deflate.compress_raw_to_dynamic(&out, bytes, .Best, {}, strategy); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

// Other people make these files too, so it's an error if there are more or fewer than `size` bytes.
@(private, require_results)
_decompress :: proc(compressed: []u8, size: int, allocator: runtime.Allocator) -> (bytes: []u8, err: Error) {
	out := make([dynamic]u8, 0, size, allocator)
	defer if err != nil { delete(out) }
	deflate.decompress_raw(&out, compressed, size, {max_output_size = size}, allocator) or_return
	if len(out) != size { return nil, .Corrupt }
	return out[:], nil
}
