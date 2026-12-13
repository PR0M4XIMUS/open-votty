package main

import "config"
import "gfx"
import "base:runtime"
import "core:fmt"
@(require) import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "term"
import gl "vendor:OpenGL"
import "vendor:glfw"

// space around a pane's text in device pixels
pad :: proc(app: ^App) -> int {return int(f32(app.cfg.padding) * app.scale)}

Pane :: struct {
	vt:     ^term.Term,
	pty:    ^term.Pty,
	gpu:    gfx.Pane_Gpu,
	buf:    [dynamic]u8,
	x, y:   int,
	w, h:   int,
	exited: bool,
	hold:   bool, // stays open after its command exits so the result can be read
	argv:    []string, // the command it was started with, when not a shell
	run:     Run_Stream, // a votty run caller watching this pane
	spawned: time.Time,
	sel:    Selection,
	mouse_btn:  int, // button held for drag reports, -1 none
	mouse_cell: [2]int,
	search:     term.Search,
	searching:  bool,
	query:      [dynamic]u8,
	node:       ^Node,
	sync_since: time.Tick,
	space:      ^Workspace,
	out_tick:   time.Tick, // last output, for shells without prompt marks
	cmd_tick:   time.Tick, // when the running command started
	cmd_time:   time.Time,
	seen:       struct {
		started, finished, notify: u64,
	},
}

Sel_Mode :: enum u8 {
	Char,
	Word,
	Line,
}

Selection :: struct {
	active:   bool,
	dragging: bool,
	mode:     Sel_Mode,
	anchor:   term.Pos,
	a, b:     term.Pos,
}

App :: struct {
	agent_bin:   string, // the claude and codex wrappers, first on every pane's PATH
	project:     string, // the repository or directory votty started in; its nodes come back next time
	ctx:         runtime.Context,
	win:         glfw.WindowHandle,
	r:           gfx.Renderer,
	f:           gfx.Fonts,
	spaces:      [dynamic]^Workspace,
	next_id:     int,
	ov:          Overview,
	edges:       [dynamic]Edge,
	ctl:         Ctl,
	ask_seq:     u64,
	cfg_file:    string,
	overrides:   [dynamic]string, // -o and votty ctl config set, applied after the file
	cfg_sig:     u64,
	toast:       [dynamic]u8,
	toast_until: time.Tick,
	spawn_env:   []string, // extra environment for the next pane, set around a spawn
	watch_at:    time.Tick,
	board:       [dynamic]Board_Entry,
	plan:        [dynamic]Plan_Item,
	goals:       [dynamic]Goal,
	triggers:    [dynamic]Trigger,
	recap_log:   [dynamic]Recap_Event,
	recap:       [dynamic]Recap_Row, // the card shown when the user comes back
	present_at:  time.Tick,
	away_from:   time.Tick, // when the window lost focus
	rec:         Recorder,
	flows:       [dynamic]Flow,
	flow_seq:    int,
	flow_max:    int, // agents and commands all flows may run at once; 0 is no limit
	headless:    bool,
	trigger_seq: int,
	tasks:       [dynamic]Task,
	task_seq:    int,
	rules:       [dynamic]Rule,
	rule_seq:    int,
	rule_queue:  [dynamic]Rule_Fire,
	space:       int,
	drag:        ^Pane, // pane receiving a mouse drag
	drag_split:  ^Node, // split whose divider is being dragged
	cursors:     [4]glfw.CursorHandle, // arrow, horizontal, vertical resize, hand
	hover:       struct {
		pane: ^Pane,
		a, b: term.Pos,
		url:  string,
	},
	cursor_kind: int,
	tab_hits:    [dynamic]Tab_Hit,
	dot_hits:    [dynamic]Tab_Hit, // node dots in the tab bar; tab is the node index
	fx:          Fx,
	pal:         Palette,
	shot:        string, // a screenshot to take this frame
	shot_err:    string,
	dirty:       bool,
	scale:       f32,
	mods:        term.Mods,
	skip_char:   bool,
	blink_on:    bool,
	last_input:  time.Tick,
	shell:       string,
	frame_time:  time.Duration,
	last_frame:  time.Tick,
	command:     []string,
	cfg:         config.Config,
	images:      term.Image_Budget,
	focused:     bool,
	clicks:      int,
	click_time:  f64,
	click_pos:   term.Pos,
	scroll_acc:  f64,
	mouse_x:     f64,
	anim_wait:   int, // ms until an animation frame is due, -1 none
	mouse_y:     f64,
}

theme_of :: proc(c: ^config.Config) -> (th: term.Theme) {
	term.default_palette(&th.palette)
	for i in 0 ..< 16 do if c.palette_set[i] do th.palette[i] = c.palette[i]
	th.fg = c.fg
	th.bg = c.bg
	th.cursor_color = c.cursor_color
	th.shape = c.cursor_shape
	th.blink = c.cursor_blink
	return
}

notify_main :: proc(data: rawptr) {
	glfw.PostEmptyEvent()
}

default_shell :: proc() -> string {
	if s := os.get_env("SHELL", context.temp_allocator); s != "" do return strings.clone(s)
	if pw := posix.getpwuid(posix.getuid()); pw != nil && pw.pw_shell != nil {
		return strings.clone(string(pw.pw_shell))
	}
	return strings.clone("/bin/sh")
}

pane_open :: proc(app: ^App, cols, rows: int, cwd: string = "", command: []string = nil) -> ^Pane {
	p := new(Pane)
	p.vt = term.make_term(cols, rows, app.cfg.scrollback, &app.images)
	term.set_cell_size(p.vt, app.f.cell_w, app.f.cell_h)
	term.set_theme(p.vt, theme_of(&app.cfg))
	env := make([dynamic]string, context.temp_allocator)
	// the first entry for a name wins, so the user's env. settings go in front
	append(&env, ..app.cfg.env[:])
	if app.agent_bin != "" {
		append(&env, fmt.tprintf("PATH=%s:%s", app.agent_bin, os.get_env("PATH", context.temp_allocator)))
		append(&env, fmt.tprintf("VOTTY_BIN=%s", app.agent_bin))
	}
	append(&env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=votty")
	if app.ctl.path != "" do append(&env, strings.concatenate({"VOTTY_SOCKET=", app.ctl.path}, context.temp_allocator))
	if ws := cur_space(app); ws != nil do append(&env, fmt.tprintf("VOTTY_NODE=%d", ws.id))
	// a caller's environment for votty run comes after ours, so the defaults above win
	append(&env, ..app.spawn_env)
	if ws := cur_space(app); ws != nil && ws.agent do append(&env, ..agent_env(app))
	ws := term.Winsize{u16(rows), u16(cols), u16(cols * app.f.cell_w), u16(rows * app.f.cell_h)}
	argv := command
	if len(argv) == 0 do argv = app.command
	if len(argv) == 0 {
		argv = []string{app.shell}
		if app.cfg.integration do argv = shell_integration(argv, &env)
	}
	pty, ok := term.pty_spawn(argv, env[:], ws, notify_main, nil, cwd)
	if !ok {
		fmt.eprintln("votty: cannot spawn", app.shell)
		term.destroy_term(p.vt)
		free(p)
		return nil
	}
	p.pty = pty
	p.mouse_btn = -1
	p.hold = len(command) > 0
	p.spawned = time.now()
	if p.hold {
		p.argv = make([]string, len(command))
		for a, i in command do p.argv[i] = strings.clone(a)
	}
	return p
}

pane_close :: proc(app: ^App, p: ^Pane) {
	for img in p.vt.gfx.images do append(&p.vt.gfx.dropped, img.serial)
	gfx.release_textures(&app.r, &p.vt.gfx)
	term.pty_close(p.pty)
	term.destroy_term(p.vt)
	run_detach(p)
	gfx.pane_gpu_free(&p.gpu)
	for a in p.argv do delete(a)
	delete(p.argv)
	term.search_free(&p.search)
	delete(p.query)
	delete(p.buf)
	free(p)
}

pane_layout :: proc(app: ^App, p: ^Pane, x, y, w, h: int) {
	p.x, p.y, p.w, p.h = x, y, w, h
	cols := max((w - 2 * pad(app)) / app.f.cell_w, 1)
	rows := max((h - 2 * pad(app)) / app.f.cell_h, 1)
	term.set_cell_size(p.vt, app.f.cell_w, app.f.cell_h)
	if cols != p.vt.cols || rows != p.vt.rows {
		// reflow renumbers lines, so positions into them go stale
		if cols != p.vt.cols {
			p.sel.active = false
			p.search.found = false
			if p.searching do restart_search(p)
		}
		term.resize_term(p.vt, cols, rows)
		term.pty_resize(p.pty, {u16(rows), u16(cols), u16(cols * app.f.cell_w), u16(rows * app.f.cell_h)})
	}
}


pane_input :: proc(app: ^App, p: ^Pane, data: []u8) {
	if len(data) == 0 do return
	term.pty_write(p.pty, data)
	p.sel.active = false
	if p.vt.view != 0 {
		p.vt.view = 0
		p.vt.all_dirty = true
	}
	app.last_input = time.tick_now()
	app.blink_on = true
	app.dirty = true
}

// drains pty output into the terminal; returns false once the child is gone
pane_pump :: proc(app: ^App, p: ^Pane) -> bool {
	eof := term.pty_take(p.pty, &p.buf)
	if len(p.buf) > 0 {
		term.feed(p.vt, p.buf[:])
		p.out_tick = time.tick_now()
		if p.space != nil do activity_add(p.space, len(p.buf))
		app.dirty = true
		run_forward(p, p.buf[:])
	}
	pane_events(app, p)
	if p.vt.gfx.changed {
		p.vt.gfx.changed = false
		app.dirty = true
	}
	t := p.vt
	if len(t.out) > 0 {
		term.pty_write(p.pty, t.out[:])
		clear(&t.out)
	}
	term.pty_flush(p.pty)
	if t.title_dirty {
		t.title_dirty = false
		if p == focused(app) do update_title(app)
		app.dirty = true
	}
	if t.bell {
		t.bell = false
		if !app.focused do glfw.RequestWindowAttention(app.win)
	}
	// hold frames while an app batches an update, with a timeout
	if .Sync_Output in t.modes {
		if p.sync_since == {} do p.sync_since = time.tick_now()
	} else {
		p.sync_since = {}
	}
	if t.clip_dirty {
		t.clip_dirty = false
		glfw.SetClipboardString(app.win, strings.clone_to_cstring(string(t.clipboard[:]), context.temp_allocator))
	}
	if eof && term.pty_reap(p.pty) do return false
	return !eof
}

// a node whose last pane exits finishes with that process's status
pane_exited :: proc(app: ^App, p: ^Pane) {
	ws := p.space
	if ws == nil do return
	for _ in 0 ..< 25 {
		if term.pty_reap(p.pty) do break
		time.sleep(2 * time.Millisecond)
	}
	code := term.exit_code(p.pty) if p.pty.reaped else -1
	if p.hold do record_command(ws, strings.join(p.argv, " ", context.temp_allocator), p.spawned, time.since(p.spawned), code)
	ws.exit_code = code
	ws.has_exit = true
	ws.finished += 1
	run_finish(p, code)
	emit_event(app, "exited", ws)
	run_after_edges(app, ws, code)
	ctl_resolve(app)
}

// set from signal handlers; the main loop shuts down cleanly when it sees it
quit_requested: b32

on_quit_signal :: proc "c" (sig: posix.Signal) {
	quit_requested = true
	glfw.PostEmptyEvent()
}

// turns shell marks, bells and notifications into node state
pane_events :: proc(app: ^App, p: ^Pane) {
	t := p.vt
	ws := p.space
	if ws == nil do return
	unseen := !app.focused || ws != cur_space(app) || app.ov.open
	sh := &t.shell
	if sh.started != p.seen.started {
		p.seen.started = sh.started
		p.cmd_tick = time.tick_now()
		p.cmd_time = time.now()
		ws.has_exit = false
		app.dirty = true
		emit_event(app, "started", ws)
	}
	if sh.finished != p.seen.finished {
		p.seen.finished = sh.finished
		ws.exit_code = sh.exit_code
		ws.has_exit = true
		ws.finished += 1
		ws.agent_at = .None
		ws.duration = time.tick_since(p.cmd_tick) if p.cmd_tick != {} else 0
		record_command(ws, string(sh.command[:]), p.cmd_time, ws.duration, sh.exit_code)
		watch_repeat(app, ws)
		app.dirty = true
		emit_event(app, "finished", ws)
		run_after_edges(app, ws, sh.exit_code)
	}
	if t.notify_seq != p.seen.notify {
		p.seen.notify = t.notify_seq
		clear(&ws.note)
		append(&ws.note, ..t.notify[:])
		if unseen do ws.attention = true
		app.dirty = true
		emit_event(app, "notify", ws, string(t.notify[:]))
	}
	if t.bell && unseen {
		if !ws.attention do emit_event(app, "attention", ws, "bell")
		ws.attention = true
		app.dirty = true
	}
}

draw_pane :: proc(app: ^App, p: ^Pane, focused: bool) {
	r := &app.r
	f := &app.f
	t := p.vt
	gfx.sync_pane(r, &p.gpu, f, t)
	ox, oy := p.x + pad(app), p.y + pad(app)
	gfx.clip(r, p.x, p.y, p.w, p.h)
	gfx.push_rect(r, f32(p.x), f32(p.y), f32(p.w), f32(p.h), gfx.pack(t.bg, r.opacity))
	gfx.flush_rects(r, .Solid, replace = true)
	gfx.draw_grid(r, &p.gpu, f, ox, oy, 0)
	gfx.draw_images(r, f, t, ox, oy, true)
	draw_selection(app, p, ox, oy)
	if p.searching do draw_matches(app, p, ox, oy)
	gfx.draw_grid(r, &p.gpu, f, ox, oy, 1)
	gfx.draw_images(r, f, t, ox, oy, false)
	if app.hover.pane == p do draw_link_underline(app, p, ox, oy)
	draw_cursor(app, p, ox, oy, focused)
	if p.searching do draw_search_bar(app, p)
}

draw_matches :: proc(app: ^App, p: ^Pane, ox, oy: int) {
	t := p.vt
	top := t.hist.total - t.view
	ms := make([dynamic]term.Match, context.temp_allocator)
	// a match from the row above may wrap into view
	for l in top - 1 ..< top + t.rows do term.line_matches(t, &p.search, l, &ms)
	cur := p.search.current
	for m in ms {
		is_cur := p.search.found && m == cur
		color := gfx.pack(0xe0a030, 0.9) if is_cur else gfx.pack(0x807020, 0.6)
		highlight(app, p, ox, oy, {m.line, m.col}, {m.end_line, m.end_col}, color)
	}
	gfx.flush_rects(&app.r, .Solid)
}

draw_search_bar :: proc(app: ^App, p: ^Pane) {
	r := &app.r
	f := &app.f
	h := f.cell_h + 2
	y := f32(p.y + p.h - h)
	s := &p.search
	status := "searching" if s.active else ("" if s.found || len(p.query) == 0 else "no match")
	mode := "Aa" if s.case_sensitive else "aa"
	label := "find: "
	right := fmt.tprintf("%s  [%s alt+c]  enter/shift+enter  esc", status, mode)
	rx := f32(p.x + p.w - 4 - gfx.text_width(f, right))
	qx := f32(p.x + 4 + gfx.text_width(f, label))
	qw := min(f32(gfx.text_width(f, string(p.query[:]))), max(rx - f32(f.cell_w) - qx, 0))
	gfx.push_rect(r, f32(p.x), y, f32(p.w), f32(h), gfx.pack(0x30343c, 1))
	gfx.push_rect(r, f32(p.x), y, f32(p.w), 1, gfx.pack(0x5577aa, 1))
	gfx.push_rect(r, qx + qw, y + 1, 2, f32(f.cell_h), gfx.pack(0xffffff, 1))
	gfx.flush_rects(r, .Solid)
	gfx.draw_text(r, f, f32(p.x + 4), y + 1, label, gfx.pack(0x8899aa, 1))
	gfx.draw_text(r, f, qx, y + 1, string(p.query[:]), gfx.pack(0xffffff, 1), rx - f32(f.cell_w))
	gfx.draw_text(r, f, rx, y + 1, right, gfx.pack(0x8899aa, 1))
	gfx.flush_glyphs(r, f)
}

// advances a running search and brings its match into view
pane_search_tick :: proc(app: ^App, p: ^Pane) {
	s := &p.search
	if !p.searching do return
	term.search_validate(p.vt, s)
	if !s.active do return
	if term.search_step(p.vt, s, 20000) && s.found do reveal(p.vt, s.current.line)
	app.dirty = true
}

reveal :: proc(t: ^term.Term, line: int) {
	top := t.hist.total - t.view
	if line >= top && line < top + t.rows do return
	term.scroll_view(t, (t.hist.total - (line - t.rows / 2)) - t.view)
}

// highlights an inclusive span of absolute positions in view coordinates
highlight :: proc(app: ^App, p: ^Pane, ox, oy: int, a, b: term.Pos, color: u32) {
	t := p.vt
	f := &app.f
	top := t.hist.total - t.view
	for l in max(a.line, top) ..= min(b.line, top + t.rows - 1) {
		x0 := a.col if l == a.line else 0
		x1 := b.col if l == b.line else t.cols - 1
		if x1 < x0 do continue
		y := l - top
		gfx.push_rect(&app.r, f32(ox + x0 * f.cell_w), f32(oy + y * f.cell_h), f32((x1 - x0 + 1) * f.cell_w), f32(f.cell_h), color)
	}
}

draw_link_underline :: proc(app: ^App, p: ^Pane, ox, oy: int) {
	t := p.vt
	f := &app.f
	a, b := app.hover.a, app.hover.b
	top := t.hist.total - t.view
	for l in max(a.line, top) ..= min(b.line, top + t.rows - 1) {
		x0 := a.col if l == a.line else 0
		x1 := b.col if l == b.line else t.cols - 1
		y := oy + (l - top) * f.cell_h + f.underline
		gfx.push_rect(&app.r, f32(ox + x0 * f.cell_w), f32(y), f32((x1 - x0 + 1) * f.cell_w), f32(f.thickness), gfx.pack(0x6ab0f3, 1))
	}
	gfx.flush_rects(&app.r, .Solid)
}

draw_selection :: proc(app: ^App, p: ^Pane, ox, oy: int) {
	if !p.sel.active do return
	a, b := term.ordered(p.sel.a, p.sel.b)
	highlight(app, p, ox, oy, a, b, gfx.pack(app.cfg.selection, 0.6))
	gfx.flush_rects(&app.r, .Solid)
}

draw_cursor :: proc(app: ^App, p: ^Pane, ox, oy: int, focused: bool) {
	t := p.vt
	if t.view != 0 || .Cursor_Visible not_in t.modes do return
	if focused && .Cursor_Blink in t.modes && !app.blink_on do return
	r := &app.r
	f := &app.f
	cells := term.screen_row(t, t.scr, t.cur.y)
	c := cells[t.cur.x]
	x := t.cur.x
	if .Spacer in c.attrs && x > 0 {
		x -= 1
		c = cells[x]
	}
	wide := .Wide in c.attrs
	cw := f32(f.cell_w * (2 if wide else 1))
	px, py := f32(ox + x * f.cell_w), f32(oy + t.cur.y * f.cell_h)
	col := gfx.pack(t.cursor_color, 1)
	th := f32(max(f.thickness, 1))
	if !focused {
		gfx.push_rect(&app.r, px, py, cw, th, col)
		gfx.push_rect(&app.r, px, py + f32(f.cell_h) - th, cw, th, col)
		gfx.push_rect(&app.r, px, py, th, f32(f.cell_h), col)
		gfx.push_rect(&app.r, px + cw - th, py, th, f32(f.cell_h), col)
		gfx.flush_rects(r, .Solid)
		return
	}
	switch t.shape {
	case .Block:
		gfx.push_rect(r, px, py, cw, f32(f.cell_h), col)
		gfx.flush_rects(r, .Solid)
		style := gfx.Style(int(.Bold in c.attrs) | int(.Italic in c.attrs) << 1)
		slot := gfx.glyph_slot(f, c.ch, style, wide)
		_, bg := gfx.cell_colors(r, t, c)
		gfx.push_glyph(r, f, px, py, slot, wide, bg | 0xff000000)
		gfx.flush_glyphs(r, f)
	case .Underline:
		gfx.push_rect(r, px, py + f32(f.cell_h) - 2 * th, cw, 2 * th, col)
		gfx.flush_rects(r, .Solid)
	case .Bar:
		gfx.push_rect(r, px, py, 2 * th, f32(f.cell_h), col)
		gfx.flush_rects(r, .Solid)
	}
}

syncing :: proc(app: ^App) -> bool {
	t := cur_tab(app)
	if t == nil do return false
	for n in tab_panes(t) {
		p := n.pane
		if p.sync_since != {} && time.tick_since(p.sync_since) < 150 * time.Millisecond do return true
	}
	return false
}

render :: proc(app: ^App) {
	start := time.tick_now()
	moving := fx_tick(app)
	w, h := glfw.GetFramebufferSize(app.win)
	fp := focused(app)
	bg := fp.vt.bg if fp != nil else app.cfg.bg
	if app.ov.open {
		draw_overview(app, int(w), int(h))
		draw_toast(app, int(w))
		draw_rec_badge(app, int(w), int(h))
		draw_recap(app, int(w), int(h))
		draw_palette(app, int(w), int(h))
		if app.shot != "" do take_shot(app, int(w), int(h))
		gfx.end_frame(&app.r)
		glfw.SwapBuffers(app.win)
		app.dirty = moving
		app.last_frame = time.tick_now()
		return
	}
	gfx.begin_frame(&app.r, int(w), int(h), bg)
	if t := cur_tab(app); t != nil {
		for n in tab_panes(t) do draw_pane(app, n.pane, app.focused && n == t.focus)
	}
	draw_borders(app)
	gfx.no_clip(&app.r)
	draw_tab_bar(app)
	draw_toast(app, int(w))
	if ws := cur_space(app); ws != nil && ws.ask.serial != 0 do draw_ask_banner(app, ws, int(w))
	draw_rec_badge(app, int(w), int(h))
	draw_recap(app, int(w), int(h))
	draw_palette(app, int(w), int(h))
	if app.shot != "" do take_shot(app, int(w), int(h))
	gfx.end_frame(&app.r)
	el := time.tick_since(start)
	app.r.stats.cpu += el
	app.r.stats.worst = max(app.r.stats.worst, el)
	glfw.SwapBuffers(app.win)
	app.dirty = moving
	app.last_frame = time.tick_now()
}

draw_ask_banner :: proc(app: ^App, ws: ^Workspace, w: int) {
	r := &app.r
	f := &app.f
	u := ui(app)
	bh := f32(f.cell_h + 8)
	y := f32(bar_height(app))
	gfx.push_rect(r, 0, y, f32(w), bh, gfx.pack(mix(u.bg, u.yellow, 0.16), 0.97))
	gfx.push_rect(r, 0, y + bh - 2, f32(w), 2, gfx.pack(u.yellow, 1))
	gfx.flush_rects(r, .Solid)
	opts := strings.join(ws.ask.options[:], " / ", context.temp_allocator)
	text := fmt.tprintf("? %s   %s   answer in the overview: ctrl+shift+space", string(ws.ask.text[:]), opts)
	gfx.draw_text(r, f, 8, y + 4, text, gfx.pack(u.yellow, 1), f32(w - 4))
	gfx.flush_glyphs(r, f)
}

usage :: proc() {
	fmt.eprintln("usage: votty [-c config] [-o key=value]... [--headless] [-e command args...]\n       votty ctl COMMAND...   (votty ctl help)")
	os.exit(2)
}

main :: proc() {
	when ODIN_DEBUG {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		context.allocator = mem.tracking_allocator(&track)
		defer {
			for _, leak in track.allocation_map do fmt.eprintfln("votty: leaked %v bytes at %v", leak.size, leak.location)
			for bad in track.bad_free_array do fmt.eprintfln("votty: bad free at %v", bad.location)
			mem.tracking_allocator_destroy(&track)
		}
	}
	app := new(App)
	defer free(app)
	defer term.intern_free()
	app.ctx = context
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
	for sig in ([]posix.Signal{.SIGTERM, .SIGINT, .SIGHUP}) do posix.signal(sig, on_quit_signal)

	args := os.args[1:]
	if filepath.base(os.args[0]) == SHIM_NAME do os.exit(shim_main(args))
	if len(args) > 0 && args[0] == "ctl" do os.exit(ctl_client(args[1:]))
	if len(args) > 0 && args[0] == "run" do os.exit(run_client(args[1:]))
	if len(args) > 0 && args[0] == "mcp" do os.exit(mcp_main())
	app.cfg_file = strings.clone(config.config_path())
	defer {
		delete(app.cfg_file)
		for o in app.overrides do delete(o)
		delete(app.overrides)
		delete(app.toast)
	}
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "-c", "--config":
			if i + 1 >= len(args) do usage()
			i += 1
			delete(app.cfg_file)
			app.cfg_file = strings.clone(args[i])
		case "-o":
			if i + 1 >= len(args) do usage()
			i += 1
			append(&app.overrides, strings.clone(args[i]))
		case "--headless":
			app.headless = true
		case "-e":
			if i + 1 >= len(args) do usage()
			app.command = args[i + 1:]
			i = len(args)
		case:
			usage()
		}
	}
	load_errors := make([dynamic]string, context.temp_allocator)
	app.cfg = config_build(app, &load_errors)
	defer config.config_destroy(&app.cfg)
	app.cfg_sig = config_signature(app)
	for e in load_errors do fmt.eprintln("votty:", e)
	defer term.budget_destroy(&app.images)
	app.images.limit = app.cfg.image_memory
	app.shell = strings.clone(app.cfg.shell) if app.cfg.shell != "" else default_shell()
	app.agent_bin = strings.clone(agent_kit())
	defer delete(app.agent_bin)
	defer delete(app.shell)

	switch app.cfg.platform {
	case "x11":
		glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_X11)
	case "wayland":
		glfw.InitHint(glfw.PLATFORM, glfw.PLATFORM_WAYLAND)
	}
	if !glfw.Init() {
		fmt.eprintln("votty: glfw init failed")
		os.exit(1)
	}
	defer glfw.Terminate()

	glfw.WindowHint(glfw.CONTEXT_VERSION_MAJOR, 3)
	glfw.WindowHint(glfw.CONTEXT_VERSION_MINOR, 3)
	glfw.WindowHint(glfw.OPENGL_PROFILE, glfw.OPENGL_CORE_PROFILE)
	glfw.WindowHint(glfw.OPENGL_FORWARD_COMPAT, true)
	glfw.WindowHint(glfw.SCALE_TO_MONITOR, true)
	if app.cfg.opacity < 1 do glfw.WindowHint(glfw.TRANSPARENT_FRAMEBUFFER, true)

	// a headless votty keeps its window hidden until votty ctl show
	if app.headless do glfw.WindowHint(glfw.VISIBLE, false)
	app.win = glfw.CreateWindow(960, 600, "votty", nil, nil)
	if app.win == nil {
		fmt.eprintln("votty: cannot create window")
		os.exit(1)
	}
	defer glfw.DestroyWindow(app.win)
	glfw.MakeContextCurrent(app.win)
	// frames are paced by the main loop instead of a blocking swap: a hidden or covered
	// window gets throttled by the compositor, and a vsync swap would stall everything
	glfw.SwapInterval(0)
	gl.load_up_to(4, 6, glfw.gl_set_proc_address)
	glfw.SetWindowUserPointer(app.win, app)

	major := glfw.GetWindowAttrib(app.win, glfw.CONTEXT_VERSION_MAJOR)
	minor := glfw.GetWindowAttrib(app.win, glfw.CONTEXT_VERSION_MINOR)
	if !gfx.renderer_init(&app.r, app.cfg.persistent && major * 10 + minor >= 44) {
		os.exit(1)
	}
	defer gfx.renderer_destroy(&app.r)
	app.r.opacity = app.cfg.opacity
	app.r.bold_bright = app.cfg.bold_bright

	app.scale = window_scale(app.win)
	app.f.line_height, app.f.letter_spacing = app.cfg.line_height, app.cfg.letter_spacing
	if !gfx.fonts_init(&app.f, app.cfg.font, app.cfg.font_size, app.scale, app.cfg.font_weight) {
		fmt.eprintln("votty: no usable font found")
		os.exit(1)
	}
	defer gfx.fonts_destroy(&app.f)

	// size the window from the configured grid; glfw scales window coordinates itself
	ww, _ := glfw.GetWindowSize(app.win)
	fw, _ := glfw.GetFramebufferSize(app.win)
	k := f64(fw) / f64(max(ww, 1))
	glfw.SetWindowSize(app.win, i32(f64(app.cfg.width * app.f.cell_w + 2 * pad(app)) / k), i32(f64(app.cfg.height * app.f.cell_h + 2 * pad(app) + bar_height(app)) / k))


	app.cursors = {
		glfw.CreateStandardCursor(glfw.ARROW_CURSOR),
		glfw.CreateStandardCursor(glfw.HRESIZE_CURSOR),
		glfw.CreateStandardCursor(glfw.VRESIZE_CURSOR),
		glfw.CreateStandardCursor(glfw.HAND_CURSOR),
	}
	defer delete(app.hover.url)
	defer for c in app.cursors do if c != nil do glfw.DestroyCursor(c)
	app.frame_time = time.Second / 60
	if mode := glfw.GetVideoMode(glfw.GetPrimaryMonitor()); mode != nil && mode.refresh_rate > 0 {
		app.frame_time = time.Second / time.Duration(mode.refresh_rate)
	}
	install_callbacks(app)
	if !ctl_start(app) do fmt.eprintln("votty: control socket unavailable")
	defer ctl_stop(app)
	// a one-off command never touches the saved session
	use_session := app.cfg.restore && len(app.command) == 0
	if use_session {
		session_migrate()
		start := app.cfg.cwd
		if start == "" do start, _ = os.get_working_directory(context.temp_allocator)
		app.project = strings.clone(project_root(start))
	}
	defer delete(app.project)
	if !(use_session && session_load(app)) && new_workspace(app) == nil do os.exit(1)
	defer {
		if use_session do session_save(app)
		for len(app.spaces) > 0 do close_workspace(app)
		delete(app.spaces)
		delete(app.tab_hits)
		delete(app.dot_hits)
		fx_free(app)
		palette_free(app)
		overview_free(app)
		edges_free(app)
		board_free(app)
		tasks_free(app)
		rules_free(app)
		goals_free(app)
		triggers_free(app)
		recap_free(app)
		flows_free(app)
	}
	app.blink_on = true
	app.focused = true
	app.present_at = time.tick_now()
	app.last_input = time.tick_now()
	blink_at := time.tick_now()

	for !glfw.WindowShouldClose(app.win) && !quit_requested {
		if app.dirty {
			// wait for the next frame slot, or a little while an update is held
			wait := app.frame_time - time.tick_since(app.last_frame)
			if syncing(app) do wait = max(wait, 5 * time.Millisecond)
			if wait > 0 {
				glfw.WaitEventsTimeout(time.duration_seconds(wait))
			} else {
				glfw.PollEvents()
			}
		} else {
			wait := 0.5
			if app.anim_wait >= 0 do wait = min(wait, f64(max(app.anim_wait, 1)) / 1000)
			if d, ok := ctl_next_deadline(app); ok do wait = min(wait, max(d, 0.001))
			if app.fx.next != {} do wait = min(wait, max(time.duration_seconds(time.tick_diff(time.tick_now(), app.fx.next)), 0.001))
			glfw.WaitEventsTimeout(wait)
		}
		if app.fx.next != {} && time.tick_diff(app.fx.next, time.tick_now()) >= 0 {
			app.fx.next = {}
			app.dirty = true
		}
		if time.tick_since(blink_at) >= 500 * time.Millisecond {
			blink_at = time.tick_now()
			app.blink_on = !app.blink_on
			if p := focused(app); p != nil && .Cursor_Blink in p.vt.modes do app.dirty = true
		}
		now := i64(time.tick_now()._nsec / 1_000_000)
		app.anim_wait = -1
		for p in all_panes(app) {
			if w := term.animate(p.vt, now); w >= 0 && (app.anim_wait < 0 || w < app.anim_wait) do app.anim_wait = w
			if p.vt.gfx.changed {
				p.vt.gfx.changed = false
				app.dirty = true
			}
			run_check(app, p)
			if p.exited do continue
			if !pane_pump(app, p) {
				pane_exited(app, p)
				if p.hold {
					p.exited = true
					term.feed(p.vt, transmute([]u8)fmt.tprintf("\r\n\x1b[2m[exited %d]\x1b[0m", p.space.exit_code if p.space != nil else -1))
					app.dirty = true
					continue
				}
				remove_pane(app, p)
				continue
			}
			pane_search_tick(app, p)
			// evictions can hit panes that are not on screen
			gfx.release_textures(&app.r, &p.vt.gfx)
		}
		ctl_process(app)
		if time.tick_since(app.watch_at) >= time.Second {
			app.watch_at = time.tick_now()
			watch_tick(app)
			config_tick(app)
		}
		if app.ov.open || len(app.ctl.subs) > 0 do refresh_diffs(app)
		if len(app.spaces) == 0 do break
		if app.dirty && !syncing(app) && time.tick_since(app.last_frame) >= app.frame_time do render(app)
		free_all(context.temp_allocator)
	}
	if app.cfg.stats do gfx.print_stats(&app.r)
}
