package truenorth

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:thread"
import "core:time"
import "folders"
import "forge:debug_ui"
import "pack"
import mu "vendor:microui"

/*
Modifies the packs in data/packs from the F7 panel: imports and removes models, and edits names and tags.

Packs are immutable while open. A worker thread writes a new file next to the original, as imports are slow. The main thread then swaps both files
and reloads all packs.
*/
Pack_Editor :: struct {
	using inspector: Inspector,
	edit:            ^Pack_Edit, // the most recent one, or nil
	developing:      bool, // changes are also written to a checkout of the essentials repository

	// State of the import form.
	adding:          bool,
	pack:            [64]u8, // target file name, or the name entered for a new pack
	pack_size:       int,
	new_pack:        bool,
	name, author:    Text_Field,
	scale:           f64,
	foliage:         bool,
	folder:          Text_Field, // current directory of the file browser
	file:            Text_Field, // selected file
	files:           []os.File_Info, // entries of `folder`

	// State of the entry editor.
	changing:        u32, // ID of the entry being edited, 0 for none
	changing_pack:   int,
	tags:            Text_Field, // used by both forms
	tag_on:          bool, // state of the current checkbox. microui derives widget IDs from this address, so it must be stable.
	sure:            bool, // removal confirmation is pending
}

Text_Field :: struct {
	bytes: [512]u8,
	size:  int,
}

// Input and output of the worker thread. It may outlive the game, so it owns all of its memory.
Pack_Edit :: struct {
	thread:       ^thread.Thread,
	started:      time.Tick,
	finished:     bool, // the main thread has processed the result
	what:         string, // display text

	pack:         string, // file name
	path:         string,
	source:       string, // path of the same pack in the assets repository, or ""
	is_new:       bool,
	change:       union { Add_Model, Change_Entry, Remove_Entry },

	problem:      string, // "" on success
	id:           u32, // entry to select afterwards
}

Add_Model    :: struct { file, tags: string, options: pack.Import_Options }
Change_Entry :: struct { id: u32, name, tags: string }
Remove_Entry :: struct { id: u32 }

@(private="file") NEW_FILE :: ".new" // suffix for the staged file

pack_editor_create :: proc() -> ^Pack_Editor {
	editor := new(Pack_Editor)
	editor.scale = 1
	folder, developing := folders.essentials()
	editor.developing = developing
	if developing { folder = fmt.tprintf("%s/models", folder) }
	if !developing || !os.is_directory(folder) { folder, _ = os.user_home_dir(context.temp_allocator) }
	if full, err := filepath.abs(folder, context.temp_allocator); err == nil { folder = full }
	field_set(&editor.folder, folder)
	return editor
}

pack_editor_destroy :: proc(editor: ^Pack_Editor) {
	// The original pack is untouched in this case.
	if editor.edit != nil && !editor.edit.finished { log.warnf("Aborted by shutdown: %s", editor.edit.what) }
	os.file_info_slice_delete(editor.files, context.allocator)
	free(editor)
}

field_set :: proc(field: ^Text_Field, text: string) { field.size = copy(field.bytes[:], text) }

field_text :: proc(field: ^Text_Field) -> string { return strings.trim_space(string(field.bytes[:field.size])) }

pack_editor_busy :: proc(editor: ^Pack_Editor) -> bool { return editor.edit != nil && !editor.edit.finished }

// Call before any use of models in this frame.
pack_editor_update :: proc(editor: ^Pack_Editor, models: ^Models, scene: ^Scene) {
	if !pack_editor_busy(editor) || !thread.is_done(editor.edit.thread) { return }
	edit := editor.edit
	edit.finished = true
	{
		context.allocator = runtime.heap_allocator()
		thread.destroy(edit.thread)
	}
	if edit.problem == "" {
		if err := models_replace_pack(models, fmt.tprintf("%s%s", edit.path, NEW_FILE), edit.path); err != nil {
			edit.problem = fmt.aprintf("cannot replace %s: %v", edit.path, err, allocator = runtime.heap_allocator())
		}
		materials_find(&scene.materials, models)
		forests_find(&scene.forests, models)
		editor.changing, editor.sure = 0, false
	}
	if edit.problem != "" {
		log.errorf("%s: %s", edit.what, edit.problem)
		return
	}
	log.infof("%s: completed in %.1f s", edit.what, time.duration_seconds(time.tick_since(edit.started)))
	editor.adding = false
	editor.id     = edit.id
	for p, i in models.packs { if p.name == edit.pack { editor.source = i } }
}

@(private="file")
edit_start :: proc(editor: ^Pack_Editor, file: string, is_new: bool, what: string, change: $T) {
	data, found := folders.data_new()
	if !found || pack_editor_busy(editor) { return }
	os.make_directory_all(fmt.tprintf("%s/packs", data)) // a failure is reported when the pack is written
	context.allocator = runtime.heap_allocator() // outlives the main thread's allocators
	if old := editor.edit; old != nil {
		for text in ([]string{old.what, old.pack, old.path, old.source, old.problem}) { delete(text) }
		switch c in old.change {
		case Add_Model:
			delete(c.file)
			delete(c.tags)
			delete(c.options.name)
			delete(c.options.author)
		case Change_Entry:
			delete(c.name)
			delete(c.tags)
		case Remove_Entry:
		}
		free(old)
	}
	edit := new(Pack_Edit)
	editor.edit  = edit
	edit.started = time.tick_now()
	edit.what    = strings.clone(what)
	edit.pack    = strings.clone(file)
	edit.path    = fmt.aprintf("%s/packs/%s", data, file)
	edit.is_new  = is_new
	if essentials, developing := folders.essentials(); developing {
		source := fmt.tprintf("%s/packs/%s", essentials, file)
		if is_new || os.exists(source) { edit.source = strings.clone(source) }
	}
	change := change
	when T == Add_Model {
		change.file           = strings.clone(change.file)
		change.tags           = strings.clone(change.tags)
		change.options.name   = strings.clone(change.options.name)
		change.options.author = strings.clone(change.options.author)
	} else when T == Change_Entry {
		change.name = strings.clone(change.name)
		change.tags = strings.clone(change.tags)
	}
	edit.change = change
	edit.thread = thread.create_and_start_with_poly_data(edit, edit_run, runtime.default_context())
}

// Runs on the worker thread.
@(private="file")
edit_run :: proc(edit: ^Pack_Edit) {
	if problem, failed := edit_do(edit).?; failed { edit.problem = strings.clone(problem) }
}

@(private="file")
edit_do :: proc(edit: ^Pack_Edit) -> pack.Problem {
	old: pack.Pack
	defer if !edit.is_new { pack.close(&old) }
	b := pack.builder_create()
	defer pack.builder_destroy(&b)
	if edit.is_new {
		if os.exists(edit.path) || (edit.source != "" && os.exists(edit.source)) { return "a pack with this name already exists" }
	} else {
		err: pack.Error
		old, err = pack.open(edit.path)
		if err == nil { err = pack.builder_add_pack(&b, old) }
		if err != nil { return fmt.tprintf("cannot read %s: %v", edit.path, err) }
		// Both copies will be replaced.
		if edit.source != "" && !same_content(edit.path, edit.source) {
			return fmt.tprintf("%s and %s are different versions of this pack. Synchronize them first", edit.source, edit.path)
		}
	}

	switch change in edit.change {
	case Add_Model:
		last := b.last_id
		pack.add_gltf(&b, change.file, change.tags, change.options) or_return
		for e in b.entries {
			if e.entry.id > last && e.entry.kind == .Model { edit.id = e.entry.id; break }
		}
	case Change_Entry:
		pack.builder_change(&b, change.id, change.name, change.tags) or_return
		edit.id = change.id
	case Remove_Entry:
		pack.builder_remove(&b, old, change.id) or_return
	}

	path := fmt.tprintf("%s%s", edit.path, NEW_FILE)
	if err := pack.builder_write(&b, path); err != nil { return fmt.tprintf("cannot write %s: %v", path, err) }
	if edit.source != "" {
		if err := pack.builder_write(&b, edit.source); err != nil {
			os.remove(path)
			return fmt.tprintf("cannot write %s: %v", edit.source, err)
		}
	}
	return nil
}

@(private="file")
same_content :: proc(a, b: string) -> bool {
	first, first_err := os.read_entire_file(a, context.allocator)
	defer delete(first)
	second, second_err := os.read_entire_file(b, context.allocator)
	defer delete(second)
	return first_err == nil && second_err == nil && string(first) == string(second)
}

// Panel UI.

// Status line of the current or last edit.
pack_editor_status :: proc(ctx: ^mu.Context, editor: ^Pack_Editor) {
	edit := editor.edit
	if edit == nil { return }
	mu.layout_row(ctx, {-1})
	if !edit.finished {
		mu.label(ctx, fmt.tprintf("%s... %.0f s", edit.what, time.duration_seconds(time.tick_since(edit.started))))
	} else if edit.problem != "" {
		mu.text(ctx, fmt.tprintf("%s failed: %s", edit.what, edit.problem))
	} else {
		mu.label(ctx, fmt.tprintf("%s: completed", edit.what))
	}
}

// `pack` is the file name, or "" for a new one.
pack_editor_start_adding :: proc(editor: ^Pack_Editor, pack: string) {
	editor.adding    = true
	editor.id        = 0
	editor.changing  = 0
	editor.new_pack  = pack == ""
	editor.pack_size = copy(editor.pack[:], pack)
	editor.scale     = 1
	for field in ([]^Text_Field{&editor.name, &editor.tags, &editor.author, &editor.file}) { field.size = 0 }
	folder_read(editor)
}

@(private="file")
folder_read :: proc(editor: ^Pack_Editor) {
	os.file_info_slice_delete(editor.files, context.allocator)
	editor.files, _ = os.read_all_directory_by_path(field_text(&editor.folder), context.allocator)
	for &file in editor.files { if file.type == .Symlink && os.is_directory(file.fullpath) { file.type = .Directory } }
	slice.sort_by(editor.files, proc(a, b: os.File_Info) -> bool {
		if (a.type == .Directory) != (b.type == .Directory) { return a.type == .Directory }
		return a.name < b.name
	})
}

@(private="file")
is_gltf :: proc(name: string) -> bool {
	extension := strings.to_lower(filepath.ext(name), context.temp_allocator)
	return extension == ".gltf" || extension == ".glb"
}

text_row :: proc(ui: ^debug_ui.State, name: string, bytes: []u8, size: ^int) -> mu.Result_Set {
	mu.layout_row(&ui.ctx, {debug_ui.NAME_WIDTH, -1})
	mu.label(&ui.ctx, name)
	result := mu.textbox(&ui.ctx, bytes, size)
	mu.layout_row(&ui.ctx, {-1})
	return result
}

// Tags are free-form, but plant tags must match those in data/earth/plants.txt, so known tags are offered as checkboxes.
@(private="file")
tags_rows :: proc(ui: ^debug_ui.State, editor: ^Pack_Editor, forests: ^Forest_Renderer) {
	ctx := &ui.ctx
	text_row(ui, "Tags", editor.tags.bytes[:], &editor.tags.size)
	known := make([dynamic]string, context.temp_allocator)
	for layer in LAYERS { append(&known, layer.tag) }
	append(&known, "rock")
	for area in forests.areas {
		tags := area.tags
		for tag in strings.fields_iterator(&tags) { if !slice.contains(known[:], tag) { append(&known, tag) } }
	}
	for tag, i in known {
		if i % 3 == 0 { mu.layout_row(ctx, {115, 115, 115}) }
		current := strings.fields(field_text(&editor.tags), context.temp_allocator)
		at, has := slice.linear_search(current, tag)
		mu.push_id(ctx, tag)
		editor.tag_on = has
		changed := .CHANGE in mu.checkbox(ctx, tag, &editor.tag_on)
		mu.pop_id(ctx)
		if !changed { continue }
		list := slice.clone_to_dynamic(current, context.temp_allocator)
		if has { ordered_remove(&list, at) } else { append(&list, tag) }
		field_set(&editor.tags, strings.join(list[:], " ", context.temp_allocator))
	}
	mu.layout_row(ctx, {-1})
	for layer, size in forests.layers {
		if len(layer.kinds) == MAX_KINDS { mu.text(ctx, fmt.tprintf("Limit of %d models with the tag %q reached.", MAX_KINDS, LAYERS[size].tag)) }
	}
}

// Modifying default.pack is allowed, but the changes are lost on update.
@(private="file")
default_pack_warning :: proc(ctx: ^mu.Context, editor: ^Pack_Editor, pack: string) {
	if editor.developing || pack != "default.pack" { return }
	color := ctx.style.colors[.TEXT]
	ctx.style.colors[.TEXT] = {255, 190, 80, 255}
	mu.text(ctx, "default.pack is overwritten by updates. Use a separate pack for custom models.")
	ctx.style.colors[.TEXT] = color
}

pack_editor_add_form :: proc(ui: ^debug_ui.State, editor: ^Pack_Editor, forests: ^Forest_Renderer) {
	ctx := &ui.ctx
	if editor.new_pack {
		text_row(ui, "Pack name", editor.pack[:32], &editor.pack_size)
	} else {
		debug_ui.value(ui, "Pack", "%s", string(editor.pack[:editor.pack_size]))
		default_pack_warning(ctx, editor, string(editor.pack[:editor.pack_size]))
	}

	mu.label(ctx, "glTF file (.gltf or .glb)")
	if .SUBMIT in text_row(ui, "Directory", editor.folder.bytes[:], &editor.folder.size) { folder_read(editor) }
	mu.layout_row(ctx, {-1}, 190)
	mu.begin_panel(ctx, "files")
	mu.layout_row(ctx, {-1})
	go_to := ""
	if .SUBMIT in mu.button(ctx, "..", opt = {}) { go_to = filepath.dir(field_text(&editor.folder)) }
	for file in editor.files {
		if file.name[0] == '.' || (file.type != .Directory && !is_gltf(file.name)) { continue }
		mu.push_id(ctx, file.name)
		defer mu.pop_id(ctx)
		if file.type == .Directory {
			if .SUBMIT in mu.button(ctx, fmt.tprintf("%s/", file.name), opt = {}) { go_to = file.fullpath }
			continue
		}
		color := ctx.style.colors[.BUTTON]
		if file.fullpath == field_text(&editor.file) { ctx.style.colors[.BUTTON] = ctx.style.colors[.BUTTON_FOCUS] }
		if .SUBMIT in mu.button(ctx, file.name, opt = {}) { field_set(&editor.file, file.fullpath) }
		ctx.style.colors[.BUTTON] = color
	}
	mu.end_panel(ctx)
	if go_to != "" {
		field_set(&editor.folder, go_to)
		folder_read(editor)
	}

	tags_rows(ui, editor, forests)
	mu.text(ctx, "Models tagged \"tree\", \"shrub\" or \"herb\" are placed in the regions that match any of their other tags.")
	text_row(ui, "Name", editor.name.bytes[:], &editor.name.size)
	text_row(ui, "Author, license", editor.author.bytes[:], &editor.author.size)
	mu.text(ctx, "If empty, name and author are read from the file.")
	debug_ui.slider(ui, "Scale", &editor.scale, 0.01, 10, "%.2f")
	mu.layout_row(ctx, {-1})
	mu.checkbox(ctx, "Foliage", &editor.foliage)
	mu.text(ctx, "Foliage: materials with alpha are leaves, with translucency and crown normals. Otherwise, alpha mode MASK is a cutout and BLEND is glass.")

	file := field_text(&editor.file)
	name := strings.trim_space(string(editor.pack[:editor.pack_size]))
	switch {
	case pack_editor_busy(editor):
		mu.label(ctx, "Another operation is in progress")
	case file == "":
		mu.label(ctx, "No file selected")
	case editor.new_pack && !is_simple_name(name):
		mu.label(ctx, "Pack names are limited to a-z, 0-9, - and _")
	case .SUBMIT in mu.button(ctx, fmt.tprintf("Import %s", filepath.base(file)), opt = {}):
		options := pack.IMPORT_NORMAL
		options.name, options.author, options.scale = field_text(&editor.name), field_text(&editor.author), f32(editor.scale)
		options.foliage = editor.foliage
		pack_file := fmt.tprintf("%s.pack", name) if editor.new_pack else name
		edit_start(editor, pack_file, editor.new_pack, fmt.tprintf("Importing %s into %s", filepath.base(file), pack_file),
			Add_Model{file, field_text(&editor.tags), options})
	}
}

is_simple_name :: proc(name: string) -> bool {
	for c in name {
		switch c {
		case 'a'..='z', 'A'..='Z', '0'..='9', '-', '_':
		case: return false
		}
	}
	return name != ""
}

// Edit form, below the entry details. Models have tags for the vegetation zones, and ground materials for their purpose and variant, see materials.odin.
pack_editor_change_form :: proc(ui: ^debug_ui.State, editor: ^Pack_Editor, forests: ^Forest_Renderer, p: Loaded_Pack, entry: pack.Entry) {
	ctx  := &ui.ctx
	name := pack.text(p.pack, entry.name)
	if editor.changing != entry.id || editor.changing_pack != editor.source {
		editor.changing, editor.changing_pack, editor.sure = entry.id, editor.source, false
		field_set(&editor.name, name)
		field_set(&editor.tags, pack.text(p.pack, entry.tags))
	}
	mu.label(ctx, "Edit")
	default_pack_warning(ctx, editor, p.name)
	if entry.kind != .Texture {
		text_row(ui, "Name", editor.name.bytes[:], &editor.name.size)
		if entry.kind == .Model { tags_rows(ui, editor, forests) } else { text_row(ui, "Tags", editor.tags.bytes[:], &editor.tags.size) }
	}
	if pack_editor_busy(editor) {
		mu.label(ctx, "Another operation is in progress")
		return
	}
	mu.layout_row(ctx, {110, 110, 110})
	new_name, new_tags := field_text(&editor.name), field_text(&editor.tags)
	if entry.kind != .Texture && (new_name != name || new_tags != pack.text(p.pack, entry.tags)) {
		if .SUBMIT in mu.button(ctx, "Save") {
			edit_start(editor, p.name, false, fmt.tprintf("Updating %s", name), Change_Entry{entry.id, new_name, new_tags})
		}
	}
	if !editor.sure {
		if .SUBMIT in mu.button(ctx, "Remove...") { editor.sure = true }
	} else {
		if .SUBMIT in mu.button(ctx, "Confirm removal") { edit_start(editor, p.name, false, fmt.tprintf("Removing %s", name), Remove_Entry{entry.id}) }
		if .SUBMIT in mu.button(ctx, "Cancel") { editor.sure = false }
	}
	mu.layout_row(ctx, {-1})
}
