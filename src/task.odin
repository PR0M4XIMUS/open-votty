package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "term"

Task_State :: enum u8 {
	Open,
	Claimed,
	Done,
	Failed,
}

TASK_WORDS :: [Task_State]string {
	.Open    = "open",
	.Claimed = "claimed",
	.Done    = "done",
	.Failed  = "failed",
}

Task :: struct {
	id:     int,
	text:   string,
	tag:    string, // tagged tasks go to idle agent nodes with the tag; the rest wait for claim
	after:  [dynamic]int,
	state:  Task_State,
	node:   int,
	result: string,
}

task_of :: proc(app: ^App, id: int) -> ^Task {
	for &t in app.tasks do if t.id == id do return &t
	return nil
}

task_free :: proc(t: ^Task) {
	delete(t.text)
	delete(t.tag)
	delete(t.after)
	delete(t.result)
}

tasks_free :: proc(app: ^App) {
	for &t in app.tasks do task_free(&t)
	delete(app.tasks)
}

task_add :: proc(app: ^App, id: int, text, tag: string, after: []int) -> ^Task {
	app.task_seq = max(app.task_seq, id)
	t := Task{id = id, text = strings.clone(text), tag = strings.clone(tag)}
	append(&t.after, ..after)
	append(&app.tasks, t)
	return &app.tasks[len(app.tasks) - 1]
}

@(private = "file")
task_ready :: proc(app: ^App, t: ^Task) -> bool {
	if t.state != .Open do return false
	for a in t.after {
		if dep := task_of(app, a); dep != nil && dep.state != .Done do return false
	}
	return true
}

// mirrors a task on the board so the overview and every subscriber see it
@(private = "file")
task_show :: proc(app: ^App, t: ^Task) {
	words := TASK_WORDS
	key := fmt.tprintf("task %d", t.id)
	text := fmt.tprintf("[%s] %s", words[t.state], t.text)
	if ws := space_of(app, t.node); ws != nil && t.state != .Open do text = fmt.tprintf("%s · %s", text, string(ws.name[:]))
	if t.result != "" do text = fmt.tprintf("%s → %s", text, t.result)
	board_set(app, key, text, t.node)
	emit_board(app, key, text)
}

@(private = "file")
task_set :: proc(app: ^App, t: ^Task, st: Task_State, node: int, result := "") {
	t.state, t.node = st, node
	if result != "" {
		delete(t.result)
		t.result = strings.clone(result)
	}
	task_show(app, t)
	app.dirty = true
}

@(private = "file")
holds_task :: proc(app: ^App, ws: ^Workspace) -> bool {
	for t in app.tasks do if t.state == .Claimed && t.node == ws.id do return true
	return false
}

@(private = "file")
next_task :: proc(app: ^App, ws: ^Workspace, tagged_only: bool) -> ^Task {
	for &t in app.tasks {
		if !task_ready(app, &t) do continue
		if t.tag == "" ? !tagged_only : has_tag(ws, t.tag) do return &t
	}
	return nil
}

@(private = "file")
task_prompt :: proc(t: ^Task) -> string {
	return fmt.tprintf("Task %d: %s\n\nWhen it is finished run `votty ctl task done %d --result \"<one line>\"` (or `task fail`).", t.id, t.text, t.id)
}

// hands ready tagged tasks to idle agent nodes and reopens tasks whose node went away
task_dispatch :: proc(app: ^App) {
	if len(app.tasks) == 0 do return
	for &t in app.tasks do if t.state == .Claimed && space_of(app, t.node) == nil do task_set(app, &t, .Open, 0)
	working := 0
	for ws in app.spaces do if ws.agent && ws.agent_at == .Working do working += 1
	for ws in app.spaces {
		if app.cfg.max_agents > 0 && working >= app.cfg.max_agents do return
		if !ws.agent || ws.agent_at != .Idle || ws.attention || over_budget(ws) || holds_task(app, ws) do continue
		t := next_task(app, ws, true)
		if t == nil do continue
		tab := ws.tabs[ws.cur]
		if tab == nil || tab.focus == nil do continue
		out := make([dynamic]u8, context.temp_allocator)
		term.encode_paste(tab.focus.pane.vt, task_prompt(t), &out)
		append(&out, '\r')
		node_input(app, ws, out[:])
		ws.agent_at = .Working
		working += 1
		task_set(app, t, .Claimed, ws.id)
		set_note(ws, fmt.tprintf("task %d", t.id))
		flight(app, t.text, ws.id)
		emit_event(app, "task", ws, t.text)
	}
}

@(private = "file")
task_arg :: proc(app: ^App, s: string) -> ^Task {
	id, ok := strconv.parse_int(s, 10)
	return task_of(app, id) if ok else nil
}

// task add TEXT [--tag T] [--after 1,2] | list | claim NODE | done|fail ID [--result TEXT] | rm ID
task_command :: proc(app: ^App, args: ^[dynamic]string, as_json: bool) -> Ctl_Result {
	usage :: "usage: task add TEXT [--tag T] [--after ID,ID] | list | claim NODE | done|fail ID [--result TEXT] | rm ID"
	if len(args) < 1 do return {ok = false, body = usage}
	tag, _ := option(args, "--tag")
	after_s, _ := option(args, "--after")
	result, _ := option(args, "--result")
	rest := args[1:]
	switch args[0] {
	case "add":
		if len(rest) < 1 do return {ok = false, body = usage}
		after := make([dynamic]int, context.temp_allocator)
		for part in strings.split(after_s, ",", context.temp_allocator) {
			if strings.trim_space(part) == "" do continue
			id, ok := strconv.parse_int(strings.trim_space(part), 10)
			if !ok || task_of(app, id) == nil do return {ok = false, body = fmt.tprintf("no task %q", part)}
			append(&after, id)
		}
		t := task_add(app, app.task_seq + 1, strings.join(rest, " ", context.temp_allocator), tag, after[:])
		task_show(app, t)
		return {ok = true, body = fmt.tprintf("%d", t.id)}
	case "list":
		words := TASK_WORDS
		if as_json {
			Entry :: struct {
				id:     int `json:"id"`,
				text:   string `json:"text"`,
				tag:    string `json:"tag"`,
				after:  []int `json:"after"`,
				state:  string `json:"state"`,
				node:   int `json:"node"`,
				result: string `json:"result"`,
			}
			out := make([]Entry, len(app.tasks), context.temp_allocator)
			for t, i in app.tasks do out[i] = {t.id, t.text, t.tag, t.after[:], words[t.state], t.node, t.result}
			return {ok = true, body = to_json(out)}
		}
		sb := strings.builder_make(context.temp_allocator)
		for t in app.tasks do fmt.sbprintf(&sb, "%d\t%s\t%s\t%d\t%s\n", t.id, words[t.state], t.tag, t.node, t.text)
		return {ok = true, body = strings.to_string(sb)}
	case "claim":
		if len(rest) < 1 do return {ok = false, body = "usage: task claim NODE"}
		ws := node_arg(app, rest[0])
		if ws == nil do return {ok = false, body = "no such node"}
		t := next_task(app, ws, false)
		if t == nil do return {ok = false, body = "no task ready"}
		task_set(app, t, .Claimed, ws.id)
		emit_event(app, "task", ws, t.text)
		return {ok = true, body = fmt.tprintf("%d\t%s", t.id, t.text)}
	case "done", "fail", "rm":
		if len(rest) < 1 do return {ok = false, body = usage}
		t := task_arg(app, rest[0])
		if t == nil do return {ok = false, body = fmt.tprintf("no task %q", rest[0])}
		if args[0] == "rm" {
			key := fmt.tprintf("task %d", t.id)
			board_remove(app, key)
			emit_board(app, key, "")
			for &x, i in app.tasks do if x.id == t.id {
				task_free(&x)
				ordered_remove(&app.tasks, i)
				break
			}
			return {ok = true}
		}
		if result == "" && len(rest) > 1 do result = strings.join(rest[1:], " ", context.temp_allocator)
		task_set(app, t, .Done if args[0] == "done" else .Failed, t.node, result)
		if ws := space_of(app, t.node); ws != nil do emit_event(app, fmt.tprintf("task_%s", args[0]), ws, t.text)
		return {ok = true}
	}
	return {ok = false, body = usage}
}
