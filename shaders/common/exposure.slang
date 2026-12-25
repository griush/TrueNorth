module exposure;

import bindless;
import frame;

/*
The image of the world only has 16 bits for each color, which is half of the work for everything that writes and reads it. But those
bits can't hold both the Sun and a dark night. So all light is multiplied by this first, which is about what the eye will do with it
later. `adapted` is the texture with what the eye was used to in the last frame, see picture.slang.
*/
public float light_scale(uint adapted) {
	return exp2(clamp(-sample_texture_mipmap(adapted, Sampler.Nearest_Clamp, 0.5, 0).x - 3, -10, 22));
}

// What everything that draws to the image of the world has to return.
public float3 stored(Frame_Constants *f, float3 light) {
	return min(light * light_scale(f->adapted), 65000); // that is about the most that 16 bits can hold
}

// The same for what `surface_light` returns, see atmosphere.slang.
public float4 stored(Frame_Constants *f, float4 light) { return float4(stored(f, light.rgb), light.a); }
