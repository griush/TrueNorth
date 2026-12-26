/*
Lights that are too small to see their shape. Each becomes a spot that is always a few pixels, so the further away, the less light there is in
each of those.
*/
module spot;
import frame;
import numbers;

public struct Spot {
	public float size; // half of a side, in pixels
	public float area; // m² at this distance, of what `spot_shape` draws
};

// `lamp` is the real size of the light, in m.
public Spot spot_at(Frame_Constants *f, float distance, float lamp) {
	float pixel = 2 * length(f->up) / f->screen_height; // m, at a distance of 1 m
	Spot spot;
	spot.size  = max(1.5 * max(f->screen_height / 1440, 0.7), lamp / distance / pixel);
	float part = distance * pixel * spot.size;
	spot.area  = PI / 4 * part * part;
	return spot;
}

// `corner` is from -1 to 1. At the end it goes to 0, or a very bright light would be a square.
public float spot_shape(float2 corner) {
	float square = dot(corner, corner);
	return exp(-4 * square) * smoothstep(1, 0.6, square);
}

/*
How much of a light is left for the eye when it's very close. The pupil gets smaller then, and the eye gets used to it. Ours only adapts to the
whole image, so without this a small lamp next to a taxiway would blind us, while from further away it's right.
*/
public float close_light(float3 candela, float distance) {
	const float MOST = 0.02; // lux, about 1/10 of what the full Moon gives
	float lux = max(candela.r, max(candela.g, candela.b)) / (distance * distance);
	return 1 / (1 + lux / MOST);
}
