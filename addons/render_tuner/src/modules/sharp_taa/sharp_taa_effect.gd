@tool
class_name SharpTAAEffect
extends RenderTunerModule
## Sharp TAA: temporal anti-aliasing for the Forward+ renderer that replaces the
## look of Godot's own TAA: sharper, above all in motion, and made for thin
## foliage.
##
## Godot's TAA stays on, as it jitters the camera and draws the motion vectors.
## This effect runs right before Godot resolves them, blends the frame into a
## history of its own, and makes Godot's pass hand the result on. It does
## nothing without TAA, or while a temporal upscaler (FSR 2, MetalFX) takes its
## place.

const CONTEXT: StringName = &"sharp_taa"
## Two of each: one to read, one to write, taking turns.
const COLORS: Array[StringName] = [&"color_a", &"color_b"]
const DEPTHS: Array[StringName] = [&"depth_a", &"depth_b"]
const SNAPSHOT: StringName = &"snapshot"
const SHADER_NAMES: Array[String] = ["sharp_taa_snapshot", "sharp_taa_resolve", "sharp_taa_finish"]
const FLAG_RESET: int = 1
const FLAG_SNAPSHOT: int = 2

## How many frames are averaged where the image stands still. More is steadier,
## but slower to follow changes of light.
var max_frames: int = 16
## How many frames are averaged where the image moves fast. Fewer stay sharper,
## more are smoother.
var motion_frames: int = 3
## Sharpens the finished image, except where it is too new to be free of noise.
var sharpness: float = 1.0
## How far older frames may differ from the colors around a pixel now. Higher
## flickers less, lower leaves fewer trails behind moving things.
var history_tolerance: float = 2.0
## While the image moves, older frames are dropped where the distance changed by
## more than this share. Lower is sharper but noisier, higher is smoother but
## blurs dense foliage.
var depth_tolerance: float = 0.003

## The view Render Tuner tunes, set by it. Its TAA is on while the effect is.
var viewport: Viewport
## Runs earlier in the frame, as an effect has only one place in it. Render
## Tuner adds it to the Compositor along with this one. Without it, transparent
## things smear more.
var companion: CompositorEffect

## The view whose TAA this effect turned on, to turn it off again.
var _switched: Viewport

var _rd: RenderingDevice
var _shaders: Dictionary = {}  # name -> RID
var _pipelines: Dictionary = {}  # name -> RID
var _sampler: RID
## Render thread: the instance id of the render buffers the snapshot is of.
var _snapshot_of: int = 0
## Render thread: a view's render buffers' instance id -> [frame it was drawn,
## index of the textures written then, camera transform, projections without
## jitter].
var _views: Dictionary = {}


func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	access_resolved_depth = true
	needs_motion_vectors = true
	companion = Snapshot.new()
	companion.effect = weakref(self)
	var base: String = get_script().resource_path.get_base_dir()
	var files: Dictionary = {}
	for shader_name: String in SHADER_NAMES:
		files[shader_name] = load(base.path_join("shaders/%s.glsl" % shader_name)) as RDShaderFile
	RenderingServer.call_on_render_thread(_initialize_compute.bind(files))


func _notification(what: int) -> void:
	if what != NOTIFICATION_PREDELETE or _rd == null:
		return
	RenderingServer.call_on_render_thread(_release.bind(_rd, _shaders.values() + [_sampler]))


# --- Render Tuner module ------------------------------------------------------


func get_section() -> String:
	return "Anti-aliasing"


func get_schema() -> Array:
	return [
		{"key": "max_frames", "label": "Frames", "type": "int",
			"min": 2, "max": 64, "step": 1},
		{"key": "motion_frames", "label": "Frames in Motion", "type": "int",
			"min": 2, "max": 64, "step": 1},
		{"key": "sharpness", "label": "Sharpness", "type": "float",
			"min": 0.0, "max": 1.0, "step": 0.05},
		{"key": "history_tolerance", "label": "History Tolerance", "type": "float",
			"min": 0.5, "max": 4.0, "step": 0.05},
		{"key": "depth_tolerance", "label": "Depth Tolerance", "type": "float",
			"min": 0.001, "max": 0.05, "step": 0.001},
	]


func get_hint() -> String:
	return "Turns Godot's TAA on and replaces its look. Has no effect with FSR 2 or MetalFX Temporal scaling, which bring their own."


func set_active(active: bool) -> void:
	enabled = active
	companion.enabled = active
	if active:
		_request_taa()
	else:
		_release_taa()


func _request_taa() -> void:
	if not enabled or not is_instance_valid(viewport) or viewport.use_taa:
		return
	_release_taa()
	viewport.use_taa = true
	_switched = viewport


func _release_taa() -> void:
	if is_instance_valid(_switched):
		_switched.use_taa = false
	_switched = null


# --- Render thread ------------------------------------------------------------


func _initialize_compute(files: Dictionary) -> void:
	_rd = RenderingServer.get_rendering_device()
	if _rd == null:
		return  # Compatibility renderer.
	for shader_name: String in files:
		var file: RDShaderFile = files[shader_name]
		if file == null:
			push_error("Sharp TAA: failed to load shader %s (import the addon first)" % shader_name)
			return
		var spirv: RDShaderSPIRV = file.get_spirv()
		var error: String = str(spirv.compile_error_compute).strip_edges()
		if not error.is_empty():
			push_error("Sharp TAA %s: %s" % [shader_name, error])
			return
		var shader: RID = _rd.shader_create_from_spirv(spirv, shader_name)
		if not shader.is_valid():
			return
		_shaders[shader_name] = shader
		_pipelines[shader_name] = _rd.compute_pipeline_create(shader)
	var state := RDSamplerState.new()
	state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
	state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	state.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	_sampler = _rd.sampler_create(state)


static func _release(rd: RenderingDevice, rids: Array) -> void:
	for rid: RID in rids:
		if rid.is_valid():
			rd.free_rid(rid)  # A shader takes its pipeline with it.


func _render_callback(callback_type: int, render_data: RenderData) -> void:
	if callback_type != effect_callback_type or not _sampler.is_valid():
		return
	var buffers: RenderSceneBuffersRD = render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene_data: RenderSceneData = render_data.get_render_scene_data()
	if buffers == null or scene_data == null:
		return
	if not buffers.get_use_taa():
		_request_taa.call_deferred()  # Something else, like a saved setting, turned it off.
		return
	var size: Vector2i = buffers.get_internal_size()
	var frame: int = Engine.get_frames_drawn()
	var id: int = buffers.get_instance_id()
	var last: Array = _views.get(id, [-1, 0, Transform3D(), []])
	# After a frame without this view, its history is of somewhere else.
	var flags: int = FLAG_RESET if _ensure_textures(buffers, size) or last[0] != frame - 1 else 0
	if _snapshot_of == id:
		flags |= FLAG_SNAPSHOT
	_snapshot_of = 0
	var read: int = last[1]
	var write: int = 1 - read
	if _views.size() >= 32 and not _views.has(id):
		_views.clear()  # Views that are gone. The others lose one frame's history.
	var camera: Transform3D = scene_data.get_cam_transform()
	var movement: Transform3D = last[2].affine_inverse() * camera
	var projections: Array = []
	_views[id] = [frame, write, camera, projections]

	for view: int in buffers.get_view_count():
		var projection: Projection = scene_data.get_view_projection(view)
		var orthogonal: bool = projection.z.w == 0.0
		var shift: Vector2 = _jitter(projection, orthogonal)
		var jitter: Vector2 = shift * Vector2(size) * 0.5
		var steady: Projection = _without_jitter(projection, orthogonal, shift)
		projections.append(steady)
		var last_steady: Projection = last[3][view] if view < last[3].size() else steady
		var last_clip: Projection = last_steady * Projection(movement) * steady.inverse()
		var color: RID = buffers.get_color_layer(view)
		var velocity: RID = buffers.get_velocity_layer(view)
		var accumulated: RID = buffers.get_texture_slice(CONTEXT, COLORS[write], view, 0, 1, 1)
		var push := PackedByteArray()
		push.resize(128)
		push.encode_s32(0, size.x)
		push.encode_s32(4, size.y)
		push.encode_float(8, jitter.x)
		push.encode_float(12, jitter.y)
		push.encode_float(16, projection.z.z)
		push.encode_float(20, projection.w.z)
		push.encode_u32(24, 1 if orthogonal else 0)
		push.encode_u32(28, flags)
		push.encode_float(32, max_frames)
		push.encode_float(36, mini(motion_frames, max_frames))
		push.encode_float(40, history_tolerance)
		push.encode_float(44, depth_tolerance)
		var last_distance: Vector4 = _last_distance(projection, orthogonal, movement)
		push.encode_float(48, last_distance.x)
		push.encode_float(52, last_distance.y)
		push.encode_float(56, last_distance.z)
		push.encode_float(60, last_distance.w)
		for column: int in 4:
			for row: int in 4:
				push.encode_float(64 + column * 16 + row * 4, last_clip[column][row])
		_dispatch("sharp_taa_resolve", [
			_sampled(0, color),
			_sampled(1, buffers.get_depth_layer(view)),
			_sampled(2, velocity),
			_sampled(3, buffers.get_texture_slice(CONTEXT, COLORS[read], view, 0, 1, 1)),
			_image(4, accumulated),
			_sampled(5, buffers.get_texture_slice(CONTEXT, DEPTHS[read], view, 0, 1, 1)),
			_image(6, buffers.get_texture_slice(CONTEXT, DEPTHS[write], view, 0, 1, 1)),
			_sampled(7, buffers.get_texture_slice(CONTEXT, SNAPSHOT, view, 0, 1, 1)),
		], push, size)
		push = PackedByteArray()
		push.resize(16)
		push.encode_s32(0, size.x)
		push.encode_s32(4, size.y)
		push.encode_float(8, sharpness)
		_dispatch("sharp_taa_finish", [
			_sampled(0, accumulated),
			_image(1, color),
			_image(2, velocity),
		], push, size)


## Keeps the frame before the transparent pass.
func _take_snapshot(buffers: RenderSceneBuffersRD) -> void:
	if buffers == null or not _sampler.is_valid() or not buffers.get_use_taa():
		return
	var size: Vector2i = buffers.get_internal_size()
	var id: int = buffers.get_instance_id()
	if _ensure_textures(buffers, size):
		_views.erase(id)  # The history is new as well.
	var push := PackedByteArray()
	push.resize(16)
	push.encode_s32(0, size.x)
	push.encode_s32(4, size.y)
	for view: int in buffers.get_view_count():
		_dispatch("sharp_taa_snapshot", [
			_sampled(0, buffers.get_color_layer(view)),
			_sampled(1, buffers.get_depth_layer(view)),
			_image(2, buffers.get_texture_slice(CONTEXT, SNAPSHOT, view, 0, 1, 1)),
		], push, size)
	_snapshot_of = id


## The camera's jitter as a shift in clip space (-1 to 1 across the view). An
## off-center projection, like an XR eye's, hides it: none then.
func _jitter(projection: Projection, orthogonal: bool) -> Vector2:
	var shift := Vector2(projection.w.x, projection.w.y) if orthogonal \
			else Vector2(projection.z.x, projection.z.y) / projection.z.w
	return shift if maxf(absf(shift.x), absf(shift.y)) < 0.01 else Vector2.ZERO


func _without_jitter(projection: Projection, orthogonal: bool, shift: Vector2) -> Projection:
	var offset := Vector4(shift.x, shift.y, 0.0, 0.0)
	if orthogonal:
		projection.w -= offset
	else:
		projection.z -= offset * projection.z.w
	return projection


## How far a still point was from the camera plane a frame ago: with its screen
## UV and its distance now, distance * (x * u + y * v + z) + w.
func _last_distance(projection: Projection, orthogonal: bool, movement: Transform3D) -> Vector4:
	if orthogonal:
		return Vector4(0.0, 0.0, 1.0, -movement.origin.z)
	# The view position is distance * ((ndc + center) / scale, -1).
	var x: float = -movement.basis.x.z / projection.x.x
	var y: float = -movement.basis.y.z / projection.y.y
	return Vector4(2.0 * x, 2.0 * y,
			movement.basis.z.z + x * (projection.z.x - 1.0) + y * (projection.z.y - 1.0),
			-movement.origin.z)


## Creates the view's textures; Godot drops them when the view changes size.
## Returns whether they are new.
func _ensure_textures(buffers: RenderSceneBuffersRD, size: Vector2i) -> bool:
	if buffers.has_texture(CONTEXT, COLORS[0]):
		return false
	var usage: int = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var version: Dictionary = Engine.get_version_info()
	for texture_name: StringName in COLORS + DEPTHS + [SNAPSHOT]:
		var format: int = RenderingDevice.DATA_FORMAT_R32_SFLOAT \
				if texture_name in DEPTHS else RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
		var args: Array = [CONTEXT, texture_name, format, usage, RenderingDevice.TEXTURE_SAMPLES_1,
				size, buffers.get_view_count(), 1, true]
		# 4.4 added a required argument, discardable.
		if version["major"] > 4 or version["minor"] >= 4:
			args.append(false)
		buffers.callv(&"create_texture", args)
	return true


func _dispatch(shader_name: String, uniforms: Array, push: PackedByteArray, size: Vector2i) -> void:
	var list: int = _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, _pipelines[shader_name])
	_rd.compute_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(_shaders[shader_name], 0, uniforms), 0)
	_rd.compute_list_set_push_constant(list, push, push.size())
	_rd.compute_list_dispatch(list, ceili(size.x / 8.0), ceili(size.y / 8.0), 1)
	_rd.compute_list_end()


func _sampled(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	uniform.binding = binding
	uniform.add_id(_sampler)
	uniform.add_id(texture)
	return uniform


func _image(binding: int, texture: RID) -> RDUniform:
	var uniform := RDUniform.new()
	uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	uniform.binding = binding
	uniform.add_id(texture)
	return uniform


class Snapshot extends CompositorEffect:
	var effect: WeakRef

	func _init() -> void:
		effect_callback_type = EFFECT_CALLBACK_TYPE_PRE_TRANSPARENT
		access_resolved_color = true
		access_resolved_depth = true

	func _render_callback(_callback_type: int, render_data: RenderData) -> void:
		var owner: SharpTAAEffect = effect.get_ref()
		if owner != null:
			owner._take_snapshot(render_data.get_render_scene_buffers() as RenderSceneBuffersRD)
