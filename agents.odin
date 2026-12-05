package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/linux"

AGENTS_BEGIN :: "<!-- votty:begin -->"
AGENTS_END :: "<!-- votty:end -->"

// what `votty ctl init` writes, so coding agents know how to use the terminal they run in
AGENTS_DOC :: `<!-- votty:begin -->
## Working inside votty

You are running in **votty**, a terminal organised as a graph of *nodes*. Each node is a
workspace with its own tabs, split panes and shells. The user watches all nodes at once
on an overview canvas (Ctrl+Shift+Space) that shows a live picture of every node, its
status, and arrows between related nodes. You can drive all of this with ` + "`votty ctl`" + `.

### The model

- **Node**: a workspace with a stable id and a name. Address nodes by id or by name;
  ` + "`self`" + ` is the node you are running in (from ` + "`$VOTTY_NODE`" + `).
- **Status** of a node, as shown to the user and returned by ` + "`list`/`status`" + `:
  ` + "`running`" + ` (a command is executing), ` + "`done`" + ` / ` + "`failed`" + ` (the last command exited 0 / non zero),
  ` + "`waiting`" + ` (something needs the user: a bell, a notification, or ` + "`notify`" + `), ` + "`idle`" + `.
  Commands are tracked through shell integration (bash, zsh and fish report every
  command and its exit code) or, for nodes started with a command, by that process exiting.
- **Edges** between nodes: ` + "`pipe`" + ` sends the source's selection or last command output into
  the target as a paste (without pressing Enter); ` + "`after`" + ` runs a command in the target when
  a command in the source succeeds; ` + "`pipe-fail`" + ` pastes the source's output into the target and
  submits it when a command in the source fails.
- **Rules** react to events: ` + "`votty ctl on failed tests -- notify self \"tests broke\"`" + `.
- **Worktrees**: a node can get its own ` + "`git worktree`" + ` and branch, so parallel agents never
  edit the same checkout.

### Running commands where the user can see them

The user wants to watch what you run. Prefer

` + "```" + `
votty run -- <command> [args...]
` + "```" + `

over running a command directly. It runs the command in your node's *runs* node (a tab per
command, kept with its result), streams the output back to you as it happens, and exits with
the command's own status, so it is a drop-in replacement. Terminal colors are stripped from
what you receive. If you are interrupted or time out, the command is stopped too.

Nodes started as agents (` + "`votty ctl new --agent`" + ` or ` + "`agent`" + ` in a team file) do this for you:
their ` + "`$SHELL`" + ` is votty's shim, so every ` + "`$SHELL -c`" + ` your tools run already shows up in the
runs node. In such a node you do not need ` + "`votty run`" + ` at all.

### Commands

| command | what it does |
|---|---|
| ` + "`votty run [--node NAME] [--title T] -- CMD...`" + ` | run a command visibly in a runs node and mirror its output and exit status |
| ` + "`votty ctl list [--json]`" + ` | every node: id, name, status, exit, program, branch, cwd, note |
| ` + "`votty ctl status NODE [--json]`" + ` | one node; json adds idle_ms, duration_ms and a read cursor |
| ` + "`votty ctl new [--name N] [--cwd D] [--bg] [--worktree [BRANCH]] [-- CMD...]`" + ` | open a node, prints its id |
| ` + "`votty ctl send NODE TEXT [--enter] [--wait]`" + ` | type into a node; ` + "`--wait`" + ` returns when that command finishes and exits with its status |
| ` + "`votty ctl paste NODE TEXT`" + ` | bracketed paste (safe for multi-line text) |
| ` + "`votty ctl read NODE --last`" + ` | only the output of the last finished command |
| ` + "`votty ctl read NODE --lines N`" + ` | the last N lines up to the cursor |
| ` + "`votty ctl read NODE --since CURSOR --json`" + ` | lines produced after a cursor, plus the next cursor |
| ` + "`votty ctl wait NODE [--idle S] [--timeout S]`" + ` | until the next command finishes, or the node is quiet for S seconds |
| ` + "`votty ctl notify NODE TEXT`" + ` | mark a node as waiting for the user, with a message |
| ` + "`votty ctl ask NODE QUESTION [--options A,B,C] [--timeout S]`" + ` | block until the user answers; prints the answer (non zero exit on timeout) |
| ` + "`votty ctl answer NODE TEXT|N`" + ` | answer another node's pending question |
| ` + "`votty ctl history NODE [--limit N] [--json]`" + ` | commands the node ran, with start time, duration and exit code |
| ` + "`votty ctl watch NODE [--quiet 10m] [--max 30m] [--repeat 3] [--tokens N] [--off]`" + ` | flag the node as stuck when it is busy but silent, a command runs too long, the same command keeps failing, or its agent goes over a token budget (its tools are refused from then on) |
| ` + "`votty ctl review NODE [--base BRANCH]`" + ` | open a node paging the node's changes since it left BRANCH |
| ` + "`votty ctl snapshot NODE FILE.png`" + ` | save a picture of the node; useful when a TUI or image is easier to see than to read |
| ` + "`votty ctl screenshot FILE.png`" + ` | save a picture of the whole window as the user sees it, overview included |
| ` + "`votty ctl tag NODE TAG...` / `untag`" + ` | group nodes; ` + "`@TAG`" + ` addresses all of them in send, paste and notify |
| ` + "`votty ctl board set KEY TEXT` / `get KEY` / `rm KEY` / `list`" + ` | a shared board for plans and decisions, shown on the overview |
| ` + "`votty ctl link FROM TO pipe|pipe-fail` / `link FROM TO after CMD` / `unlink FROM [TO]`" + ` | manage edges |
| ` + "`votty ctl on EVENT NODE|@TAG|* [--max N] -- COMMAND...`" + ` | run a ctl command on an event; ` + "`ok`/`failed`" + ` match finished commands; ` + "`{node} {name} {text} {exit} {last}`" + ` are filled in |
| ` + "`votty ctl rules` / `off ID`" + ` | list or drop rules |
| ` + "`votty ctl up FILE`" + ` | create the nodes and links a team file describes (idempotent) |
| ` + "`votty ctl events`" + ` | stream one JSON line per event: opened, started, finished, exited, run, notify, attention, ask, answered, stuck, board, closed |
| ` + "`votty ctl config get KEY` / `set KEY VALUE [--save]` / `list` / `check`" + ` | read or change terminal settings live; change them only when the user asks |
| ` + "`votty ctl task add TEXT [--tag T] [--after ID,ID]`" + ` | queue a task; a tagged task is pasted into the next idle agent node with that tag |
| ` + "`votty ctl task list` / `claim NODE` / `done ID [--result T]` / `fail ID` / `rm ID`" + ` | follow, take and close tasks; run ` + "`task done`" + ` when you finish one you were given |
| ` + "`votty ctl merge NODE [--into BRANCH] [--keep]`" + ` | after the user approves, merge the node's worktree branch, close the node and drop the worktree |
| ` + "`votty ctl checkpoints NODE` / `checkpoint NODE [LABEL]` / `rollback NODE N`" + ` | snapshots of the working tree, taken after every agent turn; rollback is itself undoable |
| ` + "`votty ctl hooks [FILE]`" + ` | install Claude Code hooks so a node shows when its agent works, waits or finished a turn |
| ` + "`votty ctl rename|focus|close NODE`, `overview`" + ` | housekeeping |

The same commands are typed MCP tools through ` + "`votty mcp`" + ` (` + "`claude mcp add votty -- votty mcp`" + `).
Use ` + "`TEXT -`" + ` with send or paste to read the text from stdin. All commands exit non zero on
failure and print the reason.

### How to work well here

1. **Keep your own terminal free.** Run builds, test suites, servers and anything long in
   their own node, then come back for the result:
   ` + "`votty ctl new --bg --name tests`" + ` once, then
   ` + "`votty ctl send tests 'make test' --enter --wait && votty ctl read tests --last`" + `.
2. **Read narrowly.** Prefer ` + "`read --last`" + ` (one command's output) or ` + "`read --since`" + ` (only new
   lines) over reading whole screens. For a long running server, remember the cursor from
   ` + "`status NODE --json`" + ` and later ask ` + "`read NODE --since CURSOR --json`" + ` for what is new.
3. **Ask instead of guessing.** For a decision, run
   ` + "`votty ctl ask self \"<question>\" --options yes,no`" + ` and act on what it prints. The user
   sees the question on your node and answers with one key. Use ` + "`notify self`" + ` when you only
   need attention and will stop anyway.
4. **Parallel work gets worktrees.** For independent tasks, open a node per task with
   ` + "`--worktree <branch>`" + ` and give each its own agent or command. Merge through git, never by
   editing another node's checkout.
5. **Interactive programs are fine.** Start a REPL or TUI in its own node, drive it with
   ` + "`send`" + ` (use ` + "`--enter`" + ` to submit) and observe it with ` + "`read`" + `. Use
   ` + "`wait --idle 2`" + ` to let it settle when there is no shell prompt to wait for.
6. **Do not type into nodes you did not create** unless the user asked; other nodes may be
   the user's own shells or other agents mid-task. ` + "`list`" + ` shows what each node runs.
7. **Share state on the board, not in chat logs.** Put the plan, decisions and hand-offs in
   ` + "`votty ctl board set`" + ` so every node and the user see the same thing.
8. **Check before you claim.** ` + "`history self --json`" + ` lists what actually ran and how it exited;
   ` + "`status NODE --json`" + ` includes the branch's changes (files, insertions, deletions).

### Team files

A team file sets up a whole workflow with one ` + "`votty ctl up team.votty`" + `:

` + "```" + `
# node NAME [cwd=DIR] [worktree[=BRANCH]] [agent] [tag=A,B] [watch=10m] [max=30m] [repeat=3] [tokens=N] [-- COMMAND...]
node planner
node backend  worktree=feat/api  agent tag=workers watch=10m repeat=3 -- claude
node frontend worktree=feat/ui   agent tag=workers watch=10m repeat=3 -- claude
node tests    cwd=.
node server   cwd=. -- make run
# link FROM TO pipe | pipe-fail | after COMMAND...
link backend  tests after make test
link frontend tests after make test
link tests    planner pipe
# on EVENT NODE|@TAG|* [max=N] COMMAND...
on stuck @workers notify planner "{name} is stuck: {text}"
on failed tests max=5 paste backend "tests failed: {last}" --enter
focus planner
` + "```" + `

Paths are relative to the team file. Running ` + "`up`" + ` again reuses nodes that already exist.

### Patterns

- **Orchestrator and workers**: one agent splits the task, opens a worktree node per part,
  starts a worker agent in each, follows ` + "`votty ctl events`" + ` and reviews finished branches.
- **Test gate**: ` + "`link worker tests after make test`" + ` makes every successful worker command
  start the test suite; ` + "`wait tests`" + ` gives the verdict.
- **Reviewer**: ` + "`link coder reviewer pipe`" + `, then the coder (or the user, Ctrl+Shift+S) sends
  its diff or output straight into the reviewer's prompt.
- **Babysitter**: a script loops on ` + "`votty ctl events`" + ` and calls ` + "`notify`" + ` or restarts a node
  when something fails; ` + "`stuck`" + ` events come from watched nodes.
- **Approval gate**: before anything irreversible (deploys, migrations, force pushes) the agent
  runs ` + "`votty ctl ask self ...`" + ` and only proceeds on the expected answer.
- **Review before merge**: when a worker finishes, ` + "`votty ctl review worker`" + ` opens its diff for
  the user; a reviewer agent can read the same with ` + "`read --lines`" + `.
- **Broadcast**: ` + "`votty ctl send @workers 'git pull --rebase' --enter`" + ` keeps every worker current.
<!-- votty:end -->
`

// writes the votty section to the end of AGENTS.md, replacing an earlier one
agents_init :: proc(args: []string) -> int {
	path := args[0] if len(args) > 0 else "AGENTS.md"
	old, _ := os.read_entire_file(path, context.temp_allocator)
	text := string(old)
	sb := strings.builder_make(context.temp_allocator)
	a := strings.index(text, AGENTS_BEGIN)
	b := strings.index(text, AGENTS_END)
	action := "added votty section to"
	if a >= 0 && b > a {
		strings.write_string(&sb, text[:a])
		strings.write_string(&sb, AGENTS_DOC)
		after := text[b + len(AGENTS_END):]
		strings.write_string(&sb, strings.trim_left(after, "\n"))
		action = "updated votty section in"
	} else {
		strings.write_string(&sb, text)
		if len(text) > 0 && !strings.has_suffix(text, "\n") do strings.write_byte(&sb, '\n')
		if len(text) > 0 do strings.write_byte(&sb, '\n')
		strings.write_string(&sb, AGENTS_DOC)
	}
	if os.write_entire_file(path, transmute([]u8)strings.to_string(sb)) != nil {
		fmt.eprintln("votty ctl: cannot write", path)
		return 1
	}
	fmt.println(action, path)
	return 0
}

HOOK_EVENTS :: [?]string{"SessionStart", "UserPromptSubmit", "PreToolUse", "Notification", "Stop", "SessionEnd"}

self_exe :: proc() -> string {
	buf: [4096]u8
	n, err := linux.readlink("/proc/self/exe", buf[:])
	if err != nil || n <= 0 do return "votty"
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
is_votty_group :: proc(g: json.Value) -> bool {
	obj, _ := g.(json.Object)
	list, _ := obj["hooks"].(json.Array)
	for h in list {
		ho, _ := h.(json.Object)
		cmd, _ := ho["command"].(json.String)
		if strings.contains(cmd, " ctl hook ") do return true
	}
	return false
}

// adds Claude Code hooks that report the agent's state to its node, replacing earlier ones
hooks_install :: proc(args: []string) -> int {
	path := args[0] if len(args) > 0 else ".claude/settings.local.json"
	root := make(json.Object, context.temp_allocator)
	if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.trim_space(string(data)) != "" {
		v, perr := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
		obj, ok := v.(json.Object)
		if perr != nil || !ok {
			fmt.eprintln("votty ctl: not a json object:", path)
			return 1
		}
		root = obj
	}
	hooks, _ := root["hooks"].(json.Object)
	if hooks == nil do hooks = make(json.Object, context.temp_allocator)
	exe := self_exe()
	for ev in HOOK_EVENTS {
		groups := make(json.Array, context.temp_allocator)
		if old, ok := hooks[ev].(json.Array); ok do for g in old do if !is_votty_group(g) do append(&groups, g)
		h := make(json.Object, context.temp_allocator)
		h["type"] = json.String("command")
		h["command"] = json.String(fmt.tprintf("%s ctl hook %s", exe, ev))
		list := make(json.Array, context.temp_allocator)
		append(&list, h)
		g := make(json.Object, context.temp_allocator)
		g["hooks"] = list
		append(&groups, g)
		hooks[ev] = groups
	}
	root["hooks"] = hooks
	data, merr := json.marshal(json.Value(root), {pretty = true, use_spaces = true, spaces = 2}, context.temp_allocator)
	if merr != nil {
		fmt.eprintln("votty ctl: cannot encode settings")
		return 1
	}
	os.make_directory_all(filepath.dir(path))
	if os.write_entire_file(path, data) != nil {
		fmt.eprintln("votty ctl: cannot write", path)
		return 1
	}
	fmt.println("added votty hooks to", path)
	return 0
}

// votty ctl hook EVENT: what a Claude Code hook runs; it never fails the agent
hook_client :: proc(args: []string) -> int {
	node := os.get_env("VOTTY_NODE", context.temp_allocator)
	if len(args) < 1 || node == "" do return 0
	data, _ := os.read_entire_file(os.stdin, context.temp_allocator)
	v, _ := json.parse(data, parse_integers = true, allocator = context.temp_allocator)
	in_obj, _ := v.(json.Object)
	text: json.String
	switch args[0] {
	case "PreToolUse":
		text, _ = in_obj["tool_name"].(json.String)
	case "Notification":
		text, _ = in_obj["message"].(json.String)
	}
	if args[0] == "Stop" {
		path, _ := in_obj["transcript_path"].(json.String)
		text = json.String(fmt.tprintf("%d", transcript_tokens(string(path))))
	}
	ok, body := ctl_call({"agent", node, args[0], string(text)})
	// exit 2 makes Claude Code refuse the tool and show the agent why
	if !ok && args[0] == "PreToolUse" && strings.has_prefix(body, "token budget") {
		fmt.eprintln(body)
		return 2
	}
	return 0
}

// tokens a Claude Code session used: input, output and cache writes, once per message
@(private = "file")
transcript_tokens :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return 0
	seen := make(map[string]bool, allocator = context.temp_allocator)
	total := 0
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		if !strings.contains(line, `"usage"`) do continue
		v, perr := json.parse_string(line, parse_integers = true, allocator = context.temp_allocator)
		if perr != nil do continue
		msg, _ := v.(json.Object)["message"].(json.Object)
		usage, _ := msg["usage"].(json.Object)
		id, _ := msg["id"].(json.String)
		if usage == nil || seen[id] do continue
		seen[id] = true
		for k in ([]string{"input_tokens", "output_tokens", "cache_creation_input_tokens"}) {
			n, _ := usage[k].(json.Integer)
			total += int(n)
		}
	}
	return total
}
