#[compute]
#version 450

// Sharpens the accumulated image and writes it over the frame, then points the
// motion vectors off the screen: Godot's own TAA, which runs right after this,
// has no history there and passes the frame on.

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D accumulated;
layout(rgba16f, set = 0, binding = 1) uniform restrict image2D color_image;
layout(rg16f, set = 0, binding = 2) uniform restrict writeonly image2D velocity_image;

layout(push_constant, std430) uniform Params {
	ivec2 size;
	float sharpness;
	float pad;
} params;

// Frames a pixel needs for the full sharpening. Before, it would sharpen noise.
const float FULL_FRAMES = 5.0;
// How far sharpening may leave the range of the neighbors, as a share of it,
// for pixels with STEADY_FRAMES.
const float OVERSHOOT = 0.5;
const float STEADY_FRAMES = 9.0;

vec3 reinhard(vec3 c) { return c / (c + 1.0); }
vec3 reinhard_inverse(vec3 c) { return c / (1.0 - c); }
float luminance(vec3 c) { return max(dot(c, vec3(0.299, 0.587, 0.114)), 0.0001); }

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	vec3 average = vec3(0.0);
	vec3 taps[9];
	float frames = 1.0;
	for (int i = 0; i < 9; i++) {
		vec4 c = texelFetch(accumulated, clamp(pixel + ivec2(i % 3 - 1, i / 3 - 1), ivec2(0), params.size - 1), 0);
		average += c.rgb;
		taps[i] = reinhard(c.rgb);
		if (i == 4) {
			frames = c.a;
		}
	}
	average = reinhard(average / 9.0);
	vec3 center = taps[4];

	// The kernel of AMD's RCAS: as strong as the darkest and the brightest
	// neighbor leave room for.
	vec3 low = min(min(taps[1], taps[3]), min(taps[5], taps[7]));
	vec3 high = max(max(taps[1], taps[3]), max(taps[5], taps[7]));
	vec3 hit_low = min(low, center) / max(4.0 * high, vec3(0.0001));
	vec3 hit_high = (1.0 - max(high, center)) / min(4.0 * low - 4.0, vec3(-0.0001));
	vec3 lobes = max(-hit_low, hit_high);
	float lobe = clamp(max(lobes.r, max(lobes.g, lobes.b)), -0.1875, 0.0) * params.sharpness
			* clamp((frames - 1.0) / (FULL_FRAMES - 1.0), 0.0, 1.0);
	vec3 sharp = (lobe * (taps[1] + taps[3] + taps[5] + taps[7]) + center) / (4.0 * lobe + 1.0);

	// In HDR there is no white to stop at: keep near the neighbors' range, or
	// single pixels glow.
	for (int i = 0; i < 9; i += 2) {
		low = min(low, taps[i]);
		high = max(high, taps[i]);
	}
	vec3 room = (high - low) * OVERSHOOT * clamp((frames - 1.0) / (STEADY_FRAMES - 1.0), 0.0, 1.0);
	low = max(low - room, vec3(0.0));
	high = min(high + room, mix(high, vec3(1.0), 0.1));
	sharp = clamp(sharp, low, high);

	// Even without a history, Godot's TAA mixes in some of the 3x3 average where
	// a pixel stands out from it. Add that much contrast beforehand.
	float l = luminance(sharp);
	float l_average = luminance(average);
	float keep = 1.0 - abs(l - l_average) / max(l, max(l_average, 1.001));
	sharp += (1.0 - keep * keep) * (sharp - average);
	sharp = clamp(sharp, low * 0.8, mix(high, vec3(1.0), 0.05));

	float alpha = imageLoad(color_image, pixel).a;
	imageStore(color_image, pixel, vec4(reinhard_inverse(min(sharp, vec3(0.9995))), alpha));
	imageStore(velocity_image, pixel, vec4(4.0, 4.0, 0.0, 0.0));
}
