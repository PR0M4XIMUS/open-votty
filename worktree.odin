package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// runs a program without a shell and returns what it printed with its exit status
run_capture :: proc(argv: []string, allocator := context.temp_allocator) -> (out: string, code: int) {
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK do return "", -1
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv do cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		posix.close(fds[0])
		posix.close(fds[1])
		return "", -1
	}
	if pid == 0 {
		posix.dup2(fds[1], 1)
		posix.dup2(fds[1], 2)
		posix.close(fds[0])
		posix.close(fds[1])
		posix.execvp(cargv[0], raw_data(cargv))
		posix._exit(127)
	}
	posix.close(fds[1])
	buf: [4096]u8
	sb := strings.builder_make(allocator)
	for {
		n := posix.read(fds[0], &buf[0], len(buf))
		if n <= 0 do break
		if len(sb.buf) < 1 << 20 do strings.write_bytes(&sb, buf[:n])
	}
	posix.close(fds[0])
	st: i32
	posix.waitpid(pid, &st, {})
	code = int((st >> 8) & 0xff) if st & 0x7f == 0 else 128 + int(st & 0x7f)
	return strings.trim_space(strings.to_string(sb)), code
}

@(private = "file")
worktree_counter: int

// adds a git worktree next to the repository that holds dir; branch defaults to votty/node-N
make_worktree :: proc(dir, branch: string) -> (path: string, err: string) {
	if dir == "" do return "", "no directory to start from"
	root, code := run_capture({"git", "-C", dir, "rev-parse", "--show-toplevel"})
	if code != 0 do return "", fmt.tprintf("not a git repository: %s", dir)
	b := branch
	if b == "" {
		worktree_counter += 1
		b = fmt.tprintf("votty/node-%d-%d", posix.getpid(), worktree_counter)
	}
	if strings.has_prefix(b, "-") do return "", "bad branch name"
	slug, _ := strings.replace_all(b, "/", "-", context.temp_allocator)
	parent := root[:max(strings.last_index_byte(root, '/'), 0)]
	target := fmt.tprintf("%s/%s-%s", parent, filepath.base(root), slug)
	msg: string
	msg, code = run_capture({"git", "-C", root, "worktree", "add", "-b", b, target})
	if code != 0 && branch != "" {
		// the branch may already exist
		msg, code = run_capture({"git", "-C", root, "worktree", "add", target, b})
	}
	if code != 0 do return "", fmt.tprintf("git worktree add failed: %s", msg)
	return target, ""
}

// the checked out branch of the repository holding dir, read from .git without running git
git_branch :: proc(dir: string) -> string {
	d := dir
	for d != "" && d != "/" {
		dot := fmt.tprintf("%s/.git", d)
		head := ""
		if os.is_dir(dot) {
			head = fmt.tprintf("%s/HEAD", dot)
		} else if data, err := os.read_entire_file(dot, context.temp_allocator); err == nil {
			// worktrees point at their git dir from a file
			s := strings.trim_space(string(data))
			if strings.has_prefix(s, "gitdir: ") do head = fmt.tprintf("%s/HEAD", s[8:])
		}
		if head != "" {
			data, err := os.read_entire_file(head, context.temp_allocator)
			if err != nil do return ""
			s := strings.trim_space(string(data))
			if strings.has_prefix(s, "ref: refs/heads/") do return s[16:]
			return s[:min(len(s), 8)]
		}
		i := strings.last_index_byte(d, '/')
		d = d[:max(i, 0)]
	}
	return ""
}

Diff_Stat :: struct {
	files:      int `json:"files"`,
	insertions: int `json:"insertions"`,
	deletions:  int `json:"deletions"`,
	untracked:  int `json:"untracked"`,
}

// the branch a node's work is compared against: origin's default, else main or master
default_base :: proc(dir: string) -> string {
	if out, code := run_capture({"git", "-C", dir, "rev-parse", "--abbrev-ref", "origin/HEAD"}); code == 0 && out != "" do return out
	for b in ([]string{"main", "master"}) {
		if _, code := run_capture({"git", "-C", dir, "rev-parse", "--verify", "--quiet", b}); code == 0 do return b
	}
	return "HEAD"
}

// where the branch left base, so a diff shows only this node's work
merge_base :: proc(dir, base: string) -> string {
	out, code := run_capture({"git", "-C", dir, "merge-base", base, "HEAD"})
	return out if code == 0 && out != "" else "HEAD"
}

// changes since the merge base, committed or not, plus untracked files
diff_stat :: proc(dir: string) -> (st: Diff_Stat, ok: bool) {
	if git_branch(dir) == "" do return
	base := merge_base(dir, default_base(dir))
	out, code := run_capture({"git", "-C", dir, "diff", "--shortstat", base})
	if code != 0 do return
	// "3 files changed, 120 insertions(+), 8 deletions(-)"
	for part in strings.split(out, ",", context.temp_allocator) {
		f := strings.fields(part, context.temp_allocator)
		if len(f) < 2 do continue
		n, _ := strconv.parse_int(f[0], 10)
		switch {
		case strings.has_prefix(f[1], "file"):
			st.files = n
		case strings.has_prefix(f[1], "insertion"):
			st.insertions = n
		case strings.has_prefix(f[1], "deletion"):
			st.deletions = n
		}
	}
	untracked, ucode := run_capture({"git", "-C", dir, "ls-files", "--others", "--exclude-standard"})
	if ucode == 0 && untracked != "" do st.untracked = strings.count(untracked, "\n") + 1
	return st, true
}

diff_label :: proc(st: Diff_Stat) -> string {
	if st == {} do return ""
	s := fmt.tprintf("%df +%d −%d", st.files, st.insertions, st.deletions)
	if st.untracked > 0 do s = fmt.tprintf("%s ?%d", s, st.untracked)
	return s
}
