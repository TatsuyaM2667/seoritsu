package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
start :: proc(text: string, at := Pos{}) -> ^Buffer {
	b := new(Buffer)
	b.path, b.tab_size, b.want_x = strings.clone("/v/a.txt"), 4, -1
	set_text(b, text)
	b.cur, b.anchor = at, at
	app.bufs, app.active, app.mode, app.nav, app.nav_i, panes, pane_i = nil, 0, .Edit, nil, 0, nil, 0
	app.input, app.toast, app.comp_on, app.panel_focus, term.focus, menu.on, device.on = nil, "", false, false, false, false, false
	app.selecting, app.wrap, app.saving, closed_tabs, key_wait = false, false, nil, nil, -1
	app.text, app.line_h, app.cell_w = {0, 0, 600, 200}, 20, 10
	append(&app.bufs, b)
	vim = {on = true}
	find_opt = {}
	return b
}

// Types s; <e> is Esc, <cr> Enter, <C-x> Ctrl+x.
@(private = "file")
keys :: proc(s: string) {
	for i := 0; i < len(s); {
		if strings.has_prefix(s[i:], "<e>") {
			on_key({kind = .Key, key = K_ESCAPE})
			i += 3
		} else if strings.has_prefix(s[i:], "<cr>") {
			on_key({kind = .Key, key = K_RETURN})
			i += 4
		} else if strings.has_prefix(s[i:], "<C-") {
			on_key({kind = .Key, key = u32(s[i + 3]), mods = {.Ctrl}})
			i += 5
		} else {
			on_key({kind = .Key, key = u32(s[i]), text = s[i:i + 1]})
			i += 1
		}
	}
}

@(private = "file")
end :: proc() {
	vim, app.bufs, app.nav, app.nav_i, app.input, panes, pane_i, app.mode, closed_tabs = {}, nil, nil, 0, nil, nil, 0, .Edit, nil
	app.toast, find_opt = "", {}
}

@(test)
vim_commands :: proc(t: ^testing.T) {
	defer end()
	CASES := [?][3]string {
		// text, keys, result
		{"one two three", "dw", "two three"},
		{"one two three", "wdw", "one three"},
		{"one two\nthree", "wdw", "one \nthree"}, // stays on the line
		{"one two three", "d2w", "three"},
		{"one two three", "2dw", "three"},
		{"one two three", "cwX<e>", "X two three"},
		{"one two three", "wcwX<e>.", "one X three"},
		{"one two three", "cwX<e>w.", "X X three"},
		{"one two three", "de", " two three"},
		{"one two three", "$db", "one two e"},
		{"one two three", "$daw", "one two"},
		{"one two three", "wdiw", "one  three"},
		{"a.b c", "daw", ".b c"},
		{"one two three", "wD", "one "},
		{"one two three", "wCx<e>", "one x"},
		{"abc", "x", "bc"},
		{"abc", "2x", "c"},
		{"abc", "$x", "ab"},
		{"abc", "$X", "ac"},
		{"abc", "rX", "Xbc"},
		{"abc", "~", "Abc"},
		{"abc", "xu", "abc"},
		{"abc", "xu<C-r>", "bc"},
		{"abc", "iX<e>", "Xabc"},
		{"abc", "aX<e>", "aXbc"},
		{"abc", "AX<e>", "abcX"},
		{"  abc", "$IX<e>", "  Xabc"},
		{"abc", "3iX<e>", "XXXabc"},
		{"a\nb", "ox<e>", "a\nx\nb"},
		{"a\nb", "jOx<e>", "a\nx\nb"},
		{"a", "2ox<e>", "a\nx\nx"},
		{"abc", "ihello<e>u", "abc"}, // everything typed is one step
		{"a\nb\nc", "dd", "b\nc"},
		{"a\nb\nc", "2dd", "c"},
		{"a\nb\nc", "jdd", "a\nc"},
		{"a\nb\nc", "dj", "c"},
		{"a\nb\nc", "dG", ""},
		{"a\nb\nc", "Gdgg", ""},
		{"a\nb\nc", "yyjp", "a\nb\na\nc"},
		{"a\nb\nc", "yyjP", "a\na\nb\nc"},
		{"a\nb", "ddp", "b\na"},
		{"ab", "xp", "ba"},
		{"a\nb\nc", "yy2p", "a\na\na\nb\nc"},
		{"a b", "\"ayw\"byww\"aP", "a a b"},
		{"a b", "yww\"_x\"0P", "aa  "},
		{"x\ny", ">>", "    x\ny"},
		{"    x\ny", "<<", "x\ny"},
		{"a\nb", "J", "a b"},
		{"a\nb\nc", "3J", "a b c"},
		{"f(a, b)", "wci(x<e>", "f(x)"},
		{"f(a, b)", "wda(", "f"},
		{"f(a, [b])", "$hhdi[", "f(a, [])"},
		{"x = \"hi\" + y", "ci\"yo<e>", "x = \"yo\" + y"},
		{"if {\n  a\n  b\n}", "jdi{", "if {\n}"},
		{"a\nb\n\nc", "dap", "c"},
		{"a\nb\n\nc", "d}", "\nc"},
		{"a, b, c", "dt,", ", b, c"},
		{"a, b, c", "df,", " b, c"},
		{"a, b, c", "f,;x", "a, b c"},
		{"a, b, c", "$dF,", "a, bc"},
		{"f(a)", "f(d%", "f"},
		{"abc def", "guiw", "abc def"},
		{"abc def", "gUiw", "ABC def"},
		{"abc def", "gUU", "ABC DEF"},
		{"abc def", "vex", " def"},
		{"abc def", "vld", "c def"},
		{"abc def", "vlcX<e>", "Xc def"},
		{"a\nb\nc", "Vjd", "c"},
		{"a\nb\nc\nd", "Vdj.", "b\nd"},
		{"abcdef", "vld.", "ef"},
		{"abc", "vlU", "ABc"},
		{"abc", "vlrx", "xxc"},
		{"(a b) c", "lvi(d", "() c"},
		{"abc def", "ywwviwp", "abc abc "},
		{"foo a foo b foo", "*x", "foo a oo b foo"},
		{"foo a foo b foo", "/foo<cr>x", "foo a oo b foo"},
		{"foo a foo b foo", "/foo<cr>nx", "foo a foo b oo"},
		{"foo a foo b foo", "/foo<cr>nNx", "foo a oo b foo"},
		{"a1\na2\nb", ":%s/a(.)/$1x/<cr>", "1x\n2x\nb"},
		{"aa\naa", ":s/a/b/g<cr>", "bb\naa"},
		{"aa\naa", ":%s/a/b/<cr>u", "aa\naa"},
		{"a\nb\nc", ":2<cr>x", "a\n\nc"},
		{"a\nb\nc", ":2,3d<cr>", "a"},
		{"日本 語", "x", "本 語"},
		{"ab", "zqx", "b"}, // an unknown command does nothing
	}
	for c in CASES {
		b := start(c[0])
		keys(c[1])
		testing.expectf(t, buffer_text(b) == c[2], "%q in %q: %q, not %q", c[1], c[0], buffer_text(b), c[2])
		testing.expectf(t, vim.mode == .Normal, "%q ends in %v", c[1], vim.mode)
	}
}

@(test)
vim_cursor_places :: proc(t: ^testing.T) {
	defer end()
	CASES := [?]struct {text, keys: string, at: Pos} {
		{"one two.three", "w", {0, 4}},
		{"one two.three", "ww", {0, 7}},
		{"one two.three", "wW", {0, 12}},
		{"one two", "e", {0, 2}},
		{"one two", "ee", {0, 6}},
		{"one two", "$b", {0, 4}},
		{"one two", "$ge", {0, 2}},
		{"one\ntwo", "w", {1, 0}},
		{"one\n\ntwo", "w", {1, 0}},
		{"one", "$", {0, 2}},
		{"one", "lllll", {0, 2}},
		{"  one", "$0", {0, 0}},
		{"  one", "$^", {0, 2}},
		{"a\nb\n\nc", "}", {2, 0}},
		{"a\nb\n\nc", "G{", {2, 0}},
		{"a(b)c", "%", {0, 3}},
		{"abc", "ix<e>", {0, 0}},
		{"abcd\na\nabcd", "$jj", {2, 3}},
		{"abc", "yiw", {0, 0}},
		{"a\nb\nc", "3G", {2, 0}},
		{"a\nb\nc", "Ggg", {0, 0}},
		{"a\nb\nc", "G<C-o>", {0, 0}},
	}
	for c in CASES {
		b := start(c.text)
		keys(c.keys)
		testing.expectf(t, b.cur == c.at, "%q in %q: %v, not %v", c.keys, c.text, b.cur, c.at)
	}
	// a selection made with the mouse or Shift+arrows is a visual one, drawn whole in V
	b := start("abc\ndef")
	b.anchor, b.cur = {0, 0}, {0, 2}
	vim_sync(b)
	testing.expect_value(t, vim.mode, Vim_Mode.Visual)
	keys("V")
	a, z := vim_range(b)
	testing.expect_value(t, a, Pos{0, 0})
	testing.expect_value(t, z, Pos{0, 3})
	keys("<e>")
	testing.expect(t, !has_sel(b) && vim.mode == .Normal)
	// typing goes nowhere in normal mode, commands with Ctrl still work, and off means off
	on_text("x")
	keys("<C-s>")
	testing.expect_value(t, buffer_text(b), "abc\ndef")
	vim.on = false
	keys("x")
	testing.expect(t, strings.contains(buffer_text(b), "x"))
}

@(test)
stacked_panes :: proc(t: ^testing.T) {
	defer end()
	b := start("x")
	app.W, app.H, app.S = 800, 600, 1
	app.titlebar, app.status, app.activity, app.panel_on, term.on = {}, {}, {}, false, false
	split_right()
	split_down() // left | right over below
	testing.expect_value(t, len(panes), 3)
	x0 := panel_right()
	r0, r1, r2 := pane_rect(0), pane_rect(1), pane_rect(2)
	testing.expect_value(t, r0, Rect{x0, 0, (800 - x0) / 2, 600})
	testing.expect(t, r1.x == r2.x && r1.h == 300 && r2.y == 300 && r1.w == r0.w)
	testing.expect_value(t, pane_at(r2.x + 5, 400), 2)
	focus_dir(0, -1)
	testing.expect_value(t, pane_i, 1)
	focus_dir(-1, 0)
	testing.expect_value(t, pane_i, 0)
	focus_dir(1, 0)
	testing.expect_value(t, pane_i, 1)
	split_right() // a new column, behind the whole stack
	testing.expect_value(t, pane_i, 3)
	testing.expect(t, !panes[3].below && panes[2].below)
	focus_pane(1)
	close_pane() // the lower one takes the column
	testing.expect_value(t, len(panes), 3)
	testing.expect(t, !panes[1].below && pane_rect(1).h == 600)
	for len(panes) > 0 do close_pane()
	testing.expect(t, len(app.bufs) == 1 && app.bufs[0] == b)
}

@(test)
editorconfig_files :: proc(t: ^testing.T) {
	for c in ([?]struct {pat, name: string, ok: bool} {
		{"*", "a.py", true}, {"*.py", "a.py", true}, {"*.py", "a.pyc", false}, {"*.{js,ts}", "x.ts", true}, {"*.{js,ts}", "x.c", false},
		{"lib/**.js", "lib/a/b.js", true}, {"lib/*.js", "lib/a/b.js", false}, {"[Mm]akefile", "Makefile", true}, {"[!a]b", "ab", false},
		{"file{1..12}.txt", "file10.txt", true}, {"file{1..12}.txt", "file13.txt", false}, {"?.c", "a.c", true}, {"{a,b{c,d}}", "bd", true}, {"{a", "{a", true},
	}) {
		testing.expectf(t, ec_match(c.pat, c.name) == c.ok, "%q %q", c.pat, c.name)
	}

	testing.expect(t, !ec_match(strings.repeat("*a", 40, context.temp_allocator), strings.concatenate({strings.repeat("a", 200, context.temp_allocator), "b"}, context.temp_allocator))) // comes back

	defer end()
	dir, _ := os.make_directory_temp("", "seoritsu-ec-*", context.temp_allocator)
	defer os.remove_all(dir)
	os.make_directory_all(pj(dir, "sub"))
	put :: proc(p, s: string) {_ = os.write_entire_file(p, transmute([]u8)s)}
	put(pj(dir, ".editorconfig"), "root = true\n[*]\nindent_style = space\nindent_size = 2\ntrim_trailing_whitespace = true\ninsert_final_newline = true\n[Makefile]\nindent_style=tab\n")
	put(pj(dir, "sub/.editorconfig"), "[*.py]\nindent_size = 8 \n; note\n")
	put(pj(dir, "sub/a.py"), "\tx  \ny")
	b, ok := buffer_load(pj(dir, "sub/a.py"))
	testing.expect(t, ok && !b.hard_tabs && b.tab_size == 8 && b.trim && b.final_nl)
	ec_before_save(b)
	testing.expect_value(t, buffer_text(b), "\tx\ny\n")
	undo(b)
	testing.expect_value(t, buffer_text(b), "\tx  \ny")
	put(pj(dir, "Makefile"), "a:\n")
	m, _ := buffer_load(pj(dir, "Makefile"))
	testing.expect(t, m.hard_tabs && m.tab_size == 2)
}

@(test)
run_buttons :: proc(t: ^testing.T) {
	defer end()
	keep := project_root
	defer project_root = keep
	project_root = ""
	at :: proc(path, text: string, l: int) -> string {
		b := new(Buffer)
		b.path = path
		set_text(b, text)
		k, n := runnable(b, l)
		return fmt.tprintf("%v %s", k, n)
	}
	testing.expect_value(t, at("/a/t.py", "class TestA:\n    def test_x(self):\n        pass", 1), "Test test_x")
	testing.expect_value(t, at("/a/t.py", "def other():", 0), "None ")
	testing.expect_value(t, at("/a/t.rs", "#[test]\n#[ignore]\nfn adds() {", 2), "Test adds")
	testing.expect_value(t, at("/a/t.rs", "fn main() {", 0), "Main ")
	testing.expect_value(t, at("/a/a_test.go", "func TestIt(t *testing.T) {", 0), "Test TestIt")
	testing.expect_value(t, at("/a/a.go", "func TestIt(t *testing.T) {", 0), "None ")
	testing.expect_value(t, at("/a/a.zig", "test \"it works\" {", 0), "Test it works")
	testing.expect_value(t, at("/a/a.odin", "@(test)\nfoo :: proc(t: ^testing.T) {", 1), "Test foo")
	testing.expect_value(t, at("/a/a.test.ts", "  it('adds (1)', () => {", 0), "Test adds (1)")
	testing.expect_value(t, at("/a/a.test.ts", "  it('$(rm)', () => {", 0), "None ")

	dir, old := test_env()
	defer test_env_end(dir, old)
	for x in ([?]string{"python3", "node"}) do test_exe(dir, x, "")
	b := new(Buffer)
	b.path = pj(dir, "proj/it's.test.js")
	set_text(b, "test('a (b); ls', f)")
	task, note := runnable_task(b, 0)
	testing.expect_value(t, note, "")
	testing.expect_value(t, task.line, `node --test --test-name-pattern='a \(b\); ls' 'it'\''s.test.js'`)
	p := new(Buffer)
	p.path = pj(dir, "proj/test_a.py")
	set_text(p, "class TestA(unittest.TestCase):\n    def test_x(self):\n        pass")
	task, _ = runnable_task(p, 1)
	testing.expect(t, strings.has_suffix(task.line, "TestA.test_x") || strings.has_suffix(task.line, "TestA::test_x"))
}

@(test)
color_marks :: proc(t: ^testing.T) {
	one :: proc(s: string, short := false) -> string {
		l := swatches_in(s, short)
		if len(l) != 1 do return fmt.tprint(len(l))
		return fmt.tprintf("%d-%d %v", l[0].a, l[0].z, l[0].color)
	}
	is :: proc(a, z: int, c: Color) -> string {return fmt.tprintf("%d-%d %v", a, z, c)}
	testing.expect_value(t, one("a #ff8800;"), is(2, 9, hex(0xff8800)))
	testing.expect_value(t, one("#f80", true), is(0, 4, hex(0xff8800)))
	testing.expect_value(t, one("'#f80'"), is(1, 5, hex(0xff8800)))
	testing.expect_value(t, one("# see #add"), "0")
	testing.expect_value(t, one("#ff8800aa"), is(0, 9, hex(0xff8800, 0xaa)))
	testing.expect_value(t, one("#include #12345 &#123456; #abcdefg"), "0")
	testing.expect_value(t, one("rgb(255, 136, 0)"), is(0, 16, hex(0xff8800)))
	testing.expect_value(t, one("rgba(255 0 0 / 50%)"), is(0, 19, hex(0xff0000, 128)))
	testing.expect_value(t, one("hsl(120, 100%, 50%)"), is(0, 19, hex(0x00ff00)))
	testing.expect_value(t, one("rgb(var(--x))"), "0")
}

@(test)
diff_selection :: proc(t: ^testing.T) {
	d := Diff{split = true, old = code_buffer("a\nb\nc", nil), new = code_buffer("a\nB1\nB2\nc", nil)}
	append(&d.hunks, Diff_Hunk{1, 1, 1, 2})
	diff_rows(&d)
	d.sel = {{3, 1}, {0, 0}} // dragged upwards, right side
	testing.expect_value(t, diff_copy_text(&d), "a\nB1\nB2\nc")
	d.sel_old = true
	testing.expect_value(t, diff_copy_text(&d), "a\nb\nc") // the empty row of the left side is left out
	d.sel = {{1, 0}, {1, 1}}
	testing.expect_value(t, diff_copy_text(&d), "b")
	d.split = false
	diff_rows(&d)
	testing.expect_value(t, diff_copy_text(&d), "")
	d.sel = {{1, 0}, {3, 2}}
	testing.expect_value(t, diff_copy_text(&d), "b\nB1\nB2")
}
