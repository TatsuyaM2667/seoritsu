package main

import "core:os"
import "core:strings"
import "core:testing"

fbuf :: proc(text: string) -> ^Buffer {
	b := new(Buffer)
	b.tab_size, b.want_x, b.active_caret = 4, -1, -1
	set_text(b, text)
	app.bufs, app.input, app.input2, panes = nil, nil, nil, nil
	app.mode, app.wrap, find_opt = .Edit, false, {}
	append(&app.bufs, b)
	app.active = 0
	return b
}

@(test)
find_matcher :: proc(t: ^testing.T) {
	find_opt = {}
	defer find_opt = {}
	at :: proc(t: ^testing.T, s, pat: string, want: ..[2]int, loc := #caller_location) {
		ms := line_matches(s, pat)
		testing.expect_value(t, len(ms), len(want), loc = loc)
		if len(ms) == len(want) do for m, i in ms do testing.expect_value(t, [2]int{m.a, m.z}, want[i], loc = loc)
	}
	at(t, "Foo foobar", "foo", {0, 3}, {4, 7})
	at(t, "aaaa", "aa", {0, 2}, {2, 4}) // no overlaps
	at(t, "İİ foo", "FOO", {5, 8}) // lowercasing İ changes its length: offsets must stay those of the line
	at(t, "ÀB", "àb", {0, 3})
	at(t, "日本語", "本", {3, 6})
	find_opt.match_case = true
	at(t, "Foo foobar", "foo", {4, 7})
	find_opt = {whole_word = true}
	at(t, "Foo foobar", "foo", {0, 3})

	find_opt = {regex = true}
	at(t, "aab Aab", "a+b", {0, 3}, {4, 7})
	at(t, "aa a", "^a", {0, 1}) // ^ only at the real line start
	at(t, "foo food", `\bfoo\b`, {0, 3})
	at(t, "baa", "a*", {1, 3}) // empty matches are skipped, later ones still found
	at(t, "日本語", "本.", {3, 9})
	at(t, "", "x*")
	for bad in ([]string{"(", "[", "*", `\`, "a{2,1}"}) do line_matches("abc", bad) // must not crash
	_, ok := find_regex("(")
	testing.expect(t, !ok, "a broken pattern is reported")
}

@(test)
find_next_and_regex_replace :: proc(t: ^testing.T) {
	b := fbuf("get(a) get(b)\nx\nget(c)")
	defer find_opt = {}
	find_opt.regex = true
	app.mode = .Replace
	append(&app.input, `get\((\w)\)`)
	append(&app.input2, "$1.get$$")
	find_next(b, false)
	testing.expect_value(t, [2]Pos{b.anchor, b.cur}, [2]Pos{{0, 0}, {0, 6}})
	testing.expect_value(t, find_count_label(b, string(app.input[:])), "1/3")
	replace_one(b) // replaces and moves on
	testing.expect_value(t, line_str(b, 0), "a.get$ get(b)")
	testing.expect_value(t, b.anchor, Pos{0, 7})
	find_next(b, true) // back: wraps to the last one
	testing.expect_value(t, b.anchor, Pos{2, 0})
	replace_all(b)
	testing.expect_value(t, buffer_text(b), "a.get$ b.get$\nx\nc.get$")
	undo(b)
	testing.expect_value(t, buffer_text(b), "a.get$ get(b)\nx\nget(c)") // one undo step
	app.mode = .Edit
}

@(test)
replace_in_project :: proc(t: ^testing.T) {
	if find_in_path("rg") == "" do return
	dir := "/tmp/seoritsu-replace-test"
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	write :: proc(p, s: string) {_ = os.write_entire_file(p, transmute([]u8)s)}
	write(pj(dir, "a.txt"), "old Old\n")
	write(pj(dir, "b.txt"), "older\n")
	write(pj(dir, "c.txt"), "none\n")
	project_root = dir
	b := fbuf("")
	app.bufs, app.panel_on = nil, false
	open_file(pj(dir, "c.txt"))
	b = cur_buf()
	replace(b, {0, 0}, {0, 0}, "old ") // an unsaved edit counts too
	find_opt.whole_word = true
	defer find_opt = {}
	project_replace("old", "new")
	testing.expect_value(t, len(app.bufs), 2) // b.txt has no whole-word match
	testing.expect(t, cur_buf() == b, "the current tab stays")
	testing.expect_value(t, buffer_text(b), "new none\n")
	a := find_buffer(pj(dir, "a.txt"))
	testing.expect(t, a != nil && buffer_text(a) == "new new\n", "replaced in an unopened file")
	disk, _ := os.read_entire_file(pj(dir, "a.txt"), context.temp_allocator)
	testing.expect_value(t, string(disk), "old Old\n") // nothing written until saved
	app.bufs = nil
}

@(test)
typing_helpers :: proc(t: ^testing.T) {
	b := fbuf("foo bar")
	b.anchor, b.cur = {0, 4}, {0, 7}
	insert_text(b, "(") // wraps the selection and keeps it
	testing.expect_value(t, buffer_text(b), "foo (bar)")
	testing.expect_value(t, text_range(b, b.anchor, b.cur), "bar")
	insert_text(b, "\"")
	testing.expect_value(t, buffer_text(b), "foo (\"bar\")")
	undo(b)
	testing.expect_value(t, buffer_text(b), "foo (bar)")

	b = fbuf("\tif x {\n\t\ty\n\t\t")
	b.anchor, b.cur = {2, 2}, {2, 2}
	insert_text(b, "}") // lines up with "if"
	testing.expect_value(t, line_str(b, 2), "\t}")
	testing.expect_value(t, b.cur, Pos{2, 2})

	b = fbuf("printer print_all other\npri")
	app.comps, app.shown = nil, nil
	b.anchor, b.cur = {1, 3}, {1, 3}
	testing.expect(t, buffer_words(b), "words from the file")
	testing.expect_value(t, len(app.comps), 2)
	accept_completion(b)
	testing.expect_value(t, line_str(b, 1), "printer")
	app.comp_on, app.comps, app.shown = false, nil, nil

	b = fbuf("a\nb\nc")
	append(&b.diags, Diag{a = {2, 0}, message = "two"}, Diag{a = {0, 0}, message = "zero"})
	b.anchor, b.cur = {1, 0}, {1, 0}
	goto_diag(b, 1)
	testing.expect_value(t, b.cur.line, 2)
	goto_diag(b, 1) // wraps
	testing.expect_value(t, b.cur.line, 0)
	goto_diag(b, -1)
	testing.expect_value(t, b.cur.line, 2)
	testing.expect(t, strings.contains(app.hover, "two"), "shows the message")
	app.hover = ""
}

@(test)
git_panel :: proc(t: ^testing.T) {
	dir := "/tmp/seoritsu-gitpanel-test"
	os.remove_all(dir)
	os.make_directory_all(dir)
	defer os.remove_all(dir)
	os.set_env("XDG_STATE_HOME", pj(dir, ".git/state"))
	project_root, git_branch = dir, ""
	git_status, git_changes = nil, nil
	app.bufs, app.active, panes = nil, 0, nil // git_status_refresh looks at the open tabs
	write :: proc(p, s: string) {_ = os.write_entire_file(p, transmute([]u8)s)}
	write(pj(dir, "a.txt"), "one\ntwo\nthree\n")
	git_run("init", "-q")
	git_run("config", "user.email", "t@t")
	git_run("config", "user.name", "Tester")
	git_run("add", "-A")
	git_run("commit", "-qm", "first commit")
	write(pj(dir, "a.txt"), "one\nTWO\nthree\n")
	write(pj(dir, "日本 *.txt"), "x")
	git_status_refresh()
	testing.expect_value(t, git_status[pj(dir, "日本 *.txt")], 'A') // raw names, not \346\227…
	rows := git_rows()
	testing.expect_value(t, len(rows), 4) // two headers, two files
	testing.expect_value(t, rows[0].n, 0)
	testing.expect_value(t, rows[1].n, 2)
	for r in rows do if r.kind == .File && git_changes[r.change].y == '?' {
		git_toggle_stage(r)
		break
	}
	rows = git_rows()
	testing.expect_value(t, rows[0].n, 1)
	testing.expect_value(t, git_changes[rows[1].change].x, 'A')
	git_toggle_stage(rows[1]) // back out
	testing.expect_value(t, git_rows()[0].n, 0)
	git_toggle_stage(git_rows()[1]) // header: everything
	testing.expect_value(t, git_rows()[0].n, 2)

	b := fbuf("one\nTWO\nthree\n")
	b.path = pj(dir, "a.txt")
	git_refresh(b)
	goto_change(b, 1)
	testing.expect_value(t, b.cur.line, 1)
	git_show_old(b)
	testing.expect_value(t, app.hover, "two")
	b.cur = {2, 0}
	replace(b, {0, 0}, {0, 0}, "new\n") // unsaved line above: blame still means line "three"
	b.cur = {3, 0}
	git_blame_line(b)
	testing.expect(t, strings.contains(app.hover, "first commit") && strings.contains(app.hover, "Tester"), app.hover)
	app.hover, git_branch, app.bufs = "", "", nil
	git_status, git_changes = nil, nil
}
