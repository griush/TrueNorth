package weather

import "core:math"

/*
This package defines the distribution of clouds, but not their rendering. Cumulus clouds form where thermals reach the condensation level, so both
share the same random sequence as shaders/cloud_map.slang.
*/
Clouds :: struct {
	kind:      Cloud_Kind,
	cover:     f64, // cloud cover, 0 to 1
	base:      f64, // m MSL, cloud base
	thickness: f64, // m, maximum
	high:      f64, // cirrus cover at 9 km, 0 to 1
}

// Must match shaders/common/cloud_field.slang.
Cloud_Kind :: enum u32 {
	Cumulus,       // convective, isolated
	Stratocumulus, // stratiform layer with rolls
	Stratus,       // uniform layer
}

// Fraction of the sky with opaque cover: 0 for direct sunlight on most of the ground, 1 for a closed layer.
overcast :: proc(c: Clouds) -> f64 {
	return math.smoothstep(0.55, 1.0, c.cover) * clamp(c.thickness / 500, 0, 1)
}
