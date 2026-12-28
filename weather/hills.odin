package weather

import "core:math"

// Orographic perturbation of the wind at a point, relative to the wind speed.
Flow :: struct {
	up:     f64, // vertical component
	faster: f64, // increase of the horizontal component
}

FLOW_SAMPLES  :: 12
LOWEST_FLOW   :: 40.0 // m. Below this, the flow is dominated by unmodeled roughness elements.

/*
Linear potential flow over terrain: each Fourier component of the elevation induces a perturbation that decays exponentially with height, faster for
short wavelengths. At 1000 m a hill has no effect, while a mountain range still does.

In the spatial domain this is a convolution of the elevation profile with the Poisson kernel, which only depends on the distance divided by the height.
A small number of elevation samples along the wind direction is therefore sufficient.

`flow_distances` returns the sample positions in m from the point, positive downwind. `height` is AGL.
*/
flow_distances :: proc(height: f64) -> (distances: [FLOW_SAMPLES]f64) {
	for &d, i in distances { d = max(height, LOWEST_FLOW) * math.tan(flow_angle(i)) }
	return
}

// `land` contains the elevations at these positions.
flow_over :: proc(land: [FLOW_SAMPLES]f64, height: f64) -> (flow: Flow) {
	for h, i in land {
		sin, cos := math.sincos(2 * flow_angle(i))
		flow.up     += h * sin
		flow.faster += h * cos
	}
	scale := 1 / (FLOW_SAMPLES * max(height, LOWEST_FLOW))
	flow.up     *= scale
	flow.faster *= scale

	// Clamped, as the linearization is only valid for gentle slopes.
	flow.up    /= math.sqrt(1 + flow.up * flow.up * 2)
	flow.faster = clamp(flow.faster, -0.7, 0.8)
	return
}

// Uniform in angle as seen from the point, from the nadir to near the horizon on both sides.
@(private)
flow_angle :: proc(i: int) -> f64 {
	return ((f64(i) + 0.5) / FLOW_SAMPLES - 0.5) * math.PI
}
