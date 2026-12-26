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

// `corner` is from -1 to 1.
public float spot_shape(float2 corner) { return exp(-4 * dot(corner, corner)); }
