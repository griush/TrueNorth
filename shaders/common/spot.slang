/*
Point lights below the pixel size, rendered as sprites with a minimum size of a few pixels and conserved energy.
*/
module spot;
import frame;
import numbers;

public struct Spot {
	public float size; // px, half size
	public float area; // m² at this distance, effective area of `spot_shape`
};

// `lamp` is the physical size of the light source, in m.
public Spot spot_at(Frame_Constants *f, float distance, float lamp) {
	float pixel = 2 * length(f->up) / f->screen_height; // m, pixel footprint at a distance of 1 m
	Spot spot;
	spot.size  = max(1.5 * max(f->screen_height / 1440, 0.7), lamp / distance / pixel);
	float part = distance * pixel * spot.size;
	spot.area  = PI / 4 * part * part;
	return spot;
}

// `corner` is -1 to 1. Falls to 0 at the edge, to hide the quad for very bright lights.
public float spot_shape(float2 corner) {
	float square = dot(corner, corner);
	return exp(-4 * square) * smoothstep(1, 0.6, square);
}

/*
Attenuation of nearby lights, as an approximation of local adaptation. Exposure only adapts to the whole image, so otherwise a taxiway light at close
range would cause excessive glare.
*/
public float close_light(float3 candela, float distance) {
	const float MOST = 0.02; // lux, about 1/10 of the illuminance of the full Moon
	float lux = max(candela.r, max(candela.g, candela.b)) / (distance * distance);
	return 1 / (1 + lux / MOST);
}
