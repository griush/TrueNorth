package fsim

import "forge:debug_ui"
import mu "vendor:microui"

// Measures how long frames take. The numbers change twice per second, or nobody could read them.
Performance :: struct {
	average, worst: f64, // seconds per frame, during the last period

	// Of the period that we are measuring now.
	elapsed:        f64,
	frames:         int,
	worst_so_far:   f64,
}

PERFORMANCE_PERIOD :: 0.5 // s

// Call once per frame, also when the panel is hidden. `dt` is the time since the last one.
performance_measure :: proc(p: ^Performance, dt: f64) {
	p.elapsed      += dt
	p.frames       += 1
	p.worst_so_far  = max(p.worst_so_far, dt)
	if p.elapsed >= PERFORMANCE_PERIOD {
		p^ = {average = p.elapsed / f64(p.frames), worst = p.worst_so_far}
	}
}

// This includes waiting for the screen (vsync), so it never shows more FPS than the screen can.
performance_panel :: proc(ui: ^debug_ui.State, p: Performance) {
	if mu.window(&ui.ctx, "Performance", {740, 20, 240, 135}, {.NO_CLOSE}) {
		debug_ui.value(ui, "FPS",         "%.0f", 1 / p.average if p.average > 0 else 0)
		debug_ui.value(ui, "Frame time",  "%.2f ms", p.average * 1000)
		debug_ui.value(ui, "Worst frame", "%.2f ms", p.worst * 1000)
	}
}
