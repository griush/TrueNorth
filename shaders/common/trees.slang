module trees;

import frame;
import atmosphere;
import screen;
import shadow;

// One tree. forest.slang makes lists of them, and model.slang and forest.slang draw those.
public struct Tree {
	public float3 position; // of the bottom of its trunk, relative to the camera
	public float  turned;   // radians
	public float  width;    // compared to its model
	public float  height;
	public float  fade;     // see `fade_visible`
	public uint   kind;     // its model, and then snow and shade, 8 bits each
};

// The light at a tree and the air until there, which are the same for all of it. So they are calculated only once.
public struct Tree_Light {
	public Light light; // with the shadows of mountains and clouds
	public Air   air;
};

public Tree_Light tree_light_at(Frame_Constants *f, float3 relative) {
	Tree_Light result;
	result.light = light_at(f, relative);
	if (any(result.light.sun > 0)) result.light.sun *= far_shadows(f, relative);
	result.air = air_until(f, relative);
	return result;
}

public uint  tree_model(Tree tree) { return tree.kind & 0xFF; }
public float tree_snow(Tree tree)  { return ((tree.kind >> 8) & 0xFF) / 255.0; }
public float tree_shade(Tree tree) { return ((tree.kind >> 16) & 0xFF) / 128.0; }

// From the axes of the model (x is right, y forward, z up). The Earth is flat enough here for all trees to use the same up.
public float3 tree_to_world(Frame_Constants *f, Tree tree, float3 v) {
	float s = sin(tree.turned), c = cos(tree.turned);
	return f->east * (c * v.x - s * v.y) + f->north * (s * v.x + c * v.y) + f->local_up * v.z;
}

public float3 world_to_tree(Frame_Constants *f, Tree tree, float3 v) {
	float s = sin(tree.turned), c = cos(tree.turned);
	float x = dot(v, f->east), y = dot(v, f->north);
	return float3(c * x + s * y, c * y - s * x, dot(v, f->local_up));
}

// "Octahedral": the 8 sides of an octahedron, unfolded into a square. It makes a direction out of only two numbers.
public float3 unfold(float2 p) {
	p = p * 2 - 1;
	float3 n    = float3(p, 1 - abs(p.x) - abs(p.y));
	float  back = saturate(-n.z);
	n.xy -= sign(n.xy) * back;
	return normalize(n);
}

// Random, and different in each frame, as smooth edges come from many frames. Without those it stays the same.
public float moving_noise(Frame_Constants *f, float2 pixel) {
	return pixel_noise(pixel + floor(f->shift * f->screen_size * 97));
}

// Where a tree changes into its simpler version, both are there, and each pixel shows one of them. The detailed one has a fade that goes
// from 1 to 0, and that of the other goes from 0 to -1, which means the opposite pixels.
public bool fade_visible(float fade, float noise) {
	return fade >= 0 ? noise < fade : noise >= 1 + fade;
}

// What we see of a tree from the camera. `open` is how much light gets there between the branches.
public float4 tree_light(Frame_Constants *f, Tree_Light at, float3 color, float3 relative, float3 normal, float open, bool leaves) {
	float3 through = 0;
	if (leaves) {
		through = color * float3(0.35, 0.4, 0.2);
		color  *= 0.9;
	}
	if (any(at.light.sun > 0) && (leaves || dot(normal, f->sun_direction) > 0)) at.light.sun *= near_shadows(f, relative);
	float4 light = surface_light(f, at.light, color, f->local_up, normal, through);
	return through_air(at.air, float4(light.rgb * open, light.a));
}

public float3 with_snow(float3 color, float snow, float up) {
	return lerp(color, float3(0.75, 0.76, 0.8), snow * saturate(0.2 + up * 0.9));
}

/*
Far away, a tree is a flat image: an "impostor". We make images of each model from 8 x 8 directions, all above it, and show the one that is
closest to how we look at it. Those directions are spread over the sky like in `unfold`, but only for the upper half.
*/
public static const int VIEWS       = 8;   // in each direction
public static const int VIEW_PIXELS = 128;

// Must match forests.odin.
public struct Tree_Shape {
	public float3 center;
	public float  radius;      // around its vertical axis
	public float  half_height;
	public uint   color, normal;
};

// The farthest that something can be in front of the center, or behind it.
public float deepest(Tree_Shape shape) { return length(float2(shape.radius, shape.half_height)); }

public float3 view_direction(int2 view) {
	float2 q = float2(view) / (VIEWS - 1) * 2 - 1;
	float2 p = float2(q.x + q.y, q.x - q.y) / 2;
	return normalize(float3(p, 1 - abs(p.x) - abs(p.y)));
}

// The opposite. The four closest views are around the result.
public float2 view_at(float3 direction) {
	float2 p = direction.xy / (abs(direction.x) + abs(direction.y) + direction.z);
	return (float2(p.x + p.y, p.x - p.y) * 0.5 + 0.5) * (VIEWS - 1);
}

public struct Tree_View {
	public float3 toward, right, up;
	public float2 half_size; // m
};

public Tree_View view_from(Tree_Shape shape, float3 toward) {
	Tree_View view;
	float across = length(toward.xy);
	view.toward    = toward;
	view.right     = across > 0.001 ? float3(-toward.y, toward.x, 0) / across : float3(1, 0, 0);
	view.up        = cross(toward, view.right);
	view.half_size = float2(shape.radius, shape.half_height * across + shape.radius * toward.z);
	return view;
}

// `at` is from -1 to 1. There is some room around each image, so that they don't mix.
public float2 view_uv(int2 view, float2 at) {
	const float ROOM = 0.94;
	return (view + 0.5 + float2(at.x, -at.y) * 0.5 * ROOM) / VIEWS;
}
