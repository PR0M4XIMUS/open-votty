package main

import "core:fmt"
import "core:strconv"
import "core:strings"

// builds the nodes and links a team file describes; existing nodes of the same name are reused
team_up :: proc(app: ^App, text: string, base_dir: string) -> Ctl_Result {
	Planned :: struct {
		name:     string,
		cwd:      string,
		worktree: bool,
		branch:   string,
		cmd:      []string,
		watch:    Watch,
		tags:     []string,
		agent:    bool,
	}
	nodes := make([dynamic]Planned, context.temp_allocator)
	links := make([dynamic][]string, context.temp_allocator)
	rules := make([dynamic][]string, context.temp_allocator)
	focus := ""
	rest := text
	n := 0
	for raw in strings.split_lines_iterator(&rest) {
		n += 1
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		f, qok := split_quoted(line)
		if !qok do return fail_line(n, "unbalanced quotes")
		switch f[0] {
		case "node":
			if len(f) < 2 do return fail_line(n, "node needs a name")
			p := Planned{name = f[1]}
			for i := 2; i < len(f); i += 1 {
				w := f[i]
				switch {
				case w == "--":
					p.cmd = f[i + 1:]
					i = len(f)
				case strings.has_prefix(w, "cwd="):
					p.cwd = w[4:]
					if !strings.has_prefix(p.cwd, "/") && !strings.has_prefix(p.cwd, "~") do p.cwd = fmt.tprintf("%s/%s", base_dir, p.cwd)
					if strings.has_prefix(p.cwd, "~") do p.cwd = fmt.tprintf("%s%s", os_home(), p.cwd[1:])
				case strings.has_prefix(w, "watch="), strings.has_prefix(w, "max="):
					eq := strings.index_byte(w, '=')
					d, ok := parse_duration(w[eq + 1:])
					if !ok do return fail_line(n, fmt.tprintf("bad duration %q", w))
					if w[0] == 'w' {p.watch.quiet = d} else {p.watch.max = d}
				case strings.has_prefix(w, "tag="):
					p.tags = strings.split(w[4:], ",", context.temp_allocator)
				case strings.has_prefix(w, "repeat="):
					v, ok := strconv.parse_int(w[7:], 10)
					if !ok do return fail_line(n, fmt.tprintf("bad repeat %q", w))
					p.watch.repeat = v
				case strings.has_prefix(w, "tokens="):
					v, ok := strconv.parse_int(w[7:], 10)
					if !ok do return fail_line(n, fmt.tprintf("bad tokens %q", w))
					p.watch.tokens = v
				case w == "agent":
					p.agent = true
				case w == "worktree":
					p.worktree = true
				case strings.has_prefix(w, "worktree="):
					p.worktree = true
					p.branch = w[9:]
				case:
					return fail_line(n, fmt.tprintf("unknown option %q", w))
				}
			}
			if p.cwd == "" do p.cwd = base_dir
			append(&nodes, p)
		case "link":
			if len(f) < 4 do return fail_line(n, "link FROM TO pipe|pipe-fail|after [COMMAND]")
			append(&links, f[1:])
		case "on":
			if len(f) < 4 do return fail_line(n, "on EVENT NODE|@TAG|* [max=N] COMMAND...")
			append(&rules, f[1:])
		case "focus":
			if len(f) > 1 do focus = f[1]
		case:
			return fail_line(n, fmt.tprintf("unknown line %q", f[0]))
		}
	}
	sb := strings.builder_make(context.temp_allocator)
	// lay new nodes out in rows below what is already on the canvas
	origin: [2]f32
	for ws in app.spaces do origin.y = max(origin.y, ws.pos.y + 380)
	placed := 0
	for p in nodes {
		ws := node_arg(app, p.name)
		if ws == nil {
			made, err := open_node_with(app, p.name, p.cwd, p.worktree, p.branch, p.cmd, false, p.agent)
			if made == nil do return {ok = false, body = fmt.tprintf("%s%s: %s", strings.to_string(sb), p.name, err)}
			made.pos = origin + {f32(placed % 3) * 500, f32(placed / 3) * 380}
			placed += 1
			ws = made
		}
		if p.watch != {} do ws.watch = p.watch
		for t in p.tags do add_tag(ws, t)
		fmt.sbprintf(&sb, "%s\t%d\n", p.name, ws.id)
	}
	for l in links {
		a, b := node_arg(app, l[0]), node_arg(app, l[1])
		if a == nil || b == nil do return {ok = false, body = fmt.tprintf("%sno node for link %s -> %s", strings.to_string(sb), l[0], l[1])}
		kind: Edge_Kind
		switch l[2] {
		case "pipe":
			kind = .Pipe
		case "pipe-fail":
			kind = .Pipe_Fail
		case "after":
			kind = .After
		case:
			return {ok = false, body = fmt.tprintf("%slink kind must be pipe, pipe-fail or after", strings.to_string(sb))}
		}
		add_edge(app, a.id, b.id, kind, strings.join(l[3:], " ", context.temp_allocator))
	}
	outer: for r in rules {
		max_fires := 0
		action := r[2:]
		if strings.has_prefix(action[0], "max=") {
			v, ok := strconv.parse_int(action[0][4:], 10)
			if !ok || v < 1 do return {ok = false, body = fmt.tprintf("%sbad %s", strings.to_string(sb), action[0])}
			max_fires, action = v, action[1:]
		}
		// running up again keeps one copy of each rule
		for &x in app.rules {
			if x.event != r[0] || x.target != r[1] || len(x.action) != len(action) do continue
			same := true
			for a, i in action do if x.action[i] != a do same = false
			if same do continue outer
		}
		if id, err := rule_add(app, 0, r[0], r[1], action, max_fires); id == 0 do return {ok = false, body = fmt.tprintf("%s%s", strings.to_string(sb), err)}
	}
	if ws := node_arg(app, focus); ws != nil do open_node(app, ws)
	layout(app)
	return {ok = true, body = strings.to_string(sb)}
}

@(private = "file")
fail_line :: proc(n: int, msg: string) -> Ctl_Result {
	return {ok = false, body = fmt.tprintf("line %d: %s", n, msg)}
}

// splits on blanks like a shell would for quotes and backslashes, nothing more
split_quoted :: proc(s: string) -> (out: []string, ok: bool) {
	fields := make([dynamic]string, context.temp_allocator)
	sb := strings.builder_make(context.temp_allocator)
	in_field := false
	quote: u8
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch {
		case quote != 0:
			if ch == quote {
				quote = 0
			} else if ch == '\\' && quote == '"' && i + 1 < len(s) {
				i += 1
				strings.write_byte(&sb, s[i])
			} else {
				strings.write_byte(&sb, ch)
			}
		case ch == '"' || ch == '\'':
			quote = ch
			in_field = true
		case ch == '\\' && i + 1 < len(s):
			i += 1
			strings.write_byte(&sb, s[i])
			in_field = true
		case ch == ' ' || ch == '\t':
			if in_field {
				append(&fields, strings.clone(strings.to_string(sb), context.temp_allocator))
				strings.builder_reset(&sb)
				in_field = false
			}
		case:
			strings.write_byte(&sb, ch)
			in_field = true
		}
	}
	if quote != 0 do return nil, false
	if in_field do append(&fields, strings.to_string(sb))
	return fields[:], true
}
