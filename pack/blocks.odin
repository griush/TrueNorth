package pack

import "core:math"
import "core:math/linalg"

// Compressing images for the graphics card. Used by the terrain generator too.

to_linear :: proc(value: f32) -> f32 {
	return value / 12.92 if value <= 0.04045 else math.pow((value + 0.055) / 1.055, 2.4)
}

from_linear :: proc(value: f32) -> f32 {
	return value * 12.92 if value <= 0.0031308 else 1.055 * math.pow(value, 1 / 2.4) - 0.055
}

// Makes the next mipmap in place: each pixel is the average of 4.
halve :: proc(level: []$T, size, half: [2]int) {
	for y in 0..<half.y {
		for x in 0..<half.x {
			x1, y1 := min(x * 2 + 1, size.x - 1), min(y * 2 + 1, size.y - 1)
			level[y * half.x + x] = (level[y * 2 * size.x + x * 2] + level[y * 2 * size.x + x1] +
			                         level[y1 * size.x + x * 2]    + level[y1 * size.x + x1]) / 4
		}
	}
}

/*
BC1: each block of 4 x 4 pixels has two colors of 16 bits, and for each pixel 2 bits that choose one of those, or one of two mixes of them. So
we look for the line through the colors of a block that fits them best. `colors` are linear.
*/
append_bc1_block :: proc(output: ^[dynamic]u8, colors: []$T, size, corner: [2]int) {
	left, top := corner.x, corner.y
	block: [16][3]f32
	middle: [3]f32
	for &color, i in block {
		x, y := min(left + i % 4, size.x - 1), min(top + i / 4, size.y - 1)
		for &channel, c in color { channel = from_linear(colors[y * size.x + x][c]) }
		middle += color / 16
	}

	// Which way do the colors differ most? Multiplying a direction by this matrix a few times finds it.
	spread: matrix[3, 3]f32
	for color in block { spread += linalg.outer_product(color - middle, color - middle) }
	direction := [3]f32{0.3, 0.6, 0.1}
	for _ in 0..<8 {
		direction = spread * direction
		length   := linalg.length(direction)
		if length < 1e-12 { break }
		direction /= length
	}
	low, high: f32
	for color in block {
		t := linalg.dot(color - middle, direction)
		low, high = min(low, t), max(high, t)
	}

	a, b := to_565(middle + direction * high), to_565(middle + direction * low)
	if a < b { a, b = b, a } // this order means "two mixes", the other "one mix, and black"
	palette := [4][3]f32{0 = from_565(a), 1 = from_565(b)}
	palette[2] = (palette[0] * 2 + palette[1]) / 3
	palette[3] = (palette[0] + palette[1] * 2) / 3
	choices: u32
	if a != b {
		for color, i in block {
			best, best_distance := 0, math.INF_F32
			for option, o in palette {
				if d := linalg.length2(option - color); d < best_distance { best, best_distance = o, d }
			}
			choices |= u32(best) << uint(i * 2)
		}
	}
	append(output, u8(a), u8(a >> 8), u8(b), u8(b >> 8))
	append(output, u8(choices), u8(choices >> 8), u8(choices >> 16), u8(choices >> 24))
}

// 5 bits of red, 6 of green, 5 of blue.
to_565 :: proc(color: [3]f32) -> u16 {
	c := linalg.clamp(color, 0, 1)
	return u16(c.r * 31 + 0.5) << 11 | u16(c.g * 63 + 0.5) << 5 | u16(c.b * 31 + 0.5)
}

from_565 :: proc(color: u16) -> [3]f32 {
	return {f32(color >> 11) / 31, f32(color >> 5 & 63) / 63, f32(color & 31) / 31}
}

// BC4: like BC1 for a single channel, which becomes `value * scale + offset`. Two numbers of 8 bits, and 3 bits for each pixel that choose one
// of those, or one of 6 steps between them. BC3 is one of these for alpha and then a BC1, and BC5 is two of these.
append_bc4_block :: proc(output: ^[dynamic]u8, image: []$T, size, corner: [2]int, channel: int, scale, offset: f32) {
	block: [16]f32
	low, high := f32(1), f32(0)
	for &value, i in block {
		x, y := min(corner.x + i % 4, size.x - 1), min(corner.y + i / 4, size.y - 1)
		value = clamp(image[y * size.x + x][channel] * scale + offset, 0, 1)
		low, high = min(low, value), max(high, value)
	}
	a, b := u8(high * 255 + 0.5), u8(low * 255 + 0.5)
	choices: u64
	if a != b { // the first one is larger, which means that there are 6 steps
		for value, i in block {
			step := int(math.round((f32(a) - value * 255) / f32(int(a) - int(b)) * 7))
			step  = clamp(step, 0, 7)
			choices |= u64(0 if step == 0 else 1 if step == 7 else step + 1) << uint(i * 3)
		}
	}
	append(output, a, b)
	for i in 0..<6 { append(output, u8(choices >> uint(i * 8))) }
}
