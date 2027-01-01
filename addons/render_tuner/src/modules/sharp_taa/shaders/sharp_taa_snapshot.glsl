#[compute]
#version 450

// Keeps the frame as it is before the transparent pass. What differs later was
// drawn by something transparent, which has no motion vectors of its own.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D color_buffer;
layout(set = 0, binding = 1) uniform sampler2D depth_buffer;
// RGB: color; A: depth.
layout(rgba16f, set = 0, binding = 2) uniform restrict writeonly image2D out_snapshot;

layout(push_constant, std430) uniform Params {
	ivec2 size;
	ivec2 pad;
} params;

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	imageStore(out_snapshot, pixel, vec4(texelFetch(color_buffer, pixel, 0).rgb, texelFetch(depth_buffer, pixel, 0).r));
}
