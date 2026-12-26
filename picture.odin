package fsim

import "core:math"
import "forge:debug_ui"
import "forge:gpu"
import mu "vendor:microui"

// What the user can change about how everything looks.
Graphics :: struct {
	view:            View,
	using look:      Look,
	automatic:       bool, // adapts to how bright it is
	exposure:        f64,  // stops: each doubles the light
	field_of_view:   f64,  // degrees, from top to bottom
	tint:            f64,  // how much the ground gets the color that satellites see, instead of that of its material
	beams:           f64,  // of sunlight between clouds. 0 is how it looks in dry air.
	corners:         f64,  // how much darker they are, 1 is real
	using quality:   Quality,
}

// What makes it look better, but takes time.
Quality :: struct {
	resolution:      Resolution,
	terrain_detail:  f64, // how far away it still has small triangles: 1 is normal
	terrain_shadows: bool,
	plane_shadows:   bool,
	forests:         f64, // how far away there are trees: 1 is normal, and 0 is none
	buildings:       f64, // the same for buildings
	near_shadows:    bool, // of trees and buildings
	antialias:       bool,
	show_bloom:      bool,
	show_corners:    bool,
}
QUALITY_NORMAL :: Quality{terrain_detail = 1, terrain_shadows = true, plane_shadows = true, forests = 1, buildings = 1, near_shadows = true, antialias = true, show_bloom = true, show_corners = true}

// Of the world, compared to the window. Text and lines are always sharp.
Resolution :: enum { Full, High, Medium, Low, Half }
@(rodata)
RESOLUTIONS := [Resolution]f64{.Full = 1, .High = 0.85, .Medium = 0.75, .Low = 0.67, .Half = 0.5}
@(rodata)
RESOLUTION_NAMES := [Resolution]string{.Full = "100%", .High = "85%", .Medium = "75%", .Low = "67%", .Half = "50%"}

View :: enum { Eye, Camera }

// What is different between an eye and a camera.
Look :: struct {
	curve:      Curve,
	adaptation: f64, // 0 doesn't adapt, 1 makes everything equally bright
	limit:      f64, // stops, how much more than by day it can get out of the light in the dark
	brighter:   f64, // s, to get used to more light
	darker:     f64, // s, to less
	contrast:   f64,
	saturation: f64,
	warmth:     f64,
	local:      f64, // how much each part of the image adapts by itself
	night:      f64, // how much color disappears in the dark
	vignette:   f64, // how much darker the corners are
	bloom:      f64, // the part of the light that goes astray
	blades:     f64, // of the lens, only for cameras
	roundness:  f64, // of the blades: 0 is straight, 1 a circle
}

// How light becomes a color on the screen. Must match picture.slang.
Curve :: enum u32 { AgX, ACES, Neutral }

@(rodata)
VIEW_NAMES := [View]string{.Eye = "Eye", .Camera = "Camera"}
@(rodata)
CURVE_NAMES := [Curve]string{.AgX = "AgX", .ACES = "ACES", .Neutral = "PBR Neutral"}

@(rodata)
LOOKS := [View]Look{
	// Without a Moon there is a limit to what eyes can do, so the ground stays black. Cameras that film can't take 30 s for a picture, as those for
	// photos of the night do. This is f/1.8, 1/50 s and ISO 12800: a full Moon is enough for that, and without one there are only the lamps.
	// A night still looks like a night. Real eyes need half an hour to adapt to it, but nobody wants to wait for that.
	.Eye    = {adaptation = 0.75, limit = 18.5, brighter = 0.4, darker = 2.5, contrast = 1.08, saturation = 1.2, local = 0.3, night = 0.8, bloom = 0.065, blades = 7},
	.Camera = {adaptation = 0.92, limit = 14.5, brighter = 0.8, darker = 0.8, contrast = 1.25, saturation = 1.2, vignette = 0.35, bloom = 0.05, blades = 7, roundness = 0.1},
}

graphics_default :: proc() -> Graphics {
	return {look = LOOKS[.Eye], automatic = true, field_of_view = 60, tint = 0.5, beams = 1, corners = 1, quality = QUALITY_NORMAL}
}

graphics_panel :: proc(ui: ^debug_ui.State, g: ^Graphics) {
	ctx := &ui.ctx
	if mu.window(ctx, "Graphics", {900, 20, 340, 790}, {.NO_CLOSE}) {
		if .ACTIVE in mu.header(ctx, "Camera", {.EXPANDED}) {
			if debug_ui.dropdown(ui, "Preset", &g.view, VIEW_NAMES) { g.look = LOOKS[g.view] }
			debug_ui.slider(ui, "Field of view", &g.field_of_view, 2, 110, "%.0f deg")
			mu.layout_row(ctx, {-1})
		}
		if .ACTIVE in mu.header(ctx, "Quality", {.EXPANDED}) {
			debug_ui.dropdown(ui, "Resolution", &g.resolution, RESOLUTION_NAMES)
			debug_ui.slider(ui, "Terrain LOD", &g.terrain_detail, 0.5, 1.5, "%.2f x")
			debug_ui.slider(ui, "Tree distance", &g.forests, 0, 2, "%.2f x")
			debug_ui.slider(ui, "Building distance", &g.buildings, 0, 2, "%.2f x")
			mu.layout_row(ctx, {-1})
			mu.checkbox(ctx, "Terrain shadows", &g.terrain_shadows)
			mu.checkbox(ctx, "Aircraft shadow", &g.plane_shadows)
			mu.checkbox(ctx, "Tree and building shadows", &g.near_shadows)
			mu.checkbox(ctx, "Anti-aliasing (TAA)",      &g.antialias)
			mu.checkbox(ctx, "Bloom",                    &g.show_bloom)
			mu.checkbox(ctx, "Ambient occlusion (SSAO)", &g.show_corners)
		}
		if .ACTIVE in mu.header(ctx, "Effects", {.EXPANDED}) {
			if .ACTIVE in mu.treenode(ctx, "Exposure", {.EXPANDED}) {
				debug_ui.slider(ui, "Compensation", &g.exposure, -5, 5, "%+.1f EV")
				mu.layout_row(ctx, {-1})
				mu.checkbox(ctx, "Auto exposure", &g.automatic)
				if g.automatic {
					debug_ui.slider(ui, "Strength",         &g.adaptation, 0,    1,  "%.2f")
					debug_ui.slider(ui, "Maximum",          &g.limit,      0,    20, "%+.1f EV")
					debug_ui.slider(ui, "Light adaptation", &g.brighter,   0.05, 5,  "%.1f s")
					debug_ui.slider(ui, "Dark adaptation",  &g.darker,     0.05, 20, "%.1f s")
					debug_ui.slider(ui, "Local exposure",   &g.local,      0,    1,  "%.2f")
					debug_ui.slider(ui, "Night desat.",     &g.night,      0,    1,  "%.2f")
				}
				mu.layout_row(ctx, {-1})
			}
			if .ACTIVE in mu.treenode(ctx, "Color grading", {.EXPANDED}) {
				debug_ui.dropdown(ui, "Tone mapper", &g.curve, CURVE_NAMES)
				debug_ui.slider(ui, "Satellite tint", &g.tint,    0,   1, "%.2f")
				debug_ui.slider(ui, "Contrast",    &g.contrast,   0.5, 2, "%.2f")
				debug_ui.slider(ui, "Saturation",  &g.saturation, 0,   2, "%.2f")
				debug_ui.slider(ui, "Temperature", &g.warmth,     -1,  1, "%+.2f")
				mu.layout_row(ctx, {-1})
			}
			if .ACTIVE in mu.treenode(ctx, "Light", {.EXPANDED}) {
				debug_ui.slider(ui, "God rays", &g.beams, 0, 20, "%.1f x")
				if g.show_bloom { debug_ui.slider(ui, "Bloom", &g.bloom, 0, 0.5, "%.3f") }
				if g.show_bloom && g.view == .Camera {
					debug_ui.slider(ui, "Aperture blades", &g.blades,    3, 12, "%.0f")
					debug_ui.slider(ui, "Blade curvature", &g.roundness, 0, 1,  "%.2f")
				}
				if g.show_corners { debug_ui.slider(ui, "SSAO", &g.corners, 0, 2, "%.2f") }
				debug_ui.slider(ui, "Vignette", &g.vignette, 0, 1, "%.2f")
				mu.layout_row(ctx, {-1})
			}
		}
		if .SUBMIT in mu.button(ctx, "Reset") { g^ = graphics_default() }
	}
}

// Explained in shaders/picture.slang.
Picture :: struct {
	device:         ^gpu.Device,
	meter_pipeline: gpu.Pipeline,
	blur_pipeline:  gpu.Pipeline,
	adapt_pipeline: gpu.Pipeline,
	show_pipeline:  gpu.Pipeline,
	depth_pipeline: gpu.Pipeline,
	image:          gpu.Texture, // what the world is drawn to
	meter:          gpu.Texture,
	regions:        gpu.Texture, // the same, but blurry
	adapted:        [2]gpu.Texture, // this frame and the last one, in turns
	current:        int,
	bloom:          Bloom,
	started:        bool, // `adapted` has something in it
	at_once:        int,  // for how many frames the eye still adapts without taking its time
}

// 16 bits are only enough because of what exposure.slang does.
WORLD_FORMAT :: gpu.Format.RGBA16_Float

@(private="file") METER_SIZE :: [2]int{64, 36}
@(private="file") DAY_EXPOSURE :: 0.55

Picture_Constants :: struct {
	bloom:      Bloom_Result,
	strength:   f32, // of the bloom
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

// Call when the size of what we draw changes. The GPU must be done with the old one.
picture_resize :: proc(p: ^Picture, size: [2]int) -> (err: gpu.Error) {
	if p.image != {} { gpu.texture_destroy(p.device, p.image) }
	p.image = {}
	p.image = gpu.texture_create(p.device, {size = size, format = WORLD_FORMAT}) or_return
	return
}

// Before drawing anything. Returns the texture with what the eye is used to, see exposure.slang.
picture_begin :: proc(p: ^Picture, cmd: ^gpu.Command_Buffer) -> u32 {
	if !p.started {
		// The shaders read it, so there has to be something in it.
		for t in p.adapted {
			gpu.cmd_begin_rendering(cmd, 1, {{texture = t, load_op = .Clear}})
			gpu.cmd_end_rendering(cmd)
		}
		p.started = true
		p.at_once = 5
	}
	return gpu.texture_index(p.device, p.adapted[p.current])
}

// `image`, which is `size` pixels large, to the screen. With `jumped`, the eyes don't need time to adapt, for when we jump somewhere else.
picture_draw :: proc(p: ^Picture, frame: gpu.Frame, image: gpu.Texture, size: [2]int, g: Graphics, dt: f64, jumped: bool) {
	cmd    := frame.cmd
	before := p.current
	// The image was made for what the eye was used to before. If that was very different, it takes a few frames to find the right one.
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

// Makes `depth` as large as the screen. Lines that we draw there later need it, to know what is in front of them.
picture_draw_depth :: proc(p: ^Picture, frame: gpu.Frame, depth, screen_depth: gpu.Texture) {
	constants := Picture_Constants{image = gpu.texture_index(p.device, depth)}
	gpu.cmd_begin_rendering(frame.cmd, frame.size, {}, gpu.Depth_Target{texture = screen_depth, load_op = .Dont_Care})
	gpu.cmd_set_pipeline(frame.cmd, p.depth_pipeline)
	gpu.cmd_push_constants(frame.cmd, &constants)
	gpu.cmd_draw(frame.cmd, 3)
	gpu.cmd_end_rendering(frame.cmd)
}
