package truenorth

import "core:math"
import "forge:gpu"

// Graphics settings.
Graphics :: struct {
	view:            View,
	using look:      Look,
	automatic:       bool, // automatic exposure
	exposure:        f64,  // EV compensation
	field_of_view:   f64,  // degrees, vertical
	tint:            f64,  // blend from material albedo to satellite albedo
	beams:           f64,  // intensity of crepuscular rays. 0 corresponds to clean air.
	corners:         f64,  // ambient occlusion strength, 1 is physically based
	using quality:   Quality,
}

// Quality settings.
Quality :: struct {
	resolution:      Resolution,
	terrain_detail:  f64, // LOD scale, 1 is default
	terrain_shadows: bool,
	plane_shadows:   bool,
	forests:         f64, // tree draw distance scale, 1 is default, and 0 disables forests
	buildings:       f64, // building draw distance scale
	near_shadows:    bool, // shadow maps of trees and buildings
	antialias:       bool,
	reflections:     bool, // screen-space, in windows. Requires antialiasing.
	show_bloom:      bool,
	show_corners:    bool,
}
QUALITY_NORMAL :: Quality{terrain_detail = 1, terrain_shadows = true, plane_shadows = true, forests = 1, buildings = 1, near_shadows = true, antialias = true, reflections = true, show_bloom = true, show_corners = true}

// Render resolution relative to the window. Overlays always use native resolution.
Resolution :: enum { Full, High, Medium, Low, Half }
@(rodata)
RESOLUTIONS := [Resolution]f64{.Full = 1, .High = 0.85, .Medium = 0.75, .Low = 0.67, .Half = 0.5}
@(rodata)
RESOLUTION_NAMES := [Resolution]string{.Full = "100%", .High = "85%", .Medium = "75%", .Low = "67%", .Half = "50%"}

View :: enum { Eye, Camera }

// Parameters that differ between the eye and camera presets.
Look :: struct {
	curve:      Curve,
	adaptation: f64, // 0 is fixed exposure, 1 normalizes to constant brightness
	limit:      f64, // EV, maximum gain relative to daylight
	brighter:   f64, // s, time constant of light adaptation
	darker:     f64, // s, time constant of dark adaptation
	contrast:   f64,
	saturation: f64,
	warmth:     f64,
	local:      f64, // local exposure strength
	night:      f64, // scotopic desaturation
	vignette:   f64, // vignette strength
	bloom:      f64, // fraction of scattered light
	blades:     f64, // aperture blades, camera presets only
	roundness:  f64, // blade curvature: 0 is straight, 1 is circular
}

// Tone mapping operators. Must match picture.slang.
Curve :: enum u32 { AgX, ACES, Neutral }

@(rodata)
VIEW_NAMES := [View]string{.Eye = "Eye", .Camera = "Camera"}
@(rodata)
CURVE_NAMES := [Curve]string{.AgX = "AgX", .ACES = "ACES", .Neutral = "PBR Neutral"}

@(rodata)
LOOKS := [View]Look{
	// Gain is limited, so that a moonless landscape stays black. Video cameras can't use the long exposures of night photography. The limit corresponds
	// to f/1.8, 1/50 s and ISO 12800, which is sufficient under a full Moon, while a moonless night only shows artificial lights.
	// Full dark adaptation of the eye takes about 30 minutes, which is shortened here.
	.Eye    = {adaptation = 0.75, limit = 18.5, brighter = 0.4, darker = 2.5, contrast = 1.08, saturation = 1.2, local = 0.3, night = 0.8, bloom = 0.065, blades = 7},
	.Camera = {adaptation = 0.92, limit = 14.5, brighter = 0.8, darker = 0.8, contrast = 1.25, saturation = 1.2, vignette = 0.35, bloom = 0.05, blades = 7, roundness = 0.1},
}

graphics_default :: proc() -> Graphics {
	return {look = LOOKS[.Eye], automatic = true, field_of_view = 60, tint = 0.5, beams = 1, corners = 1, quality = QUALITY_NORMAL}
}

// See shaders/picture.slang.
Picture :: struct {
	device:         ^gpu.Device,
	meter_pipeline: gpu.Pipeline,
	blur_pipeline:  gpu.Pipeline,
	adapt_pipeline: gpu.Pipeline,
	show_pipeline:  gpu.Pipeline,
	depth_pipeline: gpu.Pipeline,
	image:          gpu.Texture, // HDR render target
	meter:          gpu.Texture,
	regions:        gpu.Texture, // low-pass filtered copy, for local exposure
	adapted:        [2]gpu.Texture, // ping-pong: current and history
	current:        int,
	bloom:          Bloom,
	started:        bool, // `adapted` is valid
	at_once:        int,  // remaining frames of instantaneous adaptation
}

// Half precision suffices due to pre-exposure, see exposure.slang.
WORLD_FORMAT :: gpu.Format.RGBA16_Float

@(private="file") METER_SIZE :: [2]int{64, 36}
@(private="file") DAY_EXPOSURE :: 0.55

Picture_Constants :: struct {
	bloom:      Bloom_Result,
	strength:   f32, // bloom strength
	image:      u32,
	meter:      u32,
	regions:    u32,
	adapted:    u32,
	scaled_by:  u32,
	curve:      Curve,
	automatic:  b32,
	exposure:   f32,
	adaptation: f32,
	brighter:   f32,
	darker:     f32,
	contrast:   f32,
	saturation: f32,
	warmth:     f32,
	local:      f32,
	night:      f32,
	vignette:   f32,
	limit:      f32,
}

picture_create :: proc(p: ^Picture, device: ^gpu.Device, screen_format: gpu.Format) -> gpu.Error {
	p.device = device
	create :: proc(device: ^gpu.Device, entry: string, format: gpu.Format) -> (gpu.Pipeline, gpu.Error) {
		return gpu.pipeline_create(device, {
			shader         = #load("build/shaders/picture.spv", []u32),
			fragment_entry = entry,
			color_formats  = {format},
		})
	}
	p.meter_pipeline = create(device, "meter_fragment", .R32_Float) or_return
	p.blur_pipeline  = create(device, "blur_fragment",  .R32_Float) or_return
	p.adapt_pipeline = create(device, "adapt_fragment", .R32_Float) or_return
	p.show_pipeline  = create(device, "show_fragment",  screen_format) or_return
	p.depth_pipeline = gpu.pipeline_create(device, {
		shader         = #load("build/shaders/picture.spv", []u32),
		fragment_entry = "depth_fragment",
		depth_format   = .D32_Float,
		depth_compare  = .Always,
		depth_write    = true,
	}) or_return
	bloom_create(&p.bloom, device) or_return
	p.meter   = gpu.texture_create(device, {size = METER_SIZE, format = .R32_Float}) or_return
	p.regions = gpu.texture_create(device, {size = METER_SIZE, format = .R32_Float}) or_return
	for &t in p.adapted { t = gpu.texture_create(device, {size = 1, format = .R32_Float}) or_return }
	return nil
}

// Call when the render resolution changes. The GPU must no longer use the previous target.
picture_resize :: proc(p: ^Picture, size: [2]int) -> (err: gpu.Error) {
	if p.image != {} { gpu.texture_destroy(p.device, p.image) }
	p.image = {}
	p.image = gpu.texture_create(p.device, {size = size, format = WORLD_FORMAT}) or_return
	return
}

// Call before any drawing. Returns the texture with the adapted luminance, see exposure.slang.
picture_begin :: proc(p: ^Picture, cmd: ^gpu.Command_Buffer) -> u32 {
	if !p.started {
		// Sampled by the shaders before the first write, so it must be initialized.
		for t in p.adapted {
			gpu.cmd_begin_rendering(cmd, 1, {{texture = t, load_op = .Clear}})
			gpu.cmd_end_rendering(cmd)
		}
		p.started = true
		p.at_once = 5
	}
	return gpu.texture_index(p.device, p.adapted[p.current])
}

// Resolves `image`, of `size` pixels, to the swapchain. `jumped` skips temporal adaptation after a teleport.
picture_draw :: proc(p: ^Picture, frame: gpu.Frame, image: gpu.Texture, size: [2]int, g: Graphics, dt: f64, jumped: bool) {
	cmd    := frame.cmd
	before := p.current
	// The image is pre-exposed with the previous adaptation. After a large change, convergence takes several frames.
	if jumped { p.at_once = 5 }
	at_once  := p.at_once > 0
	p.at_once = max(p.at_once - 1, 0)
	p.current = 1 - before

	constants := Picture_Constants{
		strength   = f32(g.bloom) if g.show_bloom else 0,
		image      = gpu.texture_index(p.device, image),
		meter      = gpu.texture_index(p.device, p.meter),
		regions    = gpu.texture_index(p.device, p.regions),
		adapted    = gpu.texture_index(p.device, p.adapted[before]),
		scaled_by  = gpu.texture_index(p.device, p.adapted[before]),
		curve      = g.curve,
		automatic  = b32(g.automatic),
		exposure   = f32(DAY_EXPOSURE * math.pow(2, g.exposure)),
		adaptation = f32(g.adaptation),
		brighter   = 1 if at_once else f32(1 - math.exp(-dt / g.brighter)),
		darker     = 1 if at_once else f32(1 - math.exp(-dt / g.darker)),
		contrast   = f32(g.contrast),
		saturation = f32(g.saturation),
		warmth     = f32(g.warmth),
		local      = f32(g.local),
		night      = f32(g.night),
		vignette   = f32(g.vignette),
		limit      = f32(g.limit),
	}
	if constants.strength > 0 {
		gpu.cmd_time(cmd, "Bloom")
		constants.bloom = bloom_draw(&p.bloom, cmd, image, size, g)
		gpu.cmd_time(cmd, "Tone mapping")
	}
	draw_full_screen(cmd, p.meter_pipeline, &constants, METER_SIZE, p.meter)
	draw_full_screen(cmd, p.blur_pipeline,  &constants, METER_SIZE, p.regions)
	draw_full_screen(cmd, p.adapt_pipeline, &constants, 1, p.adapted[p.current])
	constants.adapted = gpu.texture_index(p.device, p.adapted[p.current])
	draw_full_screen(cmd, p.show_pipeline, &constants, frame.size, frame.target)
}

// Upsamples `depth` to window resolution, for the depth test of overlay lines.
picture_draw_depth :: proc(p: ^Picture, frame: gpu.Frame, depth, screen_depth: gpu.Texture) {
	constants := Picture_Constants{image = gpu.texture_index(p.device, depth)}
	gpu.cmd_begin_rendering(frame.cmd, frame.size, {}, gpu.Depth_Target{texture = screen_depth, load_op = .Dont_Care})
	gpu.cmd_set_pipeline(frame.cmd, p.depth_pipeline)
	gpu.cmd_push_constants(frame.cmd, &constants)
	gpu.cmd_draw(frame.cmd, 3)
	gpu.cmd_end_rendering(frame.cmd)
}
