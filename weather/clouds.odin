package weather

import "core:math"

/*
What clouds look like is not the business of this package, but where they are is. When a thermal gets so high that its water
condenses, that is a cumulus. So those are where the thermals are, as shaders/cloud_map.slang uses the same random numbers.
*/
Clouds :: struct {
	kind:      Cloud_Kind,
	cover:     f64, // how much of the sky they hide, 0 to 1
	base:      f64, // m above the sea, where they start
	thickness: f64, // m, of the tallest ones
	high:      f64, // how many thin clouds of ice there are at 9 km, 0 to 1
}

// Must match shaders/common/cloud_field.slang.
Cloud_Kind :: enum u32 {
	Cumulus,       // white heaps, on a sunny day
	Stratocumulus, // a layer of flat rolls
	Stratus,       // one gray layer
}

// 0 when the Sun shines on most of the ground, 1 when the whole sky is gray.
overcast :: proc(c: Clouds) -> f64 {
	return math.smoothstep(0.55, 1.0, c.cover) * clamp(c.thickness / 500, 0, 1)
}
