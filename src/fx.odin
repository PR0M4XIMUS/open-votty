package main

import "gfx"
import "core:math"
import "core:strings"
import "core:time"
import "vendor:glfw"

// colors for votty's own chrome, taken from the terminal theme so they follow it
Ui :: struct {
	dark:                                    bool,
	bg, fg, canvas, card, head, line:        u32,
	dim, faint:                              u32,
	red, green, yellow, blue, magenta, cyan: u32,
}

mix :: proc(a, b: u32, t: f32) -> u32 {
	out: u32
	for sh in ([3]u32{16, 8, 0}) {
		x, y := f32((a >> sh) & 0xff), f32((b >> sh) & 0xff)
		out |= u32(clamp(x + (y - x) * t, 0, 255)) << sh
	}
	return out
}

luma :: proc(c: u32) -> f32 {
	return (0.2126 * f32((c >> 16) & 0xff) + 0.7152 * f32((c >> 8) & 0xff) + 0.0722 * f32(c & 0xff)) / 255
}

ui :: proc(app: ^App) -> (u: Ui) {
	th := theme_of(&app.cfg)
	u.bg, u.fg = th.bg, th.fg
	u.dark = luma(th.bg) < 0.5
	base := 9 if u.dark else 1
	u.red, u.green, u.yellow = th.palette[base], th.palette[base + 1], th.palette[base + 2]
	u.blue, u.magenta, u.cyan = th.palette[base + 3], th.palette[base + 4], th.palette[base + 5]
	u.canvas = mix(th.bg, 0x000000, 0.25) if u.dark else mix(th.bg, th.fg, 0.05)
	u.card = mix(th.bg, th.fg, 0.04)
	u.head = mix(th.bg, th.fg, 0.09)
	u.line = mix(th.bg, th.fg, 0.2)
	u.faint = mix(th.bg, th.fg, 0.38)
	u.dim = mix(th.bg, th.fg, 0.6)
	return
}

// every node gets its own color, used for its header, tags and what flows out of it
accent :: proc(u: Ui, id: int) -> u32 {
	list := [6]u32{u.blue, u.magenta, u.cyan, u.green, u.yellow, u.red}
	return list[max(id - 1, 0) % 6]
}

status_color :: proc(u: Ui, st: Node_Status) -> u32 {
	switch st {
	case .Running:
		return u.blue
	case .Done:
		return u.green
	case .Failed:
		return u.red
	case .Waiting:
		return u.yellow
	case .Idle:
	}
	return u.line
}

ease_out :: proc(t: f32) -> f32 {
	x := clamp(t, 0, 1)
	return 1 - (1 - x) * (1 - x) * (1 - x)
}

ease_in_out :: proc(t: f32) -> f32 {
	x := clamp(t, 0, 1)
	return 4 * x * x * x if x < 0.5 else 1 - math.pow(-2 * x + 2, 3) / 2
}

ACT_N :: 48
ACT_SEC :: 10

Node_Fx :: struct {
	color:   [3]f32, // the border color easing toward the status color
	seen:    Node_Status,
	changed: f64, // when the status last changed
	born:    f64,
	sel:     f32, // 0..1 while the selection moves on or off
	hover:   f32,
	ping:    f64, // something arrived from another node
	act:     [ACT_N]u32, // output bytes per ACT_SEC, newest last
	act_at:  i64,
}

Pulse :: struct {
	from, to: int,
	color:    u32,
	t0:       f64,
}

Flight :: struct {
	text: string,
	to:   int,
	t0:   f64,
}

Ghost :: struct {
	pos:    [2]f32,
	name:   string,
	accent: u32,
	t0:     f64,
}

Fx :: struct {
	now:     f64,
	last:    f64,
	pulses:  [dynamic]Pulse,
	flights: [dynamic]Flight,
	ghosts:  [dynamic]Ghost,
	next:    time.Tick, // an ambient frame is due
}

PULSE_TIME :: 0.8
FLIGHT_TIME :: 0.9
GHOST_TIME :: 0.3

fx_free :: proc(app: ^App) {
	for f in app.fx.flights do delete(f.text)
	for g in app.fx.ghosts do delete(g.name)
	delete(app.fx.pulses)
	delete(app.fx.flights)
	delete(app.fx.ghosts)
}

animate :: proc(app: ^App) -> bool {return app.cfg.animations}

fx_now :: proc() -> f64 {return glfw.GetTime()}

// output feeds the node's activity line
activity_add :: proc(ws: ^Workspace, n: int) {
	fx := &ws.fx
	b := i64(fx_now()) / ACT_SEC
	if b != fx.act_at {
		shift := int(min(b - fx.act_at, ACT_N))
		copy(fx.act[:], fx.act[shift:])
		for i in ACT_N - shift ..< ACT_N do fx.act[i] = 0
		fx.act_at = b
	}
	fx.act[ACT_N - 1] += u32(n)
}

// light travelling from one node to another along the edge between them
pulse :: proc(app: ^App, from, to: int, color: u32) {
	if !animate(app) do return
	now := fx_now()
	append(&app.fx.pulses, Pulse{from, to, color, now})
	if ws := space_of(app, to); ws != nil do ws.fx.ping = now + PULSE_TIME
	app.dirty = true
}

flight :: proc(app: ^App, text: string, to: int) {
	if !animate(app) do return
	append(&app.fx.flights, Flight{strings.clone(text), to, fx_now()})
	app.dirty = true
}

ghost :: proc(app: ^App, ws: ^Workspace) {
	if !animate(app) || !app.ov.open do return
	append(&app.fx.ghosts, Ghost{ws.pos, strings.clone(string(ws.name[:])), accent(ui(app), ws.id), fx_now()})
}

// advances every animation; true while something is still moving
fx_tick :: proc(app: ^App) -> (moving: bool) {
	fx := &app.fx
	fx.now = fx_now()
	dt := f32(clamp(fx.now - fx.last, 0, 0.1))
	fx.last = fx.now
	u := ui(app)
	k := 1 - math.exp(-dt * 12) if animate(app) else 1
	for ws in app.spaces {
		f := &ws.fx
		st, _ := space_status(ws)
		if f.born == 0 do f.born = fx.now
		if st != f.seen {
			f.seen = st
			f.changed = fx.now
		}
		c := status_color(u, st)
		goal := [3]f32{f32((c >> 16) & 0xff), f32((c >> 8) & 0xff), f32(c & 0xff)}
		if f.color == {} do f.color = goal
		f.color += (goal - f.color) * k
		sel_goal: f32 = 1 if app.ov.sel == ws else 0
		hov_goal: f32 = 1 if app.ov.hover == ws.id else 0
		f.sel += (sel_goal - f.sel) * k
		f.hover += (hov_goal - f.hover) * k
		d := goal - f.color
		if abs(d.x) + abs(d.y) + abs(d.z) > 2 || abs(sel_goal - f.sel) > 0.01 || abs(hov_goal - f.hover) > 0.01 do moving = true
		if fx.now - f.born < 0.4 || fx.now - f.changed < 0.6 || fx.now < f.ping + 0.4 do moving = true
	}
	#reverse for p, i in fx.pulses do if fx.now - p.t0 > PULSE_TIME do unordered_remove(&fx.pulses, i)
	#reverse for f, i in fx.flights do if fx.now - f.t0 > FLIGHT_TIME {
		delete(f.text)
		unordered_remove(&fx.flights, i)
	}
	#reverse for g, i in fx.ghosts do if fx.now - g.t0 > GHOST_TIME {
		delete(g.name)
		unordered_remove(&fx.ghosts, i)
	}
	if len(fx.pulses) > 0 || len(fx.flights) > 0 || len(fx.ghosts) > 0 do moving = true
	if app.ov.open do for e in app.edges do if runs_busy(app, e) do moving = true
	if cam_step(app) do moving = true
	if !animate(app) do moving = false
	return
}

fx_color :: proc(f: ^Node_Fx) -> u32 {
	return u32(f.color.x) << 16 | u32(f.color.y) << 8 | u32(f.color.z)
}

// asks for another frame soon without spinning at the full frame rate
fx_ambient :: proc(app: ^App, fps: f64 = 24) {
	if !animate(app) do return
	at := time.tick_add(time.tick_now(), time.Duration(f64(time.Second) / fps))
	if app.fx.next == {} || time.tick_diff(at, app.fx.next) > 0 do app.fx.next = at
}

Cam :: struct {
	pan:  [2]f32,
	zoom: f32,
}

Cam_Then :: enum u8 {
	None,
	Open, // switch to cam_node when the move ends
	Close, // leave the overview when the move ends
}

// the camera that makes a card's picture cover the window exactly
cam_fill :: proc(app: ^App, ws: ^Workspace) -> Cam {
	fw, _ := glfw.GetFramebufferSize(app.win)
	s := f32(fw) / CARD_W
	return {{-ws.pos.x * s, -ws.pos.y * s - f32(app.f.cell_h + 8)}, s / app.scale}
}

cam_go :: proc(app: ^App, to: Cam, dur: f64, then := Cam_Then.None, node := 0) {
	ov := &app.ov
	if !animate(app) {
		ov.pan, ov.zoom = to.pan, to.zoom
		ov.cam_then, ov.cam_node = then, node
		cam_done(app)
		return
	}
	ov.cam_from = {ov.pan, ov.zoom}
	ov.cam_to = to
	ov.cam_t0 = fx_now()
	ov.cam_dur = dur
	ov.cam_active = true
	ov.cam_then, ov.cam_node = then, node
	app.dirty = true
}

@(private = "file")
cam_done :: proc(app: ^App) {
	ov := &app.ov
	ov.cam_active = false
	then := ov.cam_then
	ov.cam_then = .None
	switch then {
	case .Open:
		ov.open = false
		ov.renaming = false
		if ws := space_of(app, ov.cam_node); ws != nil do switch_space(app, space_index(app, ws))
		layout(app)
	case .Close:
		ov.open = false
		ov.renaming = false
		layout(app)
	case .None:
	}
	app.dirty = true
}

// jumps to the end of a camera move, so a key pressed meanwhile acts on what it leads to
cam_finish :: proc(app: ^App) {
	ov := &app.ov
	if !ov.cam_active do return
	ov.pan, ov.zoom = ov.cam_to.pan, ov.cam_to.zoom
	cam_done(app)
}

// a dragged or zoomed canvas stops a plain camera move
cam_cancel :: proc(app: ^App) {
	if app.ov.cam_then == .None do app.ov.cam_active = false
}

@(private = "file")
cam_step :: proc(app: ^App) -> bool {
	ov := &app.ov
	if !ov.cam_active do return false
	t := f32((app.fx.now - ov.cam_t0) / max(ov.cam_dur, 0.001))
	if t >= 1 {
		ov.pan, ov.zoom = ov.cam_to.pan, ov.cam_to.zoom
		cam_done(app)
		return true
	}
	e := ease_in_out(t)
	fw, fh := glfw.GetFramebufferSize(app.win)
	center := [2]f32{f32(fw), f32(fh)} / 2
	s0, s1 := ov.cam_from.zoom * app.scale, ov.cam_to.zoom * app.scale
	c0, c1 := (center - ov.cam_from.pan) / s0, (center - ov.cam_to.pan) / s1
	// scale moves in log space so zooming feels even, the center follows it
	s := math.exp(math.lerp(math.ln(s0), math.ln(s1), e))
	w := (s - s0) / (s1 - s0) if abs(s1 - s0) > 1e-4 else e
	c := c0 + (c1 - c0) * w
	ov.pan = center - c * s
	ov.zoom = s / app.scale
	return true
}

// a one pixel frame, the way a TUI draws a box
box :: proc(r: ^gfx.Renderer, x, y, w, h: f32, color: u32, t: f32 = 1) {
	gfx.push_rect(r, x, y, w, t, color)
	gfx.push_rect(r, x, y + h - t, w, t, color)
	gfx.push_rect(r, x, y + t, t, h - 2 * t, color)
	gfx.push_rect(r, x + w - t, y + t, t, h - 2 * t, color)
}

SPINNER :: [?]string{"⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"}

spinner :: proc(app: ^App) -> string {
	frames := SPINNER
	if !animate(app) do return "●"
	fx_ambient(app, 10)
	return frames[int(app.fx.now * 10) % len(frames)]
}

// the node's recent output as block characters, newest on the right
spark :: proc(ws: ^Workspace, cells: int) -> string {
	BARS :: [?]string{" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"}
	bars := BARS
	activity_add(ws, 0)
	act := ws.fx.act[ACT_N - min(cells, ACT_N):]
	top: u32 = 1
	for v in act do top = max(top, v)
	sb := strings.builder_make(context.temp_allocator)
	for v in act {
		k := 0 if v == 0 else 1 + int(math.sqrt(f32(v) / f32(top)) * 7.99)
		strings.write_string(&sb, bars[k])
	}
	return strings.to_string(sb)
}
