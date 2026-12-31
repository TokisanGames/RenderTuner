@tool
extends RefCounted
## Push constants of ao_fog.glslinc, for AO effects that darken the rendered
## image: the view and the fogs of its Environment. Custom fog shaders,
## FogVolumes and sun scatter are not included.


## The whole push constant block. Without an environment, or in an orthogonal
## view, there is no fog.
static func push(size: Vector2i, scene_data: RenderSceneData, environment: Environment) -> PackedByteArray:
	# In Projection, .z.x is column 2, row 0.
	var projection: Projection = scene_data.get_cam_projection()
	var values := PackedFloat32Array()
	values.resize(22)
	values[2] = 1.0 / projection.x.x
	values[3] = 1.0 / projection.y.y
	values[4] = projection.z.x / projection.x.x
	values[5] = projection.z.y / projection.y.y
	values[6] = projection.z.z
	values[7] = projection.w.z
	if environment != null and projection.z.w != 0.0:
		var camera: Transform3D = scene_data.get_cam_transform()
		if environment.fog_enabled:
			values[0] = environment.fog_density
			values[1] = environment.fog_height_density
			if environment.fog_mode == Environment.FOG_MODE_DEPTH:
				# An end of 0 is the camera's far plane.
				var end: float = environment.fog_depth_end
				if end <= 0.0:
					end = projection.w.z / projection.z.z
				values[10] = minf(environment.fog_depth_begin, end - 0.001)
				values[11] = end
				values[12] = maxf(environment.fog_depth_curve, 0.0001)
			values[13] = environment.fog_aerial_perspective
			values[14] = camera.basis.x.y
			values[15] = camera.basis.y.y
			values[16] = camera.basis.z.y
			values[17] = camera.origin.y - environment.fog_height
			var light: Color = environment.fog_light_color.srgb_to_linear() * environment.fog_light_energy
			values[18] = light.r
			values[19] = light.g
			values[20] = light.b
		if environment.volumetric_fog_enabled:
			values[8] = environment.volumetric_fog_density
			values[9] = environment.volumetric_fog_length
	return PackedInt32Array([size.x, size.y]).to_byte_array() + values.to_byte_array()
