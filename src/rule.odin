package main

import "core:fmt"
import "core:strconv"
import "core:strings"

// on EVENT TARGET: run a ctl command when TARGET (a node, @tag or *) emits EVENT;
// ok and failed match finished or exited commands by their exit status
Rule :: struct {
	id:     int,
	event:  string,
	target: string,
	action: []string, // ctl fields; {node} {name} {text} {exit} {last} are filled in
	max:    int, // the rule turns off after firing this often; 0 never
	fired:  int,
}

Rule_Fire :: struct {
	rule: int,
	node: int,
	text: string,
	exit: int,
	last: string,
}

RULE_REFUSED :: [?]string{"ask", "wait", "events", "run", "on", "up"}

rule_free :: proc(r: ^Rule) {
	delete(r.event)
	delete(r.target)
	for a in r.action do delete(a)
	delete(r.action)
}

rules_free :: proc(app: ^App) {
	for &r in app.rules do rule_free(&r)
	delete(app.rules)
	for f in app.rule_queue {
		delete(f.text)
		delete(f.last)
	}
	delete(app.rule_queue)
}

// checks an action and stores the rule; the error explains a zero id
rule_add :: proc(app: ^App, id: int, event, target: string, action: []string, max_fires: int) -> (int, string) {
	if len(action) == 0 do return 0, "a rule needs a ctl command to run"
	for r in RULE_REFUSED do if action[0] == r do return 0, fmt.tprintf("%s cannot run from a rule", r)
	for a in action do if a == "--wait" do return 0, "--wait cannot run from a rule"
	rid := id if id > 0 else app.rule_seq + 1
	app.rule_seq = max(app.rule_seq, rid)
	r := Rule{id = rid, event = strings.clone(event), target = strings.clone(target), max = max_fires}
	r.action = make([]string, len(action))
	for a, i in action do r.action[i] = strings.clone(a)
	append(&app.rules, r)
	return rid, ""
}

@(private = "file")
rule_matches :: proc(app: ^App, r: ^Rule, kind: string, ws: ^Workspace) -> bool {
	switch r.event {
	case "ok", "failed":
		if kind != "finished" && kind != "exited" do return false
		if (ws.exit_code == 0) != (r.event == "ok") do return false
	case:
		if r.event != kind do return false
	}
	switch {
	case r.target == "*":
		return true
	case strings.has_prefix(r.target, "@"):
		return has_tag(ws, r.target[1:])
	}
	return node_arg(app, r.target) == ws
}

// queues the rules an event triggers; they run from the main loop, never inside the event
rules_notice :: proc(app: ^App, kind: string, ws: ^Workspace, text: string) {
	for &r in app.rules {
		if r.max > 0 && r.fired >= r.max do continue
		if !rule_matches(app, &r, kind, ws) do continue
		last := ""
		for a in r.action do if strings.contains(a, "{last}") do last = node_output(ws)
		append(&app.rule_queue, Rule_Fire{r.id, ws.id, strings.clone(text), ws.exit_code, strings.clone(last)})
	}
}

rules_run :: proc(app: ^App) {
	if len(app.rule_queue) == 0 do return
	queue := app.rule_queue
	app.rule_queue = {}
	defer {
		for f in queue {
			delete(f.text)
			delete(f.last)
		}
		delete(queue)
	}
	for f in queue {
		r: ^Rule
		for &x in app.rules do if x.id == f.rule do r = &x
		ws := space_of(app, f.node)
		if r == nil || ws == nil || (r.max > 0 && r.fired >= r.max) do continue
		r.fired += 1
		fields := make([]string, len(r.action), context.temp_allocator)
		for a, i in r.action {
			s := a
			s, _ = strings.replace_all(s, "{node}", fmt.tprintf("%d", ws.id), context.temp_allocator)
			s, _ = strings.replace_all(s, "{name}", string(ws.name[:]), context.temp_allocator)
			s, _ = strings.replace_all(s, "{exit}", fmt.tprintf("%d", f.exit), context.temp_allocator)
			s, _ = strings.replace_all(s, "{text}", f.text, context.temp_allocator)
			s, _ = strings.replace_all(s, "{last}", f.last, context.temp_allocator)
			fields[i] = s
		}
		res := ctl_handle(app, fields)
		if !res.ok do set_note(ws, fmt.tprintf("rule %d: %s", r.id, res.body))
	}
}

// on EVENT TARGET [--max N] -- COMMAND... | rules | off ID
rule_command :: proc(app: ^App, verb: string, args: ^[dynamic]string, as_json: bool) -> Ctl_Result {
	switch verb {
	case "on":
		max_s, has_max := option(args, "--max")
		max_fires := 0
		if has_max {
			n, ok := strconv.parse_int(max_s, 10)
			if !ok || n < 1 do return {ok = false, body = "bad --max"}
			max_fires = n
		}
		sep := -1
		for a, i in args do if a == "--" {
			sep = i
			break
		}
		if sep != 2 do return {ok = false, body = "usage: on EVENT NODE|@TAG|* [--max N] -- COMMAND..."}
		id, err := rule_add(app, 0, args[0], args[1], args[3:], max_fires)
		if id == 0 do return {ok = false, body = err}
		return {ok = true, body = fmt.tprintf("%d", id)}
	case "off":
		if len(args) < 1 do return {ok = false, body = "usage: off ID"}
		id, _ := strconv.parse_int(args[0], 10)
		for &r, i in app.rules do if r.id == id {
			rule_free(&r)
			ordered_remove(&app.rules, i)
			return {ok = true}
		}
		return {ok = false, body = fmt.tprintf("no rule %q", args[0])}
	}
	if as_json {
		Entry :: struct {
			id:     int `json:"id"`,
			event:  string `json:"event"`,
			target: string `json:"target"`,
			action: []string `json:"action"`,
			max:    int `json:"max"`,
			fired:  int `json:"fired"`,
		}
		out := make([]Entry, len(app.rules), context.temp_allocator)
		for r, i in app.rules do out[i] = {r.id, r.event, r.target, r.action, r.max, r.fired}
		return {ok = true, body = to_json(out)}
	}
	sb := strings.builder_make(context.temp_allocator)
	for r in app.rules {
		limit := fmt.tprintf("%d/%d", r.fired, r.max) if r.max > 0 else fmt.tprintf("%d", r.fired)
		fmt.sbprintf(&sb, "%d\t%s\t%s\t%s\t%s\n", r.id, r.event, r.target, limit, strings.join(r.action, " ", context.temp_allocator))
	}
	return {ok = true, body = strings.to_string(sb)}
}
