package main

import "gfx"
import "core:fmt"
import "core:time"

TIMELINE_SPANS :: [?]time.Duration{10 * time.Minute, 30 * time.Minute, 2 * time.Hour, 8 * time.Hour}

// every node's commands and agent turns on one time axis, newest on the right
draw_timeline :: proc(app: ^App, u: Ui, w, h: int) {
	r := &app.r
	f := &app.f
	ov := &app.ov
	spans := TIMELINE_SPANS
	span := spans[clamp(ov.span, 0, len(spans) - 1)]
	open := ease_out(f32((app.fx.now - ov.timeline_t0) / 0.3)) if animate(app) else 1
	if open < 1 do app.dirty = true
	x0, y0 := f32(24), f32(24)
	pw, ph := f32(w) - 48, f32(h) - f32(f.cell_h) - 60
	gfx.push_rect(r, x0, y0, pw, ph, gfx.pack(u.card, open))
	box(r, x0, y0, pw, ph, gfx.pack(u.line, open))
	gfx.flush_rects(r, .Solid)

	label_w := f32(f.cell_w * 18)
	ax0, ax1 := x0 + label_w + 24, x0 + pw - 20
	top := y0 + f32(f.cell_h) + 30
	lh := max(f32(f.cell_h) + 12, 22)
	now := time.now()
	at :: proc(t, now: time.Time, span: time.Duration, ax0, ax1: f32) -> f32 {
		return ax1 - f32(time.diff(t, now)) / f32(span) * (ax1 - ax0)
	}
	gfx.draw_text(r, f, x0 + 18, y0 + 12, "Timeline", gfx.pack(u.fg, open))
	gfx.draw_text(r, f, x0 + 18 + f32(f.cell_w) * 10, y0 + 12, fmt.tprintf("last %s", short_span(span)), gfx.pack(u.faint, open))

	// a tick every sixth of the span
	for i in 0 ..= 6 {
		tx := ax1 - (ax1 - ax0) * f32(i) / 6
		gfx.push_rect(r, tx, top - 6, 1, ph - (top - y0) - 6, gfx.pack(u.line, 0.5 * open))
		lbl := "now" if i == 0 else fmt.tprintf("-%s", short_span(span * time.Duration(i) / 6))
		gfx.draw_text(r, f, tx - f32(gfx.text_width(f, lbl)) / 2, top - f32(f.cell_h) - 10, lbl, gfx.pack(u.faint, open))
	}
	gfx.flush_rects(r, .Solid)
	// bars sweep in from the right as the panel opens
	reveal := ax1 - (ax1 - ax0) * open
	for ws, row in app.spaces {
		y := top + f32(row) * lh
		if y + lh > y0 + ph - 10 do break
		acc := accent(u, ws.id)
		if row % 2 == 0 do gfx.push_rect(r, x0 + 1, y - 3, pw - 2, lh, gfx.pack(u.head, open))
		bar :: proc(r: ^gfx.Renderer, from, to, reveal, ax0, y, hgt: f32, color: u32) {
			a, b := max(from, ax0, reveal), max(to, ax0, reveal)
			if b - a < 0 do return
			gfx.push_rect(r, a, y, max(b - a, 2), hgt, color)
		}
		bh := lh - 10
		for e in ws.history {
			a := at(e.started, now, span, ax0, ax1)
			b := at(time.time_add(e.started, e.duration), now, span, ax0, ax1)
			if b < ax0 do continue
			c := u.green if e.exit == 0 else u.red
			if e.command == "agent turn" do c = acc
			bar(r, a, b, reveal, ax0, y + 2, bh, gfx.pack(c, open))
		}
		// what is running right now grows toward the right edge
		if t := ws.tabs[ws.cur]; t != nil && t.focus != nil {
			p := t.focus.pane
			started := time.Time{}
			if p.vt.shell.state == .Running do started = p.cmd_time
			if ws.agent_at == .Working do started = ws.turn_time
			if started != {} {
				bar(r, at(started, now, span, ax0, ax1), ax1, reveal, ax0, y + 2, bh, gfx.pack(u.blue, open))
			}
		}
		gfx.flush_rects(r, .Solid)
		gfx.draw_text(r, f, x0 + 18, y + 2, string(ws.name[:]), gfx.pack(acc, open), ax0 - 12)
	}
	gfx.flush_glyphs(r, f)
}

short_span :: proc(d: time.Duration) -> string {
	m := int(d / time.Minute)
	if m < 60 do return fmt.tprintf("%dm", m)
	if m % 60 == 0 do return fmt.tprintf("%dh", m / 60)
	return fmt.tprintf("%dh%02d", m / 60, m % 60)
}
