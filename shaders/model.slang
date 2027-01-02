/*
Models from an asset pack. For the format see pack/pack.odin.
*/
import frame;
import bindless;
import exposure;
import atmosphere;
import screen;
import trees;
import normals;
import lamps;

// 16-bit normalized attributes in pairs: x and y, z and `open`, the normal, and uv. Unpacked manually, as 16-bit shader types are not supported on all
// GPUs.
struct Model_Vertex { uint4 pairs; };

float2 fractions(uint pair) { return float2(pair & 0xFFFF, pair >> 16) / 65535; }

// Must match models.odin.
struct Model_Constants {
	Frame_Constants *frame;
	Model_Vertex    *vertices;
	float4           rotation; // quaternion
	float3           position; // camera-relative
	float3           low, size;
	float2           uv_low, uv_size;
	uint             color, normal;
	float            cut;    // or negative for a lamp that shines with the color of its tint
	Tree            *trees; // see `tree_vertex`
	Tree_Light      *lights;
	uint             surface;
	uint             orm;         // see `orm_at`
	uint             average_orm; // 8 bits each
	uint             tint;        // sRGB, 8 bits each, multiplies the color texture, if there is one

	float3 average() { return float3(average_orm & 255, average_orm >> 8 & 255, average_orm >> 16 & 255) / 255; }
};
static const uint NO_TEXTURE = 0xFFFFFFFF;
static const float LAMP_LUMINANCE = 6000; // cd/m², of indicators that are readable in sunlight
static const uint FOLIAGE = 1; // as in pack.odin

[[vk::push_constant]] ConstantBuffer<Model_Constants> constants;

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // camera-relative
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

float4 color_at(float2 uv) {
	float4 c = float4(constants.tint & 255, constants.tint >> 8 & 255, constants.tint >> 16 & 255, constants.tint >> 24) / 255;
	c.rgb = select(c.rgb <= 0.04045, c.rgb / 12.92, pow((c.rgb + 0.055) / 1.055, 2.4));
	return constants.color != NO_TEXTURE ? c * sample_texture(constants.color, Sampler.Sharp_Repeat, uv) : c;
}

float4 model_light(Varyings input) {
	Frame_Constants *f = constants.frame;
	float4 color = color_at(input.uv);
	if (constants.cut < 0) return stored(f, through_air(air_until(f, input.relative), float4(color.rgb * LAMP_LUMINANCE * CANDELA, 1)));
	bool leaves = constants.surface == FOLIAGE;
	if (constants.cut > 0) {
		// Alpha test with an edge width of one pixel and dithering, resolved by TAA.
		float solid = (color.a - constants.cut) / max(fwidth(color.a), 0.001) + 0.5;
		if (solid <= moving_noise(f, input.position.xy)) discard;
	}

	float3 normal = normalize(input.normal);
	if (constants.normal != 0xFFFFFFFF && !leaves) {
		normal = bumpy(normal, sample_texture(constants.normal, Sampler.Sharp_Repeat, input.uv).xy * 2 - 1, input.relative, input.uv);
	}
	Tree_Light light = tree_light_at(f, input.relative);
	if (leaves) return stored(f, tree_light(f, light, color.rgb, input.relative, normal, input.open, true));
	float3  orm     = orm_at(constants.orm, constants.average(), input.uv);
	Surface surface = { color.rgb, normal, max(orm.y, 0.05), 1, orm.z, orm.x };
	return stored(f, tree_light(f, light, surface, input.relative, input.open));
}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target { return model_light(input); }

// The offset of -2 marks the aircraft, see `surface_light`.
[shader("fragment")]
float4 aircraft_fragment(Varyings input) : SV_Target { return model_light(input) - float4(0, 0, 0, 2); }

// Depth only, for the shadow of the aircraft.
[shader("vertex")]
float4 aircraft_depth_vertex(uint index : SV_VulkanVertexID) : SV_Position { return vertex_main(index).position; }

[shader("fragment")]
void aircraft_depth_fragment() {}

static const float INSIDE = 0.15; // the part of the sky that the rear side of glass reflects. It usually faces a dark cabin or room.

// Thin glass: the texture is the tint, and its alpha the opacity. Reflections are added on top, and hide the background according to Fresnel.
[shader("fragment")]
float4 glass_fragment(Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float4 color  = color_at(input.uv);
	float3 normal = normalize(input.normal);
	if (constants.normal != 0xFFFFFFFF) normal = bumpy(normal, sample_texture(constants.normal, Sampler.Sharp_Repeat, input.uv).xy * 2 - 1, input.relative, input.uv);
	float  facing = -dot(normal, normalize(input.relative));
	float  open   = input.open;
	if (facing < 0) { normal = -normal; facing = -facing; open *= INSIDE; } // the rear side is visible too

	Surface mirror  = { 0, normal, max(orm_at(constants.orm, constants.average(), input.uv).y, 0.05), 1, 0, open };
	float4  light   = surface_light(f, color.rgb, input.relative, normal) * color.a * input.open + surface_light(f, mirror, input.relative);
	float   opacity = lerp(color.a, 1, 0.04 + 0.96 * pow(1 - saturate(facing), 5));
	light.rgb /= opacity;
	return float4(stored(f, through_air(air_until(f, input.relative), light)).rgb, opacity);
}

// One of many copies of a fast part, whose opacity is the alpha of the tint. Rear sides are skipped, as they would count twice.
[shader("fragment")]
float4 blurred_fragment(Varyings input) : SV_Target {
	if (dot(input.normal, input.relative) > 0) discard;
	return float4(model_light(input).rgb, float(constants.tint >> 24) / 255);
}

// The same for instanced trees from the lists generated by forest.slang.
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
	if (!leaves && constants.normal != 0xFFFFFFFF) {
		normal = bumpy(normal, sample_texture(constants.normal, Sampler.Sharp_Repeat, input.model.uv).xy * 2 - 1, input.model.relative, input.model.uv);
	}
	float  snow = tree_snow(tree);
	color.rgb   = with_snow(color.rgb * (leaves ? tree_shade(tree) : 1), snow, dot(normal, f->local_up));
	Tree_Light light = constants.lights[input.tree];
	if (leaves) return stored(f, tree_light(f, light, color.rgb, input.model.relative, normal, input.model.open, true));
	float3  orm     = orm_at(constants.orm, constants.average(), input.model.uv);
	Surface surface = { color.rgb, normal, max(orm.y, 0.05), 0.5 * (1 - snow), orm.z, orm.x }; // bark has unresolved cavities, like loose ground
	return stored(f, tree_light(f, light, surface, input.model.relative, input.model.open));
}

// Renders the impostor atlas of a tree, see trees.slang. Each view is an orthographic projection into one part of the atlas.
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
	output.relative = from; // relative to the center of the tree
	output.normal   = unfold(fractions(pairs.z));
	output.uv       = bake.uv_low + fractions(pairs.w) * bake.uv_size;
	output.open     = z_open.y;
	return output;
}

struct Baked {
	float4 color  : SV_Target0;
	float4 normal : SV_Target1; // normal, and depth offset from the center in alpha, both 0 to 1
};

[shader("fragment")]
Baked bake_fragment(Varyings input) {
	// Mip bias, as coarse mip levels blend leaves with adjacent twigs in the texture, which desaturates them.
	float4 color = sample_texture_mipmap(bake.color, Sampler.Linear_Repeat, input.uv, 2);
	if (bake.cut > 0 && color.a < bake.cut) discard;
	// `open` is the ambient visibility, baked into the albedo.
	return { float4(color.rgb * input.open, 1), float4(normalize(input.normal), dot(input.relative, view_direction(bake.view)) / deepest(*bake.shape)) * 0.5 + 0.5 };
}
