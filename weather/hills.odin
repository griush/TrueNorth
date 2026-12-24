package weather

import "core:math"

// What hills do to the wind at some point, as parts of its speed.
Flow :: struct {
	up:     f64, // how much it goes up
	faster: f64, // how much faster it is than over flat land
}

FLOW_SAMPLES  :: 12
LOWEST_FLOW   :: 40.0 // m. Closer to the ground, trees and houses decide what the wind does, and we don't know them.

/*
Air that flows over hills without whirls has a neat property: every wave in the land also exists in the air above it, and fades with
height. Short waves do so quickly, and long ones slowly: at 1000 m you don't notice a hill, but you do notice the Pyrenees.

Adding that up for all waves gives a weighted average of the land in front and behind, where the weights only depend on the
distance divided by our height (the "Poisson kernel"). So with a few heights of the land, along the wind, we know the flow.

`flow_distances` says where: in m from the point, positive is where the wind goes to. `height` is that above the ground.
*/
flow_distances :: proc(height: f64) -> (distances: [FLOW_SAMPLES]f64) {
	for &d, i in distances { d = max(height, LOWEST_FLOW) * math.tan(flow_angle(i)) }
	return
}

// And `land` is how high it is there.
flow_over :: proc(land: [FLOW_SAMPLES]f64, height: f64) -> (flow: Flow) {
	for h, i in land {
		sin, cos := math.sincos(2 * flow_angle(i))
		flow.up     += h * sin
		flow.faster += h * cos
	}
	scale := 1 / (FLOW_SAMPLES * max(height, LOWEST_FLOW))
	flow.up     *= scale
	flow.faster *= scale

	// This is only right for gentle hills. Air doesn't go straight up a wall, and not backwards either.
	flow.up    /= math.sqrt(1 + flow.up * flow.up * 2)
	flow.faster = clamp(flow.faster, -0.7, 0.8)
	return
}

// Evenly spaced as seen from the point: straight down, and to both sides until nearly the horizon.
@(private)
flow_angle :: proc(i: int) -> f64 {
	return ((f64(i) + 0.5) / FLOW_SAMPLES - 0.5) * math.PI
}
