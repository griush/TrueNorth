/*
Models from a pack, such as trees. See pack/pack.odin for what is in them.
*/
import frame;
import bindless;
import exposure;
import atmosphere;
import screen;
import trees;

// Pairs of numbers of 16 bits, all fractions from 0 to 65535: x and y, z and `open`, the normal, and uv. Not every graphics card can
// calculate with numbers that small, so we take them apart.
struct Model_Vertex { uint4 pairs; };

float2 fractions(uint pair) { return float2(pair & 0xFFFF, pair >> 16) / 65535; }

// Must match models.odin.
struct Model_Constants {
	Frame_Constants *frame;
	Model_Vertex    *vertices;
	float4           rotation; // quaternion
	float3           position; // relative to the camera
	float3           low, size;
	float2           uv_low, uv_size;
	uint             color, normal;
	float            cut;
	Tree            *trees; // see `tree_vertex`
	Tree_Light      *lights;
};
[[vk::push_constant]] ConstantBuffer<Model_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // to the camera
	float3 normal   : NORMAL;
	float2 uv       : UV;
	float  open     : OPEN;
};

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	uint4  pairs  = constants.vertices[index].pairs;
	float2 z_open = fractions(pairs.y);

	Varyings output;
	output.relative = constants.position + rotate(constants.rotation, constants.low + float3(fractions(pairs.x), z_open.x) * constants.size);
	output.position = mul(constants.frame->camera, float4(output.relative, 1));
	output.normal   = rotate(constants.rotation, unfold(fractions(pairs.z)));
	output.uv       = constants.uv_low + fractions(pairs.w) * constants.uv_size;
	output.open     = z_open.y;
	return output;
}

// The normal map says which way each pixel faces compared to its triangle. For that we need to know where u and v go on it. How they and
// the place change to the next pixel tells us, so the model doesn't have to contain it. By Christian Schüler.
float3 bumpy(float3 normal, float2 slope, float3 relative, float2 uv) {
	float3 px = ddx(relative), py = ddy(relative);
	float2 ux = ddx(uv), uy = ddy(uv);
	float3 a = cross(py, normal), b = cross(normal, px);
	float3 u = a * ux.x + b * uy.x, v = a * ux.y + b * uy.y;
	float  size = max(dot(u, u), dot(v, v));
	if (size == 0) return normal;
	float3 bumps = (u * slope.x - v * slope.y) / sqrt(size); // v goes down in our images, and up in normal maps
	return normalize(normal * sqrt(saturate(1 - dot(slope, slope))) + bumps * sign(dot(px, a)));
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float4 color = sample_texture(constants.color, Sampler.Sharp_Repeat, input.uv);
	bool leaves = constants.cut > 0;
	if (leaves) {
		// As sharp as one pixel, and random in between, which becomes a smooth edge over a few frames.
		float solid = (color.a - constants.cut) / max(fwidth(color.a), 0.001) + 0.5;
		if (solid <= moving_noise(f, input.position.xy)) discard;
	}

	float3 normal = normalize(input.normal);
	if (constants.normal != 0xFFFFFFFF && !leaves) {
		normal = bumpy(normal, sample_texture(constants.normal, Sampler.Sharp_Repeat, input.uv).xy * 2 - 1, input.relative, input.uv);
	}
	return float4(stored(f, tree_light(f, tree_light_at(f, input.relative), color.rgb, input.relative, normal, input.open, leaves)), 1);
}

// The same for the trees of a forest: many at once, from a list that forest.slang makes.
struct Tree_Varyings {
	Varyings model;
	nointerpolation uint tree : TREE;
};

[shader("vertex")]
Tree_Varyings tree_vertex(uint index : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID) {
	Frame_Constants *f = constants.frame;
	Tree   tree   = constants.trees[instance];
	uint4  pairs  = constants.vertices[index].pairs;
	float2 z_open = fractions(pairs.y);

	Tree_Varyings output;
	output.model.relative = tree.position + tree_to_world(f, tree, (constants.low + float3(fractions(pairs.x), z_open.x) * constants.size) * float3(tree.width, tree.width, tree.height));
	output.model.position = mul(f->camera, float4(output.model.relative, 1));
	output.model.normal   = tree_to_world(f, tree, unfold(fractions(pairs.z)));
	output.model.uv       = constants.uv_low + fractions(pairs.w) * constants.uv_size;
	output.model.open     = z_open.y;
	output.tree           = instance;
	return output;
}

[shader("fragment")]
float4 tree_fragment(Tree_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float4 color  = sample_texture(constants.color, Sampler.Linear_Repeat, input.model.uv);
	float  noise  = moving_noise(f, input.model.position.xy);
	bool   leaves = constants.cut > 0;
	if (leaves && (color.a - constants.cut) / max(fwidth(color.a), 0.001) + 0.5 <= noise) discard;
	Tree tree = constants.trees[input.tree];
	if (!fade_visible(tree.fade, frac(noise + 0.5))) discard;
	float3 normal = normalize(input.model.normal);
	color.rgb = with_snow(color.rgb * (leaves ? tree_shade(tree) : 1), tree_snow(tree), dot(normal, f->local_up));
	return float4(stored(f, tree_light(f, constants.lights[input.tree], color.rgb, input.model.relative, normal, input.model.open, leaves)), 1);
}

// Makes the images of a tree from all sides, see trees.slang. There is no camera: every image is a part of the same texture.
struct Bake_Constants {
	Model_Vertex *vertices;
	Tree_Shape   *shape;
	float3        low, size;
	float2        uv_low, uv_size;
	uint          color;
	float         cut;
	int2          view;
};
[[vk::push_constant]] ConstantBuffer<Bake_Constants> bake;

[shader("vertex")]
Varyings bake_vertex(uint index : SV_VulkanVertexID) {
	uint4  pairs  = bake.vertices[index].pairs;
	float2 z_open = fractions(pairs.y);
	float3 local  = bake.low + float3(fractions(pairs.x), z_open.x) * bake.size;

	Tree_View view = view_from(*bake.shape, view_direction(bake.view));
	float3    from = local - bake.shape->center;
	float2    uv   = view_uv(bake.view, float2(dot(from, view.right), dot(from, view.up)) / view.half_size);

	Varyings output;
	output.position = float4(uv.x * 2 - 1, 1 - uv.y * 2, 0.5 + dot(from, view.toward) / 100, 1);
	output.relative = from; // to the center of the tree
	output.normal   = unfold(fractions(pairs.z));
	output.uv       = bake.uv_low + fractions(pairs.w) * bake.uv_size;
	output.open     = z_open.y;
	return output;
}

struct Baked {
	float4 color  : SV_Target0;
	float4 normal : SV_Target1; // and how far in front of the center it is, or behind it. Both from 0 to 1.
};

[shader("fragment")]
Baked bake_fragment(Varyings input) {
	// Not the mipmap that fits: in the smallest ones the leaves are mixed with the twigs next to them in the texture, and get grey.
	float4 color = sample_texture_mipmap(bake.color, Sampler.Linear_Repeat, input.uv, 2);
	if (bake.cut > 0 && color.a < bake.cut) discard;
	// `open` is how much light gets there. It would multiply the color anyway, so it can be a part of it.
	return { float4(color.rgb * input.open, 1), float4(normalize(input.normal), dot(input.relative, view_direction(bake.view)) / deepest(*bake.shape)) * 0.5 + 0.5 };
}
