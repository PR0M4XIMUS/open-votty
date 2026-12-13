package main

import "gfx"
import "git"
import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "term"
import "vendor:glfw"

Edge_Label :: struct {
	x, y:  f32,
	text:  string,
	color: u32,
}

// how much of the overview's chrome shows: none while a card fills the window
@(private = "file")
chrome :: proc(app: ^App, w: int) -> f32 {
	return clamp(1 - (card_w(app) / f32(w) - 0.45) / 0.45, 0, 1)
}

draw_overview :: proc(app: ^App, w, h: int) {
	r := &app.r
	ov := &app.ov
	u := ui(app)
	// nodes an agent opens come into view unless the user moved the camera
	if !ov.roamed && ov.cam_then == .None && ov.fitted != len(app.spaces) {
		ov.fitted = len(app.spaces)
		cam_go(app, fit_cam(app), 0.4)
	}
	gfx.begin_frame(r, w, h, u.canvas)
	step := 40 * ov_scale(app)
	if step >= 8 {
		ox := math.mod(ov.pan.x, step)
		oy := math.mod(ov.pan.y, step)
		for y := oy; y < f32(h); y += step do for x := ox; x < f32(w); x += step do gfx.push_rect(r, x, y, 1, 1, gfx.pack(u.line, 1))
		gfx.flush_rects(r, .Solid)
	}
	a := chrome(app, w)
	labels := make([dynamic]Edge_Label, context.temp_allocator)
	draw_edges(app, u, &labels, a)
	for g in app.fx.ghosts do draw_ghost(app, u, g)
	// the card a move leads to, and the selection, go on top
	top := ov.sel
	switch ov.cam_then {
	case .Open:
		top = space_of(app, ov.cam_node)
	case .Close:
		top = cur_space(app)
	case .None:
	}
	for ws in app.spaces do if ws != top do draw_card(app, u, ws, w, h)
	if top != nil && space_index(app, top) >= 0 do draw_card(app, u, top, w, h)
	if a > 0.01 {
		draw_edge_labels(app, u, labels[:], a)
		draw_pulses(app, u)
		if !ov.hide_history do draw_sidebar(app, u, w, h, a)
		draw_flights(app, u, w)
		if ov.timeline do draw_timeline(app, u, w, h)
		draw_help(app, u, w, h, a)
	}
}

draw_card :: proc(app: ^App, u: Ui, ws: ^Workspace, w, h: int) {
	r := &app.r
	f := &app.f
	ov := &app.ov
	fx := &ws.fx
	x, y, cw, ch, thumb := card_rect(app, ws)
	if x > f32(w) || y > f32(h) || x + cw < 0 || y + ch < 0 do return
	st, progress := space_status(ws)
	head := f32(f.cell_h + 8)
	alpha := clamp(f32((app.fx.now - fx.born) / 0.2), 0, 1) if animate(app) else 1
	acc := accent(u, ws.id)

	// live picture of the node's current tab, rendered at full size then mipmapped down
	if t := ws.tabs[ws.cur]; t != nil && t.root != nil {
		tx, ty, tw, th := tab_area(app)
		layout_node(app, t.root, tx, ty, tw, th)
		bg := t.focus.pane.vt.bg if t.focus != nil else app.cfg.bg
		gfx.target_begin(r, &ov.target, w, h, bg)
		r.opacity = 1
		for n in tab_panes(t) do draw_pane(app, n.pane, false)
		r.opacity = app.cfg.opacity
		gfx.target_end(r, &ov.target, w, h)
	}

	// the frame takes the state's color; the selection is a heavier frame in the text color
	frame := fx_color(fx) if st != .Idle else u.line
	selected := ov.sel == ws
	gfx.push_rect(r, x, y, cw, ch, gfx.pack(u.card, alpha))
	gfx.push_rect(r, x, y, cw, head, gfx.pack(u.head, alpha))
	gfx.push_rect(r, x, y + head + thumb, cw, 1, gfx.pack(u.line, alpha))
	if ping := f32(app.fx.now - fx.ping); ping >= 0 && ping < 0.4 do box(r, x - 4, y - 4, cw + 8, ch + 8, gfx.pack(acc, 1 - ping / 0.4))
	box(r, x - 1, y - 1, cw + 2, ch + 2, gfx.pack(frame, alpha))
	if selected do box(r, x - 3, y - 3, cw + 6, ch + 6, gfx.pack(u.fg, alpha), 2)
	gfx.flush_rects(r, .Solid)
	append(&r.rects, gfx.Rect{x, y + head, cw, thumb, 0, 1, 1, 0, gfx.pack(0xffffff, alpha)})
	gfx.flush_rects(r, .Premultiplied, ov.target.tex)
	if ws.ask.serial != 0 do draw_question(app, u, ws, x, y + head, cw, thumb)
	if progress.state != 0 {
		pc := f32(progress.percent) / 100 if progress.state != 3 else 1
		color := u.blue
		if progress.state == 2 do color = u.red
		if progress.state == 4 do color = u.yellow
		gfx.push_rect(r, x, y + head, cw * pc, 2, gfx.pack(color, alpha))
		gfx.flush_rects(r, .Solid)
	}

	// title row: the name in the node's color, tags, and the state on the right
	label, lcolor := status_label(app, ws)
	#partial switch st {
	case .Running:
		label = fmt.tprintf("%s %s", spinner(app), label)
	case .Waiting:
		label = fmt.tprintf("! %s", label)
	}
	name := string(ov.edit[:]) if selected && ov.renaming && !ov.answering else string(ws.name[:])
	if f32(gfx.text_width(f, fmt.tprintf(" %s  %s ", name, label))) + 16 > cw {
		short := [Node_Status]string {
			.Idle    = "·",
			.Running = spinner(app) if st == .Running else "●",
			.Done    = "✓",
			.Failed  = fmt.tprintf("✗%d", ws.exit_code),
			.Waiting = "!",
		}
		label = short[st]
	}
	ty := y + 4
	lx := x + cw - f32(gfx.text_width(f, label)) - 8
	nx := gfx.draw_text(r, f, x + 8, ty, name, gfx.pack(acc, alpha), lx - 8)
	caret := nx
	for tag in ws.tags do nx = gfx.draw_text(r, f, nx + f32(f.cell_w), ty, fmt.tprintf("#%s", tag), gfx.pack(u.faint, alpha), lx - 8)
	gfx.draw_text(r, f, lx, ty, label, gfx.pack(lcolor, alpha))

	// status line: the latest note, else the folder and branch; hovered, the details
	fy := y + head + thumb + 4
	cells := clamp(int(cw * 0.25) / f.cell_w, 6, ACT_N)
	sx := x + cw - 8 - f32(cells * f.cell_w)
	gfx.draw_text(r, f, sx, fy, spark(ws, cells), gfx.pack(acc, alpha))
	d := max(fx.hover, fx.sel) if len(ws.note) == 0 else fx.hover
	text, color := string(ws.note[:]), u.yellow
	if d > 0.5 {
		parts := make([dynamic]string, context.temp_allocator)
		if t := ws.tabs[ws.cur]; t != nil && t.focus != nil {
			prog := term.pty_foreground(t.focus.pane.pty, context.temp_allocator)
			if prog != "" && prog != filepath.base(app.shell) do append(&parts, prog)
		}
		if dl := git.diff_label(ws.diff); ws.diff_ok && dl != "" do append(&parts, dl)
		if ws.tokens > 0 do append(&parts, fmt.tprintf("%dk tokens", ws.tokens / 1000))
		append(&parts, fmt.tprintf("%d tab%s", len(ws.tabs), "" if len(ws.tabs) == 1 else "s"))
		append(&parts, fmt.tprintf("#%d", ws.id))
		text, color = strings.join(parts[:], " · ", context.temp_allocator), u.fg
	} else if text == "" {
		color = u.dim
		if t := ws.tabs[ws.cur]; t != nil && t.focus != nil {
			dir := term.pty_cwd(t.focus.pane.pty, context.temp_allocator)
			text = filepath.base(dir)
			if br := git.git_branch(dir); br != "" do text = fmt.tprintf("%s ⎇ %s", text, br)
		}
	}
	gfx.draw_text(r, f, x + 8, fy, text, gfx.pack(color, alpha), sx - 8)
	gfx.flush_glyphs(r, f)
	if selected && ov.renaming && !ov.answering && app.blink_on {
		gfx.push_rect(r, caret, ty, f32(f.cell_w), f32(f.cell_h), gfx.pack(u.fg, 0.8))
		gfx.flush_rects(r, .Solid)
	}
}

// a closed node fades out where it stood
@(private = "file")
draw_ghost :: proc(app: ^App, u: Ui, g: Ghost) {
	r := &app.r
	s := ov_scale(app)
	a := 1 - f32((app.fx.now - g.t0) / GHOST_TIME)
	fw, fh := glfw.GetFramebufferSize(app.win)
	cw := CARD_W * s
	ch := f32(app.f.cell_h * 2 + 14) + cw * f32(fh) / f32(max(fw, 1))
	x, y := g.pos.x * s + app.ov.pan.x, g.pos.y * s + app.ov.pan.y
	gfx.push_rect(r, x, y, cw, ch, gfx.pack(u.card, a))
	box(r, x - 1, y - 1, cw + 2, ch + 2, gfx.pack(g.accent, a))
	gfx.flush_rects(r, .Solid)
}

@(private = "file")
hits_card :: proc(app: ^App, skip_a, skip_b: ^Workspace, x0, y0, x1, y1: f32) -> bool {
	for c in app.spaces {
		if c == skip_a || c == skip_b do continue
		cx, cy, cw, ch, _ := card_rect(app, c)
		if min(x0, x1) < cx + cw && max(x0, x1) > cx && min(y0, y1) < cy + ch && max(y0, y1) > cy do return true
	}
	return false
}

// a right angled route between two cards: straight down when they stack, an elbow when
// the target is to the right, else over the top of everything between them
edge_path :: proc(app: ^App, a, b: ^Workspace) -> []([2]f32) {
	s := ov_scale(app)
	ax, ay, aw, ah, _ := card_rect(app, a)
	bx, by, bw, bh, _ := card_rect(app, b)
	off: f32 = 0
	for e in app.edges do if e.from == b.id && e.to == a.id do off = f32(app.f.cell_h) * (0.8 if a.id < b.id else -0.8)
	pts := make([dynamic][2]f32, context.temp_allocator)
	if by >= ay + ah && bx < ax + aw && bx + bw > ax {
		cx := (max(ax, bx) + min(ax + aw, bx + bw)) / 2 + off
		if !hits_card(app, a, b, cx, ay + ah, cx + 1, by) {
			append(&pts, [2]f32{cx, ay + ah}, [2]f32{cx, by})
			return pts[:]
		}
	}
	sx, sy := ax + aw, ay + ah / 2 + off
	ex, ey := bx, by + bh / 2 + off
	midx := (sx + ex) / 2
	if ex > sx && !hits_card(app, a, b, sx, sy, midx, sy + 1) && !hits_card(app, a, b, midx, sy, midx + 1, ey) && !hits_card(app, a, b, midx, ey, ex, ey + 1) {
		append(&pts, [2]f32{sx, sy}, [2]f32{midx, sy}, [2]f32{midx, ey}, [2]f32{ex, ey})
		return pts[:]
	}
	sx, sy = ax + aw / 2 + off, ay
	ex, ey = bx + bw / 2 + off, by
	top := min(ay, by)
	for c in app.spaces {
		cx, cy, cw, _, _ := card_rect(app, c)
		if cx < max(sx, ex) && cx + cw > min(sx, ex) do top = min(top, cy)
	}
	top -= 28 * s + abs(off)
	append(&pts, [2]f32{sx, sy}, [2]f32{sx, top}, [2]f32{ex, top}, [2]f32{ex, ey})
	return pts[:]
}

path_at :: proc(pts: []([2]f32), t: f32) -> [2]f32 {
	total: f32 = 0
	for i in 1 ..< len(pts) do total += abs(pts[i].x - pts[i - 1].x) + abs(pts[i].y - pts[i - 1].y)
	left := total * clamp(t, 0, 1)
	for i in 1 ..< len(pts) {
		seg := abs(pts[i].x - pts[i - 1].x) + abs(pts[i].y - pts[i - 1].y)
		if left <= seg && seg > 0 do return pts[i - 1] + (pts[i] - pts[i - 1]) * (left / seg)
		left -= seg
	}
	return pts[len(pts) - 1]
}

@(private = "file")
draw_route :: proc(r: ^gfx.Renderer, pts: []([2]f32), th: f32, color: u32, dashed: bool) {
	for i in 1 ..< len(pts) {
		a, b := pts[i - 1], pts[i]
		lo := [2]f32{min(a.x, b.x), min(a.y, b.y)}
		hi := [2]f32{max(a.x, b.x), max(a.y, b.y)}
		if !dashed {
			gfx.push_rect(r, lo.x - th / 2, lo.y - th / 2, hi.x - lo.x + th, hi.y - lo.y + th, color)
			continue
		}
		length := hi.x - lo.x + hi.y - lo.y
		for d: f32 = 0; d < length; d += th * 6 {
			n := min(th * 3, length - d)
			if hi.x > lo.x {
				gfx.push_rect(r, lo.x + d, lo.y - th / 2, n, th, color)
			} else {
				gfx.push_rect(r, lo.x - th / 2, lo.y + d, th, n, color)
			}
		}
	}
	// a square head pointing into the target
	e, p := pts[len(pts) - 1], pts[len(pts) - 2]
	k := th * 4
	switch {
	case p.x < e.x:
		gfx.push_rect(r, e.x - k, e.y - k * 0.75, k, k * 1.5, color)
	case p.x > e.x:
		gfx.push_rect(r, e.x, e.y - k * 0.75, k, k * 1.5, color)
	case p.y < e.y:
		gfx.push_rect(r, e.x - k * 0.75, e.y - k, k * 1.5, k, color)
	case:
		gfx.push_rect(r, e.x - k * 0.75, e.y, k * 1.5, k, color)
	}
}

@(private = "file")
draw_edges :: proc(app: ^App, u: Ui, labels: ^[dynamic]Edge_Label, a: f32) {
	r := &app.r
	ov := &app.ov
	th := max(1.5 * ov_scale(app), 1)
	for e in app.edges {
		src, dst := space_of(app, e.from), space_of(app, e.to)
		if src == nil || dst == nil do continue
		color, text, dashed := u.blue, "pipe", false
		switch e.kind {
		case .Pipe:
		case .After:
			color, text = u.green, fmt.tprintf("after %s", string(e.command[:]))
		case .Pipe_Fail:
			color, text, dashed = u.red, "on fail", true
		case .Runs:
			color, text = u.faint, "runs"
		}
		pts := edge_path(app, src, dst)
		draw_route(r, pts, th, gfx.pack(color, a), dashed)
		if len(text) > 32 do text = fmt.tprintf("%s…", text[:31])
		mid := path_at(pts, 0.5)
		append(labels, Edge_Label{mid.x, mid.y, text, color})
	}
	if ov.link.active {
		if src := space_of(app, ov.link.from); src != nil && ov.sel != nil && ov.sel != src {
			draw_route(r, edge_path(app, src, ov.sel), th, gfx.pack(u.yellow, 1), true)
		}
	}
	gfx.flush_rects(r, .Solid)
}

@(private = "file")
draw_edge_labels :: proc(app: ^App, u: Ui, labels: []Edge_Label, a: f32) {
	r := &app.r
	f := &app.f
	for l in labels {
		w := f32(gfx.text_width(f, l.text)) + f32(f.cell_w) * 2
		gfx.push_rect(r, l.x - w / 2, l.y - f32(f.cell_h) / 2 - 1, w, f32(f.cell_h) + 2, gfx.pack(u.canvas, a))
	}
	gfx.flush_rects(r, .Solid)
	for l in labels do gfx.draw_text(r, f, l.x - f32(gfx.text_width(f, l.text)) / 2, l.y - f32(f.cell_h) / 2, l.text, gfx.pack(l.color, a))
	gfx.flush_glyphs(r, f)
}

// output or a command travelling between nodes runs along the route as a short train of blocks
@(private = "file")
draw_pulses :: proc(app: ^App, u: Ui) {
	r := &app.r
	k := max(5 * ov_scale(app), 4)
	for p in app.fx.pulses {
		a, b := space_of(app, p.from), space_of(app, p.to)
		if a == nil || b == nil do continue
		pts := edge_path(app, a, b)
		t := ease_in_out(f32((app.fx.now - p.t0) / PULSE_TIME))
		for i in 0 ..< 4 {
			q := path_at(pts, t - f32(i) * 0.03)
			gfx.push_rect(r, q.x - k / 2, q.y - k / 2, k, k, gfx.pack(p.color, 1 - f32(i) * 0.25))
		}
	}
	// work keeps flowing from an agent into the node running its command
	for e in app.edges {
		if !runs_busy(app, e) do continue
		a, b := space_of(app, e.from), space_of(app, e.to)
		if a == nil || b == nil do continue
		pts := edge_path(app, a, b)
		big := k * 1.6
		for lane in 0 ..< 3 {
			t := f32(math.mod(app.fx.now / 1.2 + f64(lane) / 3, 1))
			for i in 0 ..< 3 {
				q := path_at(pts, t - f32(i) * 0.04)
				s := big * (1 - f32(i) * 0.2)
				gfx.push_rect(r, q.x - s / 2, q.y - s / 2, s, s, gfx.pack(accent(u, a.id), 1 - f32(i) * 0.3))
			}
		}
	}
	gfx.flush_rects(r, .Solid)
}

// a task handed to a node moves from the sidebar into its card
@(private = "file")
draw_flights :: proc(app: ^App, u: Ui, w: int) {
	r := &app.r
	f := &app.f
	for fl in app.fx.flights {
		ws := space_of(app, fl.to)
		if ws == nil do continue
		x, y, cw, ch, _ := card_rect(app, ws)
		from := app.ov.task_anchor if app.ov.task_anchor != {} else [2]f32{f32(w) - 60, 40}
		t := ease_in_out(f32((app.fx.now - fl.t0) / FLIGHT_TIME))
		q := from + ([2]f32{x + cw / 2, y + ch / 2} - from) * t
		text := fmt.tprintf(" %s ", fl.text if len(fl.text) < 28 else fmt.tprintf("%s…", fl.text[:27]))
		tw := f32(gfx.text_width(f, text))
		gfx.push_rect(r, q.x - tw / 2, q.y - f32(f.cell_h) / 2, tw, f32(f.cell_h), gfx.pack(u.yellow, 1))
		gfx.flush_rects(r, .Solid)
		gfx.draw_text(r, f, q.x - tw / 2, q.y - f32(f.cell_h) / 2, text, gfx.pack(u.bg, 1))
		gfx.flush_glyphs(r, f)
	}
}

// a pending question covers the lower part of the card's picture
@(private = "file")
draw_question :: proc(app: ^App, u: Ui, ws: ^Workspace, x, y, w, h: f32) {
	r := &app.r
	f := &app.f
	q := &ws.ask
	lh := f32(f.cell_h + 2)
	lines := 1 + len(q.options) + (1 if len(q.options) == 0 else 0)
	bh := min(lh * f32(lines) + 12, h)
	by := y + h - bh
	gfx.push_rect(r, x, by, w, bh, gfx.pack(u.card, 0.97))
	gfx.push_rect(r, x, by, w, 1, gfx.pack(u.yellow, 1))
	gfx.flush_rects(r, .Solid)
	ty := by + 6
	gfx.draw_text(r, f, x + 8, ty, fmt.tprintf("? %s", string(q.text[:])), gfx.pack(u.yellow, 1), x + w - 8)
	if len(q.options) == 0 {
		hint := "enter to type an answer" if !(app.ov.answering && app.ov.sel == ws) else fmt.tprintf("> %s", string(app.ov.edit[:]))
		gfx.draw_text(r, f, x + 16, ty + lh, hint, gfx.pack(u.dim, 1), x + w - 8)
	}
	for o, i in q.options {
		nx := gfx.draw_text(r, f, x + 16, ty + lh * f32(i + 1), fmt.tprintf("%d", i + 1), gfx.pack(u.yellow, 1))
		gfx.draw_text(r, f, nx + f32(f.cell_w) * 2, ty + lh * f32(i + 1), o, gfx.pack(u.fg, 1), x + w - 8)
	}
	gfx.flush_glyphs(r, f)
}

sidebar_width :: proc(app: ^App, w: int) -> f32 {
	if app.ov.hide_history do return 0
	if len(app.flows) == 0 && len(app.plan) == 0 && len(app.tasks) == 0 && len(app.board) == 0 && len(app.rules) == 0 && (app.ov.sel == nil || len(app.ov.sel.history) == 0) do return 0
	return min(f32(w) * 0.32, f32(app.f.cell_w * 54)) + 24
}

// a section title sits on a rule, like a box drawing heading
section :: proc(app: ^App, u: Ui, x0, x1: f32, y: ^f32, title, count: string, color: u32, a: f32) {
	r := &app.r
	f := &app.f
	gfx.flush_glyphs(r, f)
	nx := x0 + f32(gfx.text_width(f, title) + f.cell_w * 2 + gfx.text_width(f, count))
	gfx.push_rect(r, nx + f32(f.cell_w), y^ + f32(f.cell_h) / 2, x1 - nx - f32(f.cell_w), 1, gfx.pack(u.line, a))
	gfx.flush_rects(r, .Solid)
	tx := gfx.draw_text(r, f, x0, y^, title, gfx.pack(color, a))
	gfx.draw_text(r, f, tx + f32(f.cell_w), y^, count, gfx.pack(u.faint, a))
	y^ += f32(f.cell_h + 8)
}

// tasks, board notes, rules and the selected node's history in one box on the right
@(private = "file")
draw_sidebar :: proc(app: ^App, u: Ui, w, h: int, a: f32) {
	pw := sidebar_width(app, w) - 24
	if pw <= 0 do return
	r := &app.r
	f := &app.f
	lh := f32(f.cell_h + 4)
	px := f32(w) - pw - 12
	py: f32 = 12
	sec := f32(f.cell_h + 16)
	notes := 0
	for e in app.board do if !strings.has_prefix(e.key, "task ") do notes += 1
	need: f32 = 16
	if len(app.plan) > 0 do need += sec + lh * f32(len(app.plan))
	if len(app.tasks) > 0 do need += sec + lh * f32(len(app.tasks))
	if notes > 0 do need += sec + lh * f32(notes)
	if len(app.rules) > 0 do need += sec + lh * f32(len(app.rules))
	if len(app.flows) > 0 do need += (sec + 8) * f32(len(app.flows)) + lh * f32(flows_rows(app))
	if ws := app.ov.sel; ws != nil && len(ws.history) > 0 do need += sec + lh * f32(len(ws.history))
	bottom := min(f32(h) - f32(f.cell_h) - 24, py + need)
	gfx.push_rect(r, px, py, pw, bottom - py, gfx.pack(u.card, 0.97 * a))
	box(r, px, py, pw, bottom - py, gfx.pack(u.line, a))
	gfx.flush_rects(r, .Solid)
	x0, x1 := px + 12, px + pw - 12
	y := py + 8
	room :: proc(y, bottom, lh: f32) -> bool {return y + lh < bottom - 4}

	if len(app.flows) > 0 do draw_flows(app, x0, x1, &y, bottom, lh, a)
	if len(app.plan) > 0 {
		left := 0
		for p in app.plan do if !p.done do left += 1
		section(app, u, x0, x1, &y, "Plan", fmt.tprintf("%d of %d done", len(app.plan) - left, len(app.plan)), u.green, a)
		for p in app.plan {
			if !room(y, bottom, lh) do break
			who := ""
			if ws := space_of(app, p.node); ws != nil do who = string(ws.name[:])
			wx := x1 - f32(gfx.text_width(f, who))
			nx := gfx.draw_text(r, f, x0, y, "✓" if p.done else "○", gfx.pack(u.green if p.done else u.faint, a))
			gfx.draw_text(r, f, nx + f32(f.cell_w), y, p.text, gfx.pack(u.dim if p.done else u.fg, a), wx - f32(f.cell_w))
			gfx.draw_text(r, f, wx, y, who, gfx.pack(accent(u, p.node), a))
			y += lh
		}
		y += 8
	}
	if len(app.tasks) > 0 {
		app.ov.task_anchor = {x0 + 40, y + f32(f.cell_h)}
		open := 0
		for t in app.tasks do if t.state == .Open || t.state == .Claimed do open += 1
		section(app, u, x0, x1, &y, "Tasks", fmt.tprintf("%d open", open), u.yellow, a)
		#reverse for t in app.tasks {
			if !room(y, bottom, lh) do break
			mark, c := "○", u.faint
			switch t.state {
			case .Open:
			case .Claimed:
				mark, c = "●", u.blue
			case .Done:
				mark, c = "✓", u.green
			case .Failed:
				mark, c = "✗", u.red
			}
			who := ""
			if ws := space_of(app, t.node); ws != nil do who = string(ws.name[:])
			wx := x1 - f32(gfx.text_width(f, who))
			nx := gfx.draw_text(r, f, x0, y, mark, gfx.pack(c, a))
			nx = gfx.draw_text(r, f, nx + f32(f.cell_w), y, fmt.tprintf("%d", t.id), gfx.pack(u.faint, a))
			gfx.draw_text(r, f, nx + f32(f.cell_w), y, t.text, gfx.pack(u.fg if t.state != .Done else u.dim, a), wx - f32(f.cell_w))
			gfx.draw_text(r, f, wx, y, who, gfx.pack(accent(u, t.node), a))
			y += lh
		}
		y += 8
	}
	if notes > 0 && room(y, bottom, lh * 2) {
		section(app, u, x0, x1, &y, "Board", fmt.tprintf("%d", notes), u.magenta, a)
		#reverse for e in app.board {
			if strings.has_prefix(e.key, "task ") do continue
			if !room(y, bottom, lh) do break
			nx := gfx.draw_text(r, f, x0, y, e.key, gfx.pack(u.magenta, a), x0 + (x1 - x0) * 0.4)
			gfx.draw_text(r, f, nx + f32(f.cell_w) * 2, y, strings.split_lines(e.text, context.temp_allocator)[0], gfx.pack(u.fg, a), x1)
			y += lh
		}
		y += 8
	}
	if len(app.rules) > 0 && room(y, bottom, lh * 2) {
		section(app, u, x0, x1, &y, "Rules", fmt.tprintf("%d", len(app.rules)), u.cyan, a)
		for rl in app.rules {
			if !room(y, bottom, lh) do break
			on := rl.max == 0 || rl.fired < rl.max
			nx := gfx.draw_text(r, f, x0, y, fmt.tprintf("on %s %s", rl.event, rl.target), gfx.pack(u.cyan if on else u.faint, a))
			gfx.draw_text(r, f, nx + f32(f.cell_w), y, fmt.tprintf("→ %s", strings.join(rl.action, " ", context.temp_allocator)), gfx.pack(u.dim, a), x1)
			y += lh
		}
		y += 8
	}
	if ws := app.ov.sel; ws != nil && len(ws.history) > 0 && room(y, bottom, lh * 2) {
		section(app, u, x0, x1, &y, "History", string(ws.name[:]), accent(u, ws.id), a)
		now := time.now()
		#reverse for e in ws.history {
			if !room(y, bottom, lh) do break
			mark, color := "✓", u.green
			if e.exit != 0 do mark, color = fmt.tprintf("✗%d", e.exit), u.red
			nx := gfx.draw_text(r, f, x0, y, mark, gfx.pack(color, a))
			meta := fmt.tprintf("%s  %s", short_duration(e.duration), short_age(time.diff(e.started, now)))
			mx := x1 - f32(gfx.text_width(f, meta))
			gfx.draw_text(r, f, nx + f32(f.cell_w), y, e.command if e.command != "" else "(command)", gfx.pack(u.fg, a), mx - f32(f.cell_w))
			gfx.draw_text(r, f, mx, y, meta, gfx.pack(u.faint, a))
			y += lh
		}
	}
	gfx.flush_glyphs(r, f)
}

// keys along the bottom the way htop shows them: the key inverted, then what it does
@(private = "file")
draw_help :: proc(app: ^App, u: Ui, w, h: int, a: f32) {
	r := &app.r
	f := &app.f
	ov := &app.ov
	help := "enter open · n new · w worktree · t timeline · v review · d last turn · o projects · r rename · p pipe · a after · s send · b sidebar · f fit · x close · ^⇧p commands"
	if ov.renaming do help = "enter link · esc cancel" if ov.link.to != 0 else "enter save · esc cancel"
	if ov.answering do help = "enter send · esc cancel"
	if !ov.renaming && ov.sel != nil && ov.sel.ask.serial != 0 do help = "1-9 answer · enter open · ^⇧a next · esc back"
	if ov.link.active do help = "arrows target · enter link · esc cancel"
	if ov.timeline do help = "←→ span · t close"
	bh := f32(f.cell_h + 4)
	by := f32(h) - bh
	gfx.push_rect(r, 0, by, f32(w), bh, gfx.pack(u.head, a))
	x: f32 = 0
	keys := make([dynamic]Edge_Label, context.temp_allocator)
	for it in strings.split(help, " · ", context.temp_allocator) {
		sp := strings.index_byte(it, ' ')
		key := fmt.tprintf(" %s ", it[:sp] if sp > 0 else it)
		rest := fmt.tprintf("%s ", it[sp:]) if sp > 0 else " "
		kw, rw := f32(gfx.text_width(f, key)), f32(gfx.text_width(f, rest))
		if x + kw + rw > f32(w) do break
		gfx.push_rect(r, x, by, kw, bh, gfx.pack(u.cyan, a))
		append(&keys, Edge_Label{x, by + 2, key, u.bg}, Edge_Label{x + kw, by + 2, rest, u.fg})
		x += kw + rw
	}
	gfx.flush_rects(r, .Solid)
	for k in keys do gfx.draw_text(r, f, k.x, k.y, k.text, gfx.pack(k.color, a))
	gfx.flush_glyphs(r, f)
}
