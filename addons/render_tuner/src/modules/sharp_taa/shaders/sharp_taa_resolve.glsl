#[compute]
#version 450

// Blends the jittered frame into a history that follows the motion vectors.
// The frame is filtered around the pixel's center with the jitter taken into
// account, the history is clipped to the colors around the pixel (Salvi 2016,
// "An Excursion in Temporal Supersampling"), and both are weighted by
// brightness, so that single bright pixels don't flicker (Karis 2014, "High
// Quality Temporal Supersampling").

layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 0) uniform sampler2D color_buffer;
layout(set = 0, binding = 1) uniform sampler2D depth_buffer;
layout(set = 0, binding = 2) uniform sampler2D velocity_buffer;
// RGB: color; A: frames accumulated.
layout(set = 0, binding = 3) uniform sampler2D history;
layout(rgba16f, set = 0, binding = 4) uniform restrict writeonly image2D out_history;
// Distance from the camera plane.
layout(set = 0, binding = 5) uniform sampler2D history_depth;
layout(r32f, set = 0, binding = 6) uniform restrict writeonly image2D out_depth;

// The frame before the transparent pass. RGB: color; A: depth.
layout(set = 0, binding = 7) uniform sampler2D snapshot;

layout(push_constant, std430) uniform Params {
	ivec2 size;
	vec2 jitter; // How far the image is shifted, in pixels.
	vec2 depth_params;
	uint orthogonal;
	uint flags; // FLAG_*
	float max_frames;
	float motion_frames;
	float history_tolerance; // In standard deviations of the colors around the pixel.
	float depth_tolerance; // Relative.
	vec4 last_distance; // What the camera's movement makes of a distance: see the effect.
	mat4 last_clip; // From clip space now to a frame ago, for still points. No jitter.
} params;

const uint FLAG_RESET = 1u; // There is no history.
const uint FLAG_SNAPSHOT = 2u; // The snapshot is of this frame.

// Gaussian falloff per squared pixel: for pixels with a history, and for those
// without one, which have only their neighbors to smooth them.
const float FILTER = 2.3;
const float FRESH_FILTER = 1.6;

// How many standard deviations the history may differ where something
// transparent was drawn, at most: still leaves, and everything else. From how
// many on it counts as outdated, and how fast that drops it.
const float LEAF_TOLERANCE = 1.25;
const float LEAF_OUTDATED = 0.75;
const float LEAF_DROP = 6.0;
const float SURFACE_TOLERANCE = 1.0;
const float SURFACE_OUTDATED = 0.5;
const float SURFACE_DROP = 4.0;

float max3(vec3 c) { return max(c.r, max(c.g, c.b)); }
vec3 compress(vec3 c) { return c / (1.0 + max3(c)); }
vec3 expand(vec3 c) { return c / max(1.0 - max3(c), 0.0005); }

vec3 to_ycocg(vec3 c) {
	return vec3(dot(c, vec3(0.25, 0.5, 0.25)), dot(c, vec3(0.5, 0.0, -0.5)), dot(c, vec3(-0.25, 0.5, -0.25)));
}

vec3 to_rgb(vec3 c) { return vec3(c.x + c.y - c.z, c.x + c.z, c.x - c.y - c.z); }

float view_distance(float depth) {
	return params.orthogonal != 0u ? (params.depth_params.y - depth) / params.depth_params.x
			: params.depth_params.y / max(depth + params.depth_params.x, 1e-9);
}

// How much the distance changes from pixel to pixel along a surface. None where
// both neighbors are nearer or both farther, as around a blade of grass.
float slope(float here, ivec2 pixel, ivec2 direction) {
	float a = here - view_distance(texelFetch(depth_buffer, max(pixel - direction, ivec2(0)), 0).r);
	float b = view_distance(texelFetch(depth_buffer, min(pixel + direction, params.size - 1), 0).r) - here;
	return a * b > 0.0 ? min(abs(a), abs(b)) : 0.0;
}

// How far a still point was from the camera plane a frame ago.
float last_distance(ivec2 pixel, float dist) {
	vec2 uv = (vec2(pixel) + 0.5) / vec2(params.size);
	return dist * dot(params.last_distance.xyz, vec3(uv, 1.0)) + params.last_distance.w;
}

// How far a still point moved on the screen, in pixels, as motion vectors count.
vec2 camera_motion(ivec2 pixel, float depth) {
	vec2 uv = (vec2(pixel) + 0.5) / vec2(params.size);
	vec4 last = params.last_clip * vec4(uv * 2.0 - 1.0, depth, 1.0);
	return (last.xy / last.w * 0.5 + 0.5 - uv) * vec2(params.size);
}

// How much the nearest distance in the history around a position differs from
// the expected one, as a share of the distance now.
float history_gap(vec2 position, float expected, float dist) {
	vec4 gaps = abs(textureGather(history_depth, position / vec2(params.size)) - expected) / dist;
	return min(min(gaps.x, gaps.y), min(gaps.z, gaps.w));
}

// Godot draws no motion for the sky and for materials in the transparent pass,
// like leaves with alpha antialiasing: exactly zero is left there. Most of them
// stand still in the world, but an object that moves with the camera, like a
// held item or the hair of a followed character, has zero too. This tells
// which fits better: how little the history at a position looks like the pixel
// now, first by distance, then by color.
float misfit(vec2 position, float expected, float dist, float slopes, vec3 color) {
	vec3 previous = compress(textureLod(history, position / vec2(params.size), 0.0).rgb);
	return (history_gap(position, expected, dist) - slopes > params.depth_tolerance ? 10.0 : 0.0)
			+ distance(to_ycocg(previous), color);
}

// Catmull-Rom in five taps: the corners weigh next to nothing.
vec4 sample_history(vec2 position) {
	vec2 center = floor(position - 0.5) + 0.5;
	vec2 f = position - center;
	vec2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
	vec2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
	vec2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
	vec2 w3 = f * f * (-0.5 + 0.5 * f);
	vec2 w12 = w1 + w2;
	vec2 texel = 1.0 / vec2(params.size);
	vec2 t0 = (center - 1.0) * texel;
	vec2 t12 = (center + w2 / w12) * texel;
	vec2 t3 = (center + 2.0) * texel;
	vec4 middle = textureLod(history, t12, 0.0);
	float w_middle = w12.x * w12.y;
	float w_up = w12.x * w0.y;
	float w_left = w0.x * w12.y;
	float w_right = w3.x * w12.y;
	float w_down = w12.x * w3.y;
	vec3 sum = compress(middle.rgb) * w_middle
			+ compress(textureLod(history, vec2(t12.x, t0.y), 0.0).rgb) * w_up
			+ compress(textureLod(history, vec2(t0.x, t12.y), 0.0).rgb) * w_left
			+ compress(textureLod(history, vec2(t3.x, t12.y), 0.0).rgb) * w_right
			+ compress(textureLod(history, vec2(t12.x, t3.y), 0.0).rgb) * w_down;
	return vec4(max(sum / (w_middle + w_up + w_left + w_right + w_down), vec3(0.0)), middle.a);
}

void main() {
	ivec2 pixel = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(pixel, params.size))) {
		return;
	}
	vec3 current = vec3(0.0);
	vec3 fresh = vec3(0.0);
	float current_weights = 0.0;
	float fresh_weights = 0.0;
	vec3 mean = vec3(0.0);
	vec3 deviation = vec3(0.0);
	float nearest = -1.0;
	float depth = 0.0;
	ivec2 nearest_pixel = pixel;
	for (int y = -1; y <= 1; y++) {
		for (int x = -1; x <= 1; x++) {
			ivec2 tap = clamp(pixel + ivec2(x, y), ivec2(0), params.size - 1);
			vec3 c = to_ycocg(compress(max(texelFetch(color_buffer, tap, 0).rgb, vec3(0.0))));
			mean += c;
			deviation += c * c;
			// From this pixel's center to where the tap lies without the jitter.
			vec2 offset = vec2(x, y) - params.jitter;
			float w = exp(-FILTER * dot(offset, offset));
			current += c * w;
			current_weights += w;
			w = exp(-FRESH_FILTER * dot(offset, offset));
			fresh += c * w;
			fresh_weights += w;
			float tap_depth = texelFetch(depth_buffer, tap, 0).r; // Reverse-Z: larger is nearer.
			if (tap_depth > nearest) {
				nearest = tap_depth;
				nearest_pixel = tap;
			}
			if (x == 0 && y == 0) {
				depth = tap_depth;
			}
		}
	}
	current /= current_weights;
	fresh /= fresh_weights;
	mean /= 9.0;
	deviation = sqrt(max(deviation / 9.0 - mean * mean, vec3(0.0)));
	float dist = view_distance(depth);
	imageStore(out_depth, pixel, vec4(dist));

	// The motion of the nearest surface, so that edges move with their object.
	vec2 motion = texelFetch(velocity_buffer, nearest_pixel, 0).xy * vec2(params.size);
	float slopes = (slope(dist, pixel, ivec2(1, 0)) + slope(dist, pixel, ivec2(0, 1))) / dist;
	// How much of the pixel something transparent changed, and whether it is a
	// surface with a depth of its own, like water. The motion is then that of
	// what lies behind it.
	float transparent = 0.0;
	bool covered = false;
	if ((params.flags & FLAG_SNAPSHOT) != 0u) {
		vec4 opaque = texelFetch(snapshot, pixel, 0);
		vec3 now = compress(max(texelFetch(color_buffer, pixel, 0).rgb, vec3(0.0)));
		transparent = smoothstep(0.02, 0.15, max3(abs(now - compress(max(opaque.rgb, vec3(0.0))))));
		covered = transparent > 0.0 && abs(depth - opaque.a) > 0.002 * depth;
	}
	bool undrawn = motion == vec2(0.0);
	if (undrawn || covered) {
		vec2 still = camera_motion(nearest_pixel, nearest);
		vec2 center = vec2(pixel) + 0.5;
		if (length(still) < 0.5 || misfit(center + still, last_distance(pixel, dist), dist, slopes, current)
				<= misfit(center + motion, undrawn ? dist : last_distance(pixel, dist), dist, slopes, current)) {
			motion = still;
		}
	}
	vec2 position = vec2(pixel) + 0.5 + motion;
	float frames = 0.0;
	vec3 result = fresh;
	if ((params.flags & FLAG_RESET) == 0u && all(greaterThanEqual(position, vec2(0.0))) && all(lessThan(position, vec2(params.size)))) {
		vec4 previous = sample_history(position);
		// Clip towards the mean, which keeps the hue better than a clamp.
		vec3 away = to_ycocg(previous.rgb) - mean;
		float difference = max3(abs(away) / (deviation + 0.0001));
		float tolerance = min(params.history_tolerance, undrawn ? LEAF_TOLERANCE : SURFACE_TOLERANCE);
		float outside = difference / mix(params.history_tolerance, tolerance, transparent);
		vec3 kept = mean + away / max(outside, 1.0);

		// Where the image moves, the history may be of something else: behind
		// each blade of grass the next one appears. Then nothing at this
		// distance was there. A still image needs no test, and the jitter
		// would make thin things fail it.
		float speed = length(motion);
		float gap = history_gap(position, last_distance(pixel, dist), dist) - slopes;
		float uncovered = smoothstep(params.depth_tolerance, params.depth_tolerance * 3.0, gap)
				* smoothstep(0.5, 2.5, speed);

		float limit = mix(params.max_frames, params.motion_frames, clamp(speed / 8.0, 0.0, 1.0));
		frames = min(previous.a, limit - 1.0) * (1.0 - uncovered);

		// Waves, smoke, or leaves in the wind move without a motion vector. The
		// history shows it: the less it looks like the frame, the less it counts.
		float outdated = max(difference - (undrawn ? LEAF_OUTDATED : SURFACE_OUTDATED), 0.0);
		frames /= 1.0 + transparent * (undrawn ? LEAF_DROP : SURFACE_DROP) * outdated * outdated;
		float share = 1.0 / (frames + 1.0);
		result = mix(kept, mix(current, fresh, share), share);
	}
	imageStore(out_history, pixel, vec4(expand(clamp(to_rgb(result), vec3(0.0), vec3(0.9995))), frames + 1.0));
}
