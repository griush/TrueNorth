module exposure;

import bindless;
import frame;

/*
Pre-exposure. The scene image uses 16-bit floats to save bandwidth, whose range can't represent both the Sun and a dark night. All radiance is
therefore scaled by the approximate exposure before it is written. `adapted` is the texture with the adaptation state of the previous frame, see
picture.slang.
*/
public float light_scale(uint adapted) {
	return exp2(clamp(-sample_texture_mipmap(adapted, Sampler.Nearest_Clamp, 0.5, 0).x - 3, -10, 22));
}

// Applies pre-exposure. Required for all output to the scene image.
public float3 stored(Frame_Constants *f, float3 light) {
	return min(light * light_scale(f->adapted), 65000); // half-float limit
}

// The same for the result of `surface_light`, see atmosphere.slang.
public float4 stored(Frame_Constants *f, float4 light) { return float4(stored(f, light.rgb), light.a); }
