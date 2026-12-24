package main

// ▶ beside tests and main functions: found by their lines (no language server needed), run in the terminal.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Run_Kind :: enum {None, Main, Test}

// Rest of s behind any of the prefixes.
@(private = "file")
after :: proc(s: string, prefixes: ..string) -> (rest: string, ok: bool) {
	for p in prefixes do if strings.has_prefix(s, p) do return s[len(p):], true
	return
}

@(private = "file")
ident :: proc(s: string) -> string {
	n := 0
	for n < len(s) && is_word_byte(s[n]) do n += 1
	return s[:n]
}

// The text of a "…", '…' or `…` that s starts with; "" when it has anything a pattern or shell could trip over.
@(private = "file")
quoted :: proc(s: string) -> string {
	if s == "" || strings.index_byte("\"'`", s[0]) < 0 do return ""
	n := strings.index_byte(s[1:], s[0])
	if n <= 0 || strings.contains_any(s[1:][:n], "\\$") do return ""
	return s[1:][:n]
}

// What line l starts, and its name.
runnable :: proc(b: ^Buffer, l: int) -> (kind: Run_Kind, name: string) {
	if b.lang == nil && filepath.ext(b.path) == "" do return
	s := line_str(b, l)
	t := strings.trim_left_space(s)
	top := len(t) == len(s)
	above := strings.trim_space(line_str(b, l - 1)) if l > 0 else ""
	switch filepath.ext(b.path) {
	case ".py":
		if r, ok := after(t, "def test", "async def test"); ok do return .Test, fmt.tprintf("test%s", ident(r))
		if r, ok := after(s, "class Test"); ok do return .Test, fmt.tprintf("Test%s", ident(r))
		if top && strings.has_prefix(t, "if __name__ ==") do return .Main, ""
	case ".rs":
		r, ok := after(t, "fn ", "pub fn ", "async fn ", "pub async fn ")
		if !ok do return
		if top && ident(r) == "main" do return .Main, ""
		for k := l - 1; k >= 0 && l - k < 8; k -= 1 { // attributes in any order
			a := strings.trim_space(line_str(b, k))
			if !strings.has_prefix(a, "#[") do break
			if strings.has_prefix(a, "#[test]") || strings.contains(a, "::test") do return .Test, ident(r)
		}
	case ".go":
		r, ok := after(s, "func ")
		if !ok do return
		n := ident(r)
		if n == "main" do return .Main, ""
		if strings.has_suffix(b.path, "_test.go") && len(n) > 4 && strings.has_prefix(n, "Test") do return .Test, n
	case ".zig":
		if r, ok := after(s, "test "); ok do if n := quoted(r); n != "" do return .Test, n
		if _, ok := after(s, "pub fn main("); ok do return .Main, ""
	case ".odin":
		n := ident(t)
		if n == "" || !top || !strings.contains(t[len(n):], ":: proc") do return
		if n == "main" do return .Main, ""
		if strings.has_prefix(above, "@(test") || strings.has_prefix(above, "@test") do return .Test, n
	case ".js", ".ts", ".jsx", ".tsx", ".mjs", ".cjs", ".mts":
		if r, ok := after(t, "test(", "it(", "describe(", "test.only(", "it.only(", "describe.only("); ok do if n := quoted(r); n != "" do return .Test, n
	case ".c", ".cpp", ".cc", ".cxx":
		if _, ok := after(s, "int main("); ok do return .Main, ""
	}
	return
}

// The command for it. note: why there is none.
runnable_task :: proc(b: ^Buffer, l: int) -> (t: Task, note: string) {
	kind, name := runnable(b, l)
	dir, file := filepath.dir(b.path), filepath.base(b.path)
	root := project_root if project_root != "" && is_under(b.path, project_root) else dir
	need :: proc(exe: string) -> string {return "" if find_app(exe) != "" else fmt.tprintf("%s が見つかりません", exe)}
	f := shell_quote(fmt.tprintf("./%s", file) if strings.has_prefix(file, "-") else file)
	t.label, t.dir = name, dir
	if kind == .None do return t, "この行には実行できるものがありません"
	if kind == .Main {
		t.line, t.label = file_task(b.path), fmt.tprintf("%s を実行", file)
		return t, "" if t.line != "" else "この言語を実行するプログラムが見つかりません"
	}
	switch filepath.ext(b.path) {
	case ".py":
		note = need("python3")
		class := "" // a method belongs to the class above it
		if ind := len(indent_of(b, l)); ind > 0 do for k := l - 1; k >= 0; k -= 1 do if r, ok := after(line_str(b, k), "class "); ok {
			class = ident(r)
			break
		}
		if find_app("pytest") != "" do t.line = fmt.tprintf("pytest %s", shell_quote(fmt.tprintf("%s::%s%s%s", f, class, "::" if class != "" else "", name)))
		else do t.line = fmt.tprintf("python3 -m unittest -v %s", shell_quote(fmt.tprintf("%s.%s%s%s", filepath.stem(file), class, "." if class != "" else "", name)))
	case ".rs": t.line, note = fmt.tprintf("cargo test %s", name), need("cargo")
	case ".go": t.line, note = fmt.tprintf("go test -v -run '^%s$'", name), need("go")
	case ".zig": t.line, note = fmt.tprintf("zig test %s --test-filter %s", f, shell_quote(name)), need("zig")
	case ".odin":
		pkg := ""
		for i in 0 ..< min(len(b.lines), 200) do if r, ok := after(line_str(b, i), "package "); ok {
			pkg = ident(strings.trim_left_space(r))
			break
		}
		t.line, note = fmt.tprintf("odin test . -define:ODIN_TEST_NAMES=%s.%s", pkg, name), need("odin")
	case:
		// all three read the name as a regular expression
		sb := strings.builder_make(context.temp_allocator)
		for c in transmute([]u8)name {
			if strings.index_byte(".*+?^{}()|[]/", c) >= 0 do strings.write_byte(&sb, '\\')
			strings.write_byte(&sb, c)
		}
		name := strings.to_string(sb)
		runner := js_runner(root)
		rel := shell_quote(b.path[len(root) + 1:] if len(b.path) > len(root) + 1 && root != dir else file)
		t.dir = root
		switch runner {
		case "vitest": t.line = fmt.tprintf("npx vitest run %s -t %s", rel, shell_quote(name))
		case "jest": t.line = fmt.tprintf("npx jest %s -t %s", rel, shell_quote(name))
		case: t.line = fmt.tprintf("node --test --test-name-pattern=%s %s", shell_quote(name), rel)
		}
		note = need("node")
	}
	return
}

@(private = "file")
js_runner :: proc(root: string) -> string {
	data, err := os.read_entire_file(pj(root, "package.json"), context.temp_allocator)
	if err != nil do return ""
	v, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != .None do return ""
	for r in ([?]string{"vitest", "jest"}) do for k in ([?]string{"devDependencies", "dependencies"}) do if obj(obj(v, k), r) != nil do return r
	return ""
}

run_line :: proc(b: ^Buffer, l: int) {
	t, note := runnable_task(b, l)
	if note != "" {
		toast(note)
		return
	}
	if !dump_run do for x in all_bufs() do if x.dirty do finish_save(x)
	term_command(t.line, t.dir)
}

// The test or main function the caret is in: the nearest one above.
run_here :: proc(b: ^Buffer) {
	for l := b.cur.line; l >= 0; l -= 1 do if kind, _ := runnable(b, l); kind != .None {
		run_line(b, l)
		return
	}
	toast("カーソルより上にテストや main が見つかりません")
}

// At the left edge of the gutter; a breakpoint on the line takes its place.
draw_runnable :: proc(b: ^Buffer, l: int, y, by: f32) {
	if len(breaks) > 0 && break_at(b.path, l) >= 0 || dbg_line(b) == l do return
	if kind, _ := runnable(b, l); kind == .None do return
	hot := run_hit(app.mx, app.my) && app.my >= y && app.my < y + app.line_h
	draw_glyph_c(app.gutter.x + 7 * app.S, by, 0xf04b, app.fs - 4 * i32(app.S), col("text.accent") if hot else col("created"))
}

run_hit :: proc(x, y: f32) -> bool {return contains(app.gutter, x, y) && x < app.gutter.x + 22 * app.S}
