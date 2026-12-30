module normals;

import bindless;

// Occlusion, roughness and metalness of a model material: a texture, or 0xFFFFFFFF for constant values.
public float3 orm_at(uint texture, float3 constant, float2 uv) {
	return texture == 0xFFFFFFFF ? constant : sample_texture(texture, Sampler.Sharp_Repeat, uv).rgb;
}

// Normal mapping without precomputed tangents: the tangent frame is derived from the screen-space derivatives of position and uv. By Christian Schüler.
public float3 bumpy(float3 normal, float2 slope, float3 relative, float2 uv) {
	float3 px = ddx(relative), py = ddy(relative);
	float2 ux = ddx(uv), uy = ddy(uv);
	float3 a = cross(py, normal), b = cross(normal, px);
	float3 u = a * ux.x + b * uy.x, v = a * ux.y + b * uy.y;
	float  size = max(dot(u, u), dot(v, v));
	if (size == 0) return normal;
	float3 bumps = (u * slope.x - v * slope.y) / sqrt(size); // v points down in textures, and up in normal maps
	return normalize(normal * sqrt(saturate(1 - dot(slope, slope))) + bumps * sign(dot(px, a)));
}
