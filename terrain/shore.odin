package terrain

import "core:compress/deflate"
import "core:math"

/*
How far every sample is from the coast: negative in the sea, positive on land. Counted in steps of an eighth of the distance between
samples, so it stops at 16 samples from the coast, which is 300 m at level 11.

Only knowing "land" or "sea" would make a coast of little squares. With distances, a point halfway between 3 m in the sea and 9 m on
land is known to be on land, so we find the coast much more exactly than one sample. It's called a "signed distance field", and games
use the same trick to draw sharp letters from small images. Besides, water gets deeper with the distance.
*/
Shore :: [STRIDE * STRIDE]i8 // in the order of Heights

SHORE_STEPS :: 8 // for each sample

shore_from_meters :: proc(meters, spacing: f64) -> i8 {
	return i8(clamp(math.floor(meters / spacing * SHORE_STEPS), -128, 127))
}

// Never 0, as the coast is between two steps.
shore_to_meters :: proc(shore: i8, spacing: f64) -> f64 {
	return (f64(shore) + 0.5) * spacing / SHORE_STEPS
}

// For tiles that don't have it: from which samples are sea, so the coast is always halfway between two samples.
shore_from_heights :: proc(header: Header, heights: ^Heights, shore: ^Shore) {
	sea := height_to_sample(header, 0)
	distance := new([STRIDE * STRIDE]f32, context.temp_allocator)
	for &d in distance { d = 16 }

	// Go over all samples in reading order, and then backwards. Each looks at the neighbors that were done before it. That is enough
	// for the shortest way to go anywhere.
	for pass in 0..<2 {
		for n in 0..<STRIDE * STRIDE {
			i    := n if pass == 0 else STRIDE * STRIDE - 1 - n
			x, y := i % STRIDE, i / STRIDE
			side := 1 if pass == 0 else -1
			for step in ([4][2]int{{-1, 0}, {-1, -1}, {0, -1}, {1, -1}}) {
				from := [2]int{x, y} + step * side
				if from.x < 0 || from.y < 0 || from.x >= STRIDE || from.y >= STRIDE { continue }
				j   := from.y * STRIDE + from.x
				far := f32(math.SQRT_TWO) if step.x != 0 && step.y != 0 else 1
				if (heights[i] == sea) != (heights[j] == sea) && heights[i] != NO_DATA && heights[j] != NO_DATA {
					distance[i] = min(distance[i], far / 2)
					distance[j] = min(distance[j], far / 2)
				} else {
					distance[i] = min(distance[i], distance[j] + far)
				}
			}
		}
	}
	for d, i in distance { shore[i] = shore_from_meters(f64(-d if heights[i] == sea else d), 1) }
}

@(private)
_shore_predict :: proc "contextless" (shore: ^Shore, i: int) -> u8 {
	x, y := i % STRIDE, i / STRIDE
	left  := u8(shore[i - 1]) if x > 0 else 0
	below := u8(shore[i - STRIDE]) if y > 0 else 0
	if x == 0 { return below }
	if y == 0 { return left }
	return left + below - u8(shore[i - STRIDE - 1])
}

// As for heights: only store how wrong a prediction is.
@(require_results)
shore_compress :: proc(shore: ^Shore, allocator := context.allocator) -> (compressed: []u8, err: Error) {
	wrong := make([]u8, len(Shore), context.temp_allocator) or_return
	for s, i in shore { wrong[i] = u8(s) - _shore_predict(shore, i) }
	out := make([dynamic]u8, allocator)
	if deflate_err := deflate.compress_raw_to_dynamic(&out, wrong, .Best); deflate_err != nil {
		delete(out)
		return nil, deflate_err
	}
	return out[:], nil
}

@(require_results)
shore_decompress :: proc(compressed: []u8, shore: ^Shore) -> Error {
	N :: len(Shore)
	bytes := make([dynamic]u8, 0, N, context.temp_allocator)
	deflate.decompress_raw(&bytes, compressed, N, {max_output_size = N}, context.temp_allocator) or_return
	if len(bytes) != N { return .Corrupt }
	for b, i in bytes { shore[i] = i8(b + _shore_predict(shore, i)) }
	return nil
}
