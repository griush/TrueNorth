/*
Solid models with continuous LOD. See props.odin, and pack/clusters.odin for the structure of the models.

1. `cull_main` tests every instance, and the clusters of the visible ones. A cluster is drawn if its own error is invisible, but that of its coarser
   replacement is not. All clusters of a group share the same values, so exactly one level is selected everywhere, without cracks.
2. `emit_main` writes the indices of the selected clusters, each with the number of the cluster in the upper 24 bits.
3. The vertex shader reads the cluster from the index, and from it the instance and the material.
*/
import frame;
import bindless;
import exposure;
import atmosphere;
import shadow;
import screen;
import normals;
import trees;

// Must match props.odin and pack.
static const int VIEW_COUNT = 3;
static const uint MOST_INDICES = 128 * 3;

struct Vertex { uint4 pairs; };

struct Cluster_Error { float3 center; float radius; float error; };

struct Cluster {
	float3        center;
	float         radius;
	Cluster_Error own, parent;
	uint          part, first_vertex, first_triangle;
	uint          counts; // vertices, and triangles << 16
};

struct Prop {
	float3 position;
	float  turned;
	float  scale;
	uint   type;
};

struct Chunk {
	Prop  *props;
	float3 center;
	float3 east, north, up;
	uint   count;
	uint   views;
};

struct Model {
	Vertex  *vertices;
	Cluster *clusters; // by decreasing error of the parent
	uint    *triangles;
	float3   low, size;
	float    radius;
	uint     cluster_count;
	uint     first_part;
	uint     _;
};

struct Part {
	float2 uv_low, uv_size;
	uint   color, normal;
	uint   orm;
	float3 average_orm;
};

struct View {
	float3 planes[4];
	float3 center;
	float3 right, above, light;
	float  half_size;
	float  accuracy, smallest;
	uint   first, capacity;
};

struct Command {
	uint index_count, instance_count, first_index;
	int  vertex_offset;
	uint first_instance;
	uint groups[3];
};

// A cluster to draw.
struct Selected {
	uint prop;    // chunk << 6 | index
	uint cluster;
	uint first;   // index
	uint _;
};

struct Data {
	Frame_Constants *frame;
	Chunk           *chunks;
	Model           *models;
	Part            *parts;
	Selected        *selected;
	uint            *indices;
	Command         *commands;
	float           *coarser; // factor of the allowed error, per view
	View             views[VIEW_COUNT];
};

struct Constants {
	Data *data;
	uint  view;
	uint  _;
};
[[vk::push_constant]] ConstantBuffer<Constants> constants;

struct Placed {
	Prop     prop;
	Model    model;
	float3   origin; // camera-relative
	float3x3 axes;   // to world, without the scale

	float3 world(float3 local) { return origin + mul(axes, local) * prop.scale; }
};

Placed placed(Data *data, uint number) {
	Chunk  chunk = data->chunks[number >> 6];
	Placed p;
	p.prop   = chunk.props[number & 63];
	p.model  = data->models[p.prop.type];
	float3 along = chunk.east * cos(p.prop.turned) + chunk.north * sin(p.prop.turned);
	p.axes   = transpose(float3x3(along, cross(chunk.up, along), chunk.up));
	p.origin = chunk.center + p.prop.position;
	return p;
}

bool in_view(View view, uint index, float3 center, float radius) {
	if (index == 0) {
		for (int i = 0; i < 4; i++) { if (dot(center, view.planes[i]) > radius) return false; }
		return true;
	}
	float3 from = center - view.center;
	return max(abs(dot(from, view.right)), abs(dot(from, view.above))) < view.half_size + radius;
}

// Largest error in m that is invisible at the nearest point of a sphere.
float allowed(View view, uint index, float3 center, float radius) {
	return index == 0 ? max(length(center) - radius, 0.05) * view.accuracy : view.accuracy;
}

[shader("compute")]
[numthreads(64, 1, 1)]
void cull_main(uint3 group : SV_GroupID, uint thread : SV_GroupIndex) {
	Data *data = constants.data;
	if (thread >= data->chunks[group.x].count) return;
	uint   number = group.x << 6 | thread;
	Placed p      = placed(data, number);
	if (p.model.cluster_count == 0) return;
	float  scale  = p.prop.scale, radius = p.model.radius * scale;
	float3 center = p.world(p.model.low + p.model.size / 2);

	for (uint v = 0; v < VIEW_COUNT; v++) {
		if ((data->chunks[group.x].views >> v & 1) == 0) continue;
		View  view = data->views[v];
		view.accuracy *= data->coarser[v];
		view.smallest *= data->coarser[v]; // each instance requires at least one cluster, so the smallest ones are omitted as well
		float away = v == 0 ? length(center) : 1;
		if (radius * 2 < view.smallest * away || !in_view(view, v, center, radius)) continue;

		// Sorted by the error of the parent, so the search ends at the first one that is invisible even from the nearest point of the model.
		float least = allowed(view, v, center, radius) / scale;
		for (uint c = 0; c < p.model.cluster_count; c++) {
			Cluster_Error parent = p.model.clusters[c].parent;
			if (parent.error <= least) break;
			if (parent.error * scale <= allowed(view, v, p.world(parent.center), parent.radius * scale)) continue;
			Cluster_Error own = p.model.clusters[c].own;
			if (own.error * scale > allowed(view, v, p.world(own.center), own.radius * scale)) continue;
			if (!in_view(view, v, p.world(p.model.clusters[c].center), p.model.clusters[c].radius * scale)) continue;

			uint slot, first;
			InterlockedAdd(data->commands[v].groups[0], 1, slot);
			if (slot >= view.capacity) break;
			InterlockedAdd(data->commands[v].index_count, (p.model.clusters[c].counts >> 16) * 3, first);
			data->selected[view.first + slot] = { number, c, first, 0 };
		}
	}
}

[shader("compute")]
[numthreads(1, 1, 1)]
void finish_main() {
	Data *data = constants.data;
	for (uint v = 0; v < VIEW_COUNT; v++) {
		uint wanted = data->commands[v].groups[0], capacity = data->views[v].capacity;
		data->commands[v].groups[0] = min(wanted, capacity);
		// Reduces the detail for the next frames instead of dropping clusters. The count is about inversely proportional to the allowed error. The
		// tolerance around the target prevents oscillation.
		float used = float(wanted) / capacity, factor = data->coarser[v];
		if (wanted > 0 && (used > 0.95 || used < 0.7 && factor > 1)) data->coarser[v] = clamp(factor * clamp(used / 0.85, 0.9, 4), 1, 64);
	}
}

[shader("compute")]
[numthreads(64, 1, 1)]
void emit_main(uint3 group : SV_GroupID, uint thread : SV_GroupIndex) {
	Data    *data     = constants.data;
	View     view     = data->views[constants.view];
	Selected selected = data->selected[view.first + group.x];
	Prop     prop     = data->chunks[selected.prop >> 6].props[selected.prop & 63];
	Model    model    = data->models[prop.type];
	uint     first    = model.clusters[selected.cluster].first_triangle, count = model.clusters[selected.cluster].counts >> 16;
	for (uint t = thread; t < count; t += 64) {
		uint corners = model.triangles[first + t], to = view.first * MOST_INDICES + selected.first + t * 3;
		for (uint k = 0; k < 3; k++) data->indices[to + k] = group.x << 8 | (corners >> 8 * k & 255);
	}
}

struct Varyings {
	float4 position : SV_Position;
	float3 relative : RELATIVE; // camera-relative
	float3 normal   : NORMAL;
	float2 uv       : UV;
	nointerpolation uint part : PART;
};

float2 fractions(uint pair) { return float2(pair & 0xFFFF, pair >> 16) / 65535; }

Varyings corner(uint index) {
	Data    *data     = constants.data;
	Selected selected = data->selected[data->views[constants.view].first + (index >> 8)];
	Placed   p        = placed(data, selected.prop);
	Cluster *cluster  = &p.model.clusters[selected.cluster];
	uint4    pairs    = p.model.vertices[cluster->first_vertex + (index & 255)].pairs;
	Part     part     = data->parts[p.model.first_part + cluster->part];

	Varyings output;
	output.relative = p.world(p.model.low + float3(fractions(pairs.x), fractions(pairs.y).x) * p.model.size);
	output.normal   = mul(p.axes, unfold(fractions(pairs.z)));
	output.uv       = part.uv_low + fractions(pairs.w) * part.uv_size;
	output.part     = p.model.first_part + cluster->part;
	output.position = 0;
	return output;
}

[shader("vertex")]
Varyings vertex_main(uint index : SV_VulkanVertexID) {
	Varyings output = corner(index);
	output.position = mul(constants.data->frame->camera, float4(output.relative, 1));
	return output;
}

[shader("vertex")]
float4 shadow_vertex(uint index : SV_VulkanVertexID) : SV_Position {
	return near_shadow_position(constants.data->frame, constants.view - 1, corner(index).relative);
}

[shader("fragment")]
void shadow_fragment() {}

[shader("fragment")]
float4 fragment_main(Varyings input) : SV_Target {
	Frame_Constants *f = constants.data->frame;
	Part   part   = constants.data->parts[input.part];
	float3 color  = sample_texture(part.color, Sampler.Sharp_Repeat, input.uv).rgb;
	float3 smooth = normalize(input.normal), normal = smooth;
	if (part.normal != 0xFFFFFFFF) normal = bumpy(normal, sample_texture(part.normal, Sampler.Sharp_Repeat, input.uv).xy * 2 - 1, input.relative, input.uv);

	Light light = light_at(f, input.relative);
	if (any(light.sun > 0) && dot(normal, f->sun_direction) > 0) {
		light.sun *= near_shadows(f, input.relative, smooth);
		if (any(light.sun > 0)) light.sun *= far_shadows(f, input.relative);
	}
	float3  orm     = orm_at(part.orm, part.average_orm, input.uv);
	Surface surface = { color, normal, max(orm.y, 0.05), 1, orm.z, orm.x };
	return stored(f, through_air(air_until(f, input.relative), surface_light(f, light, surface, input.relative)));
}
