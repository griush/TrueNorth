/*
The whole sky as seen from the water below the camera, for its reflections. Following the light through the air for every pixel of
water would be slow, and the sky changes little from one direction to the next. So a small image is enough.

Left to right it goes from north through east, south and west back to north, and down in the image from the horizon to straight up. There are more rows
close to the horizon, as most changes there.
*/
import frame;
import atmosphere;
import cloud_field;
import numbers;
import screen;

[[vk::push_constant]] ConstantBuffer<Only_Frame> constants; // of a camera just above the water

[shader("vertex")]
Screen_Varyings vertex_main(uint index : SV_VulkanVertexID) { return screen_vertex(index); }

[shader("fragment")]
float4 fragment_main(Screen_Varyings input) : SV_Target {
	Frame_Constants *f = constants.frame;
	float angle  = input.uv.x * 2 * PI;
	float height = input.uv.y * input.uv.y; // see `mirrored_sky` in sea.slang
	float3 direction = (f->east * sin(angle) + f->north * cos(angle)) * sqrt(1 - height * height) + f->local_up * height;
	float3 light = look_through(f, direction, 1e12, 16, false).light + NIGHT_SKY / PI;

	// The clouds, without their shape: only where there are some. We see them from below, where they are gray.
	Clouds *c = f->clouds;
	if (c->cover > 0 && height > 0.02) {
		float  away   = max(c->base - f->height, 0) / height;
		float  amount = smoothstep(0.1, 0.5, cloud_map(c, cloud_place(f, direction * away)).x) * smoothstep(60000, 20000, away);
		float  slope  = max(dot(f->sun_direction, f->local_up), 0);
		float3 gray   = (skylight_at(f, 0, f->local_up) + sunlight_at(f, 0, f->local_up) * slope * 0.12 * (1 - c->overcast)) / PI;
		light = lerp(light, gray, amount);
	}
	return float4(light, 1);
}
