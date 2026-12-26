package fsim

import "core:fmt"
import "core:slice"
import "forge:debug_ui"
import "forge:gpu"
import mu "vendor:microui"

// Measures how long frames take. The numbers change twice per second, or nobody could read them.
Performance :: struct {
	shown:     Frame_Times, // averages of the last period
	worst:     f64,         // the slowest frame of it

	measuring: Frame_Times, // sums of the current period
	worst_now: f64,
	frames:    int,
}

// In seconds.
Frame_Times :: struct {
	total: f64, // from one frame to the next, so including the wait for the screen
	cpu:   f64, // without waiting
	gpu:   [dynamic; gpu.MAX_TIMINGS]gpu.Timing, // the parts of `cmd_time`
}

PERFORMANCE_PERIOD :: 0.5 // s

// Call once per frame, also when the panel is hidden. `waited` is the part of `total` that the CPU did nothing.
performance_measure :: proc(p: ^Performance, total, waited: f64, timings: []gpu.Timing) {
	p.measuring.total += total
	p.measuring.cpu   += total - waited
	p.worst_now        = max(p.worst_now, total)
	p.frames          += 1
	outer: for timing in timings {
		for &part in p.measuring.gpu {
			if part.name == timing.name {
				part.seconds += timing.seconds
				continue outer
			}
		}
		append(&p.measuring.gpu, timing)
	}

	if p.measuring.total >= PERFORMANCE_PERIOD {
		average := p.measuring
		average.total /= f64(p.frames)
		average.cpu   /= f64(p.frames)
		for &part in average.gpu { part.seconds /= f64(p.frames) }
		p^ = {shown = average, worst = p.worst_now}
	}
}

// What the graphics card works on, in the names of `cmd_time`. What isn't here goes to the last group.
Part_Group :: enum { Ground, Sky, Sea, Picture, Other }

@(rodata)
PART_GROUPS := [Part_Group][]string{
	.Ground  = {"Terrain", "Runways", "Forests", "Buildings", "Lights", "Models", "Shadows"},
	.Sky     = {"Clouds", "Atmosphere", "Sky", "Stars"},
	.Sea     = {"Waves", "Sea"},
	.Picture = {"SSAO", "TAA", "Bloom", "Tone mapping"},
	.Other   = {},
}

performance_panel :: proc(ui: ^debug_ui.State, p: Performance) {
	milliseconds :: proc(ui: ^debug_ui.State, name: string, seconds: f64) {
		debug_ui.value(ui, name, "%.2f ms", seconds * 1000)
	}
	group_of :: proc(name: string) -> Part_Group {
		for names, group in PART_GROUPS {
			if slice.contains(names, name) { return group }
		}
		return .Other
	}

	ctx := &ui.ctx
	if mu.window(ctx, "Performance", {740, 20, 260, 370}, {.NO_CLOSE}) {
		gpu_total: f64
		groups: [Part_Group]f64
		for part in p.shown.gpu {
			gpu_total += part.seconds
			groups[group_of(part.name)] += part.seconds
		}

		mu.layout_row(ctx, {-1})
		if .ACTIVE in mu.header(ctx, "Frame", {.EXPANDED}) {
			debug_ui.value(ui, "FPS", "%.0f", 1 / p.shown.total if p.shown.total > 0 else 0)
			milliseconds(ui, "Frame time",  p.shown.total)
			milliseconds(ui, "Worst frame", p.worst)
			milliseconds(ui, "CPU",         p.shown.cpu)
			milliseconds(ui, "GPU",         gpu_total)
		}

		mu.layout_row(ctx, {-1})
		if .ACTIVE in mu.header(ctx, "GPU", {.EXPANDED}) {
			for seconds, group in groups {
				// Each opens to show its parts, and the sum stays visible either way.
				open := .ACTIVE in mu.begin_treenode(ctx, fmt.tprint(group))
				mu.draw_control_text(ctx, fmt.tprintf("%.2f ms", seconds * 1000), ctx.last_rect, .TEXT, {.ALIGN_RIGHT})
				if !open { continue }
				for part in p.shown.gpu {
					if group_of(part.name) == group { milliseconds(ui, part.name, part.seconds) }
				}
				mu.end_treenode(ctx)
			}
		}
	}
}
