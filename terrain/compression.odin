package terrain

import "base:runtime"
import "core:compress/deflate"

// All file contents are compressed with DEFLATE.

@(private, require_results)
_compress :: proc(bytes: []u8, allocator: runtime.Allocator, strategy := deflate.Strategy.Default) -> (compressed: []u8, err: Error) {
	out := make([dynamic]u8, allocator)
	if deflate_err := deflate.compress_raw_to_dynamic(&out, bytes, .Best, {}, strategy); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

// Untrusted input: any size other than `size` bytes is an error.
@(private, require_results)
_decompress :: proc(compressed: []u8, size: int, allocator: runtime.Allocator) -> (bytes: []u8, err: Error) {
	out := make([dynamic]u8, 0, size, allocator)
	defer if err != nil { delete(out) }
	deflate.decompress_raw(&out, compressed, size, {max_output_size = size}, allocator) or_return
	if len(out) != size { return nil, .Corrupt }
	return out[:], nil
}

// Byte shuffle: groups the n-th bytes of all elements, as these correlate more than adjacent bytes. A trailing partial element is left in
// place.
@(private, require_results)
_split_blocks :: proc(bytes: []u8, block: int, allocator: runtime.Allocator) -> (split: []u8, err: runtime.Allocator_Error) {
	split = make([]u8, len(bytes), allocator) or_return
	count := len(bytes) / block
	for i in 0..<count * block { split[i % block * count + i / block] = bytes[i] }
	copy(split[count * block:], bytes[count * block:])
	return
}

@(private)
_join_blocks :: proc(split, bytes: []u8, block: int) {
	count := len(bytes) / block
	for i in 0..<count * block { bytes[i] = split[i % block * count + i / block] }
	copy(bytes[count * block:], split[count * block:])
}
