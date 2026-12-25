package fsim

import "core:fmt"
import "earth"
import "flight"
import "forge:debug_ui"
import "pack"
import mu "vendor:microui"

// What the panel shows. See pack_editor.odin for how it changes packs.
Inspector :: struct {
	source:  int, // in `Models.packs`
	id:      u32, // of the entry in that pack. 0 is nothing.
	version: f64, // of the models that were placed. Higher is simpler.
}

// Everything that is in the packs: on the left a list, and on the right what we know about one of those things.
models_panel :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, models: ^Models, forests: ^Forest_Renderer, editor: ^Pack_Editor) {
	ctx := &ui.ctx
	inspector := &editor.inspector
	visible := mu.window(ctx, "Asset packs", {740, 40, 640, 640}, {.NO_CLOSE}) // ends by itself where this procedure does
	if !visible { return }
	pack_editor_status(ctx, editor)
	mu.layout_row(ctx, {240, -1}, -1)
	mu.begin_panel(ctx, "list")
	for p, source in models.packs {
		mu.push_id(ctx, uintptr(source))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {-1})
		if .ACTIVE not_in mu.header(ctx, p.name, {.EXPANDED}) { continue }
		entry_list(ctx, p, source, .Model,    "Models",    inspector)
		entry_list(ctx, p, source, .Material, "Materials", inspector)
		entry_list(ctx, p, source, .Texture,  "Textures",  inspector)
		mu.layout_row(ctx, {-1})
		if .SUBMIT in mu.button(ctx, "Add a model...") { pack_editor_start_adding(editor, p.name) }
	}
	mu.layout_row(ctx, {-1})
	if .SUBMIT in mu.button(ctx, "Add a model to a new pack...") { pack_editor_start_adding(editor, "") }
	mu.end_panel(ctx)

	mu.begin_panel(ctx, "details")
	defer mu.end_panel(ctx)
	mu.layout_row(ctx, {-1})
	if inspector.id != 0 { editor.adding = false } // somebody chose something from the list
	if editor.adding {
		pack_editor_add_form(ui, editor, forests)
		return
	}
	if inspector.source >= len(models.packs) {
		mu.text(ctx, "There are no packs in data/packs. Make one by adding a model.")
		return
	}
	p := &models.packs[inspector.source]
	index, found := p.by_id[inspector.id]
	if !found {
		mu.text(ctx, "Choose something from the list, to see it here.")
		return
	}
	entry := p.entries[index]
	mu.label(ctx, pack.text(p.pack, entry.name))
	switch entry.kind {
	case .Model:    model_details(ui, sim, ground, models, inspector)
	case .Material: material_details(ui, models, p, inspector)
	case .Texture:  texture_details(ui, models, p, inspector)
	}
	debug_ui.value(ui, "In the file", "%.1f kB, %.1f kB without compression", f64(entry.stored_size) / 1000, f64(entry.size) / 1000)
	mu.label(ctx, "Made by")
	mu.text(ctx, pack.text(p.pack, entry.notice))
	pack_editor_change_form(ui, editor, forests, p^, entry)
}

@(private="file")
entry_list :: proc(ctx: ^mu.Context, p: Loaded_Pack, source: int, kind: pack.Kind, title: string, inspector: ^Inspector) {
	count := 0
	for e in p.entries { if e.kind == kind { count += 1 } }
	if count == 0 { return }
	mu.layout_row(ctx, {-1})
	if .ACTIVE in mu.begin_treenode(ctx, fmt.tprintf("%s: %d", title, count), {.EXPANDED} if kind != .Texture else {}) {
		mu.layout_row(ctx, {-1})
		for e in p.entries { if e.kind == kind { entry_button(ctx, p, source, e.id, inspector) } }
		mu.end_treenode(ctx)
	}
}

// A click shows that thing.
@(private="file")
entry_button :: proc(ctx: ^mu.Context, p: Loaded_Pack, source: int, id: u32, inspector: ^Inspector) {
	mu.push_id(ctx, uintptr(id))
	defer mu.pop_id(ctx)
	chosen := inspector.source == source && inspector.id == id
	color  := ctx.style.colors[.BUTTON]
	if chosen { ctx.style.colors[.BUTTON] = ctx.style.colors[.BUTTON_FOCUS] }
	name := "(missing)"
	if index, found := p.by_id[id]; found { name = pack.text(p.pack, p.entries[index].name) }
	if .SUBMIT in mu.button(ctx, name, opt = {}) { inspector.source, inspector.id = source, id }
	ctx.style.colors[.BUTTON] = color
}

// Says why there is nothing to see, if there isn't.
@(private="file")
loaded_or_label :: proc(ctx: ^mu.Context, state: Load_State) -> (ready: bool) {
	if state != .Ready { mu.label(ctx, "It's broken: the log says why" if state == .Failed else "Loading...") }
	return state == .Ready
}

@(private="file")
model_details :: proc(ui: ^debug_ui.State, sim: ^Simulation, ground: ^Ground, models: ^Models, inspector: ^Inspector) {
	// `count` of them next to each other in front of the plane, starting with the model `first`.
	place :: proc(models: ^Models, sim: ^Simulation, ground: ^Ground, first, count: int) {
		AWAY    :: 35.0 // m
		SPACING :: 13.0
		nose    := flight.nose(sim.current)
		right   := flight.to_world(sim.current, {1, 0, 0})
		clear(&models.placed)
		for i in 0..<count {
			position := sim.current.position + nose * AWAY + right * SPACING * (f64(i) - f64(count - 1) / 2)
			at := earth.location(position)
			at.height = ground_height(ground, position)
			append(&models.placed, Placed_Model{model = first + i, position = earth.position(at)})
		}
	}

	ctx   := &ui.ctx
	index, found := models_find(models, models.packs[inspector.source].name, inspector.id)
	if !found || !loaded_or_label(ctx, model_use(models, index)) { return }
	model := models.list[index]
	debug_ui.value(ui, "Size", "%.1f x %.1f x %.1f m", model.size.x, model.size.y, model.size.z)
	for v, i in model.versions {
		count := 0
		for part in model.parts[v.first_part:][:v.part_count] { count += int(part.index_count) / 3 }
		debug_ui.value(ui, fmt.tprintf("Version %d", i), "%d triangles", count)
	}

	mu.label(ctx, "Materials")
	p := models.packs[model.source]
	for part, i in model.parts[model.versions[0].first_part:][:model.versions[0].part_count] {
		mu.push_id(ctx, uintptr(i))
		entry_button(ctx, p, model.source, part.material, inspector)
		mu.pop_id(ctx)
	}

	mu.label(ctx, "In front of the plane")
	mu.layout_row(ctx, {110, 110, -1})
	if .SUBMIT in mu.button(ctx, "This one")   { place(models, sim, ground, index, 1) }
	if .SUBMIT in mu.button(ctx, "All of it") {
		first, count := -1, 0
		for m, i in models.list {
			if m.source != inspector.source { continue }
			if first < 0 { first = i }
			count += 1
		}
		place(models, sim, ground, first, count)
	}
	if .SUBMIT in mu.button(ctx, "None")       { clear(&models.placed) }
	debug_ui.slider(ui, "Version", &inspector.version, 0, 2, "%.0f")
}

@(private="file")
material_details :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, inspector: ^Inspector) {
	ctx := &ui.ctx
	material, err := pack.read_material(p.pack, inspector.id)
	if err != nil {
		mu.label(ctx, fmt.tprintf("It's broken: %v", err))
		return
	}
	mu.layout_row(ctx, {180, 180}, 180)
	texture_image(ui, models, p, material.color, material.cut > 0)
	if material.normal != 0 { texture_image(ui, models, p, material.normal, false) }
	mu.layout_row(ctx, {-1})
	entry_button(ctx, p^, inspector.source, material.color, inspector)
	if material.normal != 0 { entry_button(ctx, p^, inspector.source, material.normal, inspector) }
	debug_ui.value(ui, "Average color", "%.2f, %.2f, %.2f", material.average.r, material.average.g, material.average.b)
	if material.cut > 0 { debug_ui.value(ui, "Holes", "where alpha is less than %.2f", material.cut) }
	if material.repeats > 0 {
		debug_ui.value(ui, "For the ground", "%.1f m, up to %.0f m from far away", UNIT_SIZE / material.repeats, UNIT_SIZE / material.repeats * power_of_4(material.largest))
	}
	power_of_4 :: proc(n: f32) -> f32 { return f32(uint(1) << uint(2 * n)) }
}

@(private="file") UNIT_SIZE :: 19.09 // m, see `repeats` in pack.odin

@(private="file")
texture_details :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, inspector: ^Inspector) {
	ctx := &ui.ctx
	mu.layout_row(ctx, {-1}, 360)
	texture_image(ui, models, p, inspector.id, false)
	mu.layout_row(ctx, {-1})
	if t := models.textures[p.textures[inspector.id]]; t.state == .Ready {
		debug_ui.value(ui, "Size", "%d x %d pixels, %d mipmaps", t.content.width, t.content.height, t.content.mipmaps)
		debug_ui.value(ui, "Format", "%v", t.content.format)
	}
	mu.label(ctx, "Used by")
	for e in p.entries {
		if e.kind != .Material { continue }
		material, err := pack.read_material(p.pack, e.id)
		if err == nil && (material.color == inspector.id || material.normal == inspector.id) { entry_button(ctx, p^, inspector.source, e.id, inspector) }
	}
}

@(private="file")
texture_image :: proc(ui: ^debug_ui.State, models: ^Models, p: ^Loaded_Pack, id: u32, transparent: bool) {
	index, found := p.textures[id]
	if !loaded_or_label(&ui.ctx, texture_use(models, index) if found else .Failed) { return }
	t := models.textures[index]
	debug_ui.image(ui, t.index, {int(t.content.width), int(t.content.height)}, transparent)
}
