package main

import "config"
import "gfx"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "term"

// a config from scratch: defaults, then the file, then -o and runtime overrides
config_build :: proc(app: ^App, errors: ^[dynamic]string) -> (c: config.Config) {
	config.config_defaults(&c)
	config.config_load(&c, app.cfg_file, errors)
	for o in app.overrides {
		eq := strings.index_byte(o, '=')
		if eq < 0 {
			append(errors, fmt.tprintf("invalid option %q", o))
		} else if msg := config.config_set(&c, strings.trim_space(o[:eq]), strings.trim_space(o[eq + 1:])); msg != "" {
			append(errors, msg)
		}
	}
	return
}

// changes when the main file or anything it pulled in is rewritten
config_signature :: proc(app: ^App) -> u64 {
	sig: u64
	mix :: proc(sig: ^u64, path: string) {
		fi, err := os.stat(path, context.temp_allocator)
		if err != nil || fi.type != .Regular do return
		stamp := [2]i64{time.to_unix_nanoseconds(fi.modification_time), fi.size}
		sig^ = sig^ * 31 + u64(stamp[0]) ~ u64(stamp[1])
	}
	mix(&sig, app.cfg_file)
	for f in app.cfg.sources do mix(&sig, f)
	return sig
}

set_toast :: proc(app: ^App, text: string, seconds := 3.0) {
	clear(&app.toast)
	append(&app.toast, text)
	app.toast_until = time.tick_add(time.tick_now(), time.Duration(seconds * f64(time.Second)))
	app.dirty = true
}

draw_toast :: proc(app: ^App, w: int) {
	if len(app.toast) == 0 do return
	r := &app.r
	f := &app.f
	text := string(app.toast[:])
	u := ui(app)
	tw := min(gfx.text_width(f, text) + 32, w - 16)
	x := f32((w - tw) / 2)
	y := f32(bar_height(app) + 12)
	th := f32(f.cell_h + 12)
	gfx.push_rect(r, x, y, f32(tw), th, gfx.pack(u.head, 1))
	box(r, x, y, f32(tw), th, gfx.pack(u.blue, 1))
	gfx.flush_rects(r, .Solid)
	gfx.draw_text(r, f, x + 16, y + 6, text, gfx.pack(u.fg, 1), x + f32(tw) - 16)
	gfx.flush_glyphs(r, f)
}

// drops the directories from "/long/path/file:3: message" so the message fits a toast
short_path :: proc(msg: string) -> string {
	end := strings.index(msg, ": ")
	if !strings.has_prefix(msg, "/") || end < 0 do return msg
	return msg[strings.last_index_byte(msg[:end], '/') + 1:]
}

// loads the config again and applies what can change while running
config_reload :: proc(app: ^App) {
	errors := make([dynamic]string, context.temp_allocator)
	next := config_build(app, &errors)
	old := app.cfg
	app.cfg = next
	defer config.config_destroy(&old)
	app.cfg_sig = config_signature(app)

	theme := theme_of(&app.cfg)
	for p in all_panes(app) do term.update_theme(p.vt, theme)

	f := &app.f
	f.line_height, f.letter_spacing = app.cfg.line_height, app.cfg.letter_spacing
	if app.cfg.font != old.font || app.cfg.font_weight != old.font_weight {
		if !gfx.fonts_replace(f, app.cfg.font, f.size, app.scale, app.cfg.font_weight) do append(&errors, fmt.tprintf("cannot load font %q", app.cfg.font))
	}
	// the family string lived in the old config
	f.family = app.cfg.font
	size := f.size
	// a size set with the keyboard survives unless the file's size changed
	if app.cfg.font_size != old.font_size do size = app.cfg.font_size
	if size != f.size || app.cfg.line_height != old.line_height || app.cfg.letter_spacing != old.letter_spacing do gfx.fonts_set_size(f, size, app.scale)

	app.r.opacity = app.cfg.opacity
	app.r.bold_bright = app.cfg.bold_bright
	app.images.limit = app.cfg.image_memory
	if app.cfg.shell != old.shell {
		delete(app.shell)
		app.shell = strings.clone(app.cfg.shell) if app.cfg.shell != "" else default_shell()
	}
	for p in all_panes(app) do p.vt.all_dirty = true
	layout(app)
	if len(errors) > 0 {
		set_toast(app, fmt.tprintf("config: %d problem%s: %s", len(errors), "" if len(errors) == 1 else "s", short_path(errors[0])), 8)
	} else {
		set_toast(app, "config reloaded")
	}
}

// called about once a second: picks up edits and retires the toast
config_tick :: proc(app: ^App) {
	if sig := config_signature(app); sig != app.cfg_sig do config_reload(app)
	if len(app.toast) > 0 && time.tick_diff(app.toast_until, time.tick_now()) > 0 {
		clear(&app.toast)
		app.dirty = true
	}
}

