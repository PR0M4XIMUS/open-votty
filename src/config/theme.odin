package config

import "core:fmt"
import "core:os"
import "core:strings"
import "../term"

Builtin_Theme :: struct {
	name:              string,
	fg, bg, cursor:    u32,
	selection:         u32,
	colors:            [16]u32,
}

BUILTIN_THEMES := [?]Builtin_Theme {
	{"catppuccin-mocha", 0xcdd6f4, 0x1e1e2e, 0xf5e0dc, 0x585b70, {0x45475a, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xbac2de, 0x585b70, 0xf38ba8, 0xa6e3a1, 0xf9e2af, 0x89b4fa, 0xf5c2e7, 0x94e2d5, 0xa6adc8}},
	{"dracula", 0xf8f8f2, 0x282a36, 0xf8f8f2, 0x44475a, {0x21222c, 0xff5555, 0x50fa7b, 0xf1fa8c, 0xbd93f9, 0xff79c6, 0x8be9fd, 0xf8f8f2, 0x6272a4, 0xff6e6e, 0x69ff94, 0xffffa5, 0xd6acff, 0xff92df, 0xa4ffff, 0xffffff}},
	{"gruvbox-dark", 0xebdbb2, 0x282828, 0xebdbb2, 0x504945, {0x282828, 0xcc241d, 0x98971a, 0xd79921, 0x458588, 0xb16286, 0x689d6a, 0xa89984, 0x928374, 0xfb4934, 0xb8bb26, 0xfabd2f, 0x83a598, 0xd3869b, 0x8ec07c, 0xebdbb2}},
	{"nord", 0xd8dee9, 0x2e3440, 0xd8dee9, 0x4c566a, {0x3b4252, 0xbf616a, 0xa3be8c, 0xebcb8b, 0x81a1c1, 0xb48ead, 0x88c0d0, 0xe5e9f0, 0x4c566a, 0xbf616a, 0xa3be8c, 0xebcb8b, 0x81a1c1, 0xb48ead, 0x8fbcbb, 0xeceff4}},
	{"one-dark", 0xabb2bf, 0x282c34, 0x528bff, 0x3e4451, {0x282c34, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2, 0xabb2bf, 0x5c6370, 0xe06c75, 0x98c379, 0xe5c07b, 0x61afef, 0xc678dd, 0x56b6c2, 0xffffff}},
	{"solarized-dark", 0x839496, 0x002b36, 0x93a1a1, 0x073642, {0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5, 0x002b36, 0xcb4b16, 0x586e75, 0x657b83, 0x839496, 0x6c71c4, 0x93a1a1, 0xfdf6e3}},
	{"solarized-light", 0x657b83, 0xfdf6e3, 0x586e75, 0xeee8d5, {0x073642, 0xdc322f, 0x859900, 0xb58900, 0x268bd2, 0xd33682, 0x2aa198, 0xeee8d5, 0x002b36, 0xcb4b16, 0x586e75, 0x657b83, 0x839496, 0x6c71c4, 0x93a1a1, 0xfdf6e3}},
	{"tokyo-night", 0xc0caf5, 0x1a1b26, 0xc0caf5, 0x33467c, {0x15161e, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xa9b1d6, 0x414868, 0xf7768e, 0x9ece6a, 0xe0af68, 0x7aa2f7, 0xbb9af7, 0x7dcfff, 0xc0caf5}},
}

themes_dir :: proc(allocator := context.temp_allocator) -> string {
	path := config_path(context.temp_allocator)
	return strings.concatenate({path[:strings.last_index_byte(path, '/')], "/themes"}, allocator)
}

// "votty" is the default look, so a config can return to it
apply_theme :: proc(c: ^Config, name: string) -> bool {
	if name == "votty" {
		c.fg, c.bg, c.cursor_color, c.selection = term.DEFAULT_FG, term.DEFAULT_BG, term.DEFAULT_FG, 0x5577aa
		c.palette_set = {}
		return true
	}
	for &t in BUILTIN_THEMES {
		if t.name != name do continue
		c.fg, c.bg, c.cursor_color, c.selection = t.fg, t.bg, t.cursor, t.selection
		c.palette = t.colors
		for i in 0 ..< 16 do c.palette_set[i] = true
		return true
	}
	return load_theme_file(c, name)
}

// a user theme is a file of color settings and nothing else
@(private = "file")
load_theme_file :: proc(c: ^Config, name: string) -> bool {
	if name == "" || strings.contains_any(name, "/\\") do return false
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", themes_dir(), name), context.temp_allocator)
	if err != nil do return false
	text := string(data)
	for raw in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw)
		if line == "" || line[0] == '#' do continue
		eq := strings.index_byte(line, '=')
		if eq < 0 do return false
		key := strings.trim_space(line[:eq])
		switch key {
		case "foreground", "background", "cursor_color", "selection_color":
		case:
			if !strings.has_prefix(key, "color") do return false
		}
		if config_set(c, key, strings.trim_space(line[eq + 1:])) != "" do return false
	}
	return true
}

// every theme name available here, built-in first
theme_names :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	append(&out, "votty")
	for t in BUILTIN_THEMES do append(&out, t.name)
	if fis, err := os.read_all_directory_by_path(themes_dir(), context.temp_allocator); err == nil {
		for fi in fis do append(&out, fi.name)
	}
	return out[:]
}
