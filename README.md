<p align="center">
  <img src="assets/votty.png" alt="votty" width="320">
</p>

<p align="center">A GPU terminal where every workspace is a node on a canvas, built for running coding agents side by side.</p>

<p align="center">
  <img src="assets/demo.gif" alt="One request to Claude Code: it opens two worker agents on their own worktrees, asks before merging, then serves the site" width="900">
</p>

<p align="center"><sub>A real Claude Code session, sped up: one sentence in, the lead opens two workers on their own worktrees, asks before it merges, and serves the site.</sub></p>

## Why

When several agents work at once, a normal terminal hides most of them. votty shows all of
them on one live overview: which is working, which waits for you, which failed.

You talk to one agent. It does the rest through votty: it opens worker agents on their own
git worktrees, gives tests and servers their own nodes, wires failures back to the worker that
caused them, and asks you before it merges anything.

## How it works

Start `claude` or `codex` in any votty node. votty puts small wrappers for both first on every
pane's `PATH`, so the agent starts knowing votty, with nothing to install per project:

- **Claude Code** gets a plugin: the `votty` skill and hooks that report its state to its node.
- **Codex** gets the same guide as instructions and votty as MCP tools, since its sandbox cannot
  reach the socket. Its state is read off its screen.

The guide tells a lead agent when to split work, how to start and follow workers, and to ask
before merges. Read only votty commands run without a permission prompt; anything that types
into a node, merges or closes still asks.

## Features

- **Nodes on a canvas**: every workspace has its own tabs and splits. Ctrl+Shift+Space shows them all, live.
- **Clear status**: running, done, failed or waiting, from shell integration, Claude Code hooks or Codex's screen.
- **Worktrees**: give a node its own git worktree and branch, then merge it back after you approve.
- **Edges**: `pipe` sends output to another node, `after` runs a command when one succeeds, `pipe-fail` feeds failures back to an agent.
- **Task queue**: tagged tasks go to the next idle agent with that tag.
- **Rules**: run any command when an event happens, such as a test failing or an agent getting stuck.
- **Safety nets**: checkpoints after every agent turn, rollback, token budgets and a limit on agents working at once.
- **Scriptable**: `votty ctl` over a local socket, and the same commands as MCP tools.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/tuna4ll/votty/main/install.sh | sh
```

It puts the latest Linux x86_64 release in `~/.local/bin`. votty needs glfw, fontconfig and
harfbuzz at runtime; the script names the packages if any are missing.

## Build

Needs [Odin](https://odin-lang.org), GLFW, fontconfig and harfbuzz.

```sh
make release   # ./votty
make debug     # ./votty-debug
```

## Quick start

```sh
votty          # open the terminal
claude         # or codex, in any node
```

Then ask for the whole job, for example "add rate limiting to the API and a settings page for
it, with tests". Open the overview with Ctrl+Shift+Space to watch the workers.

To wire things up by hand instead, a team file sets up a whole workflow:

```
node tests   cwd=.
node backend worktree=feat/api agent tag=workers -- claude
link backend tests after make test
link tests backend pipe-fail
on ok tests board set status "tests are green"
```

```sh
votty ctl up team.votty
votty ctl task add "add rate limiting to the API" --tag workers
```

## Commands

| command | what it does |
|---|---|
| `votty ctl list` / `status NODE` | nodes and their state |
| `votty ctl new [--worktree B] [--agent] [-- CMD]` | open a node |
| `votty ctl send` / `paste` / `read` / `wait` | drive a node and read its output |
| `votty ctl ask` / `notify` | get the user's attention |
| `votty ctl task add` / `claim` / `done` | the task queue |
| `votty ctl on EVENT NODE -- CMD` | add a rule |
| `votty ctl merge` / `checkpoints` / `rollback` | git safety |
| `votty ctl watch NODE --quiet 10m --tokens N` | flag stuck or expensive nodes |
| `votty run -- CMD` | run a command where the user can watch it |

`votty ctl help` lists everything.

## Keys

| key | action |
|---|---|
| Ctrl+Shift+Space | overview (t timeline, f fit, b sidebar) |
| Ctrl+Shift+P | command palette |
| Ctrl+Shift+N / X | new / close node |
| Ctrl+Shift+T / Q | new / close tab |
| Ctrl+Shift+E / O | split right / down |
| Ctrl+Shift+H J K L | move focus |
| Ctrl+Shift+A | jump to the node that waits for you |
| Ctrl+Shift+S | send output along pipe edges |
| Ctrl+Shift+R | reload config |

## Config

`~/.config/votty/config`, reloaded live. `votty ctl config init` writes a commented
starting file, and `votty ctl config list` shows every setting.
