package main

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
finish_jobs :: proc() {
	for _ in 0 ..< 1000 {
		job_poll()
		if len(jobs) == 0 do return
		time.sleep(5 * time.Millisecond)
	}
}

@(private = "file")
write :: proc(path, s: string) {_ = os.write_entire_file(path, transmute([]u8)s)}

@(private = "file")
fresh :: proc(dir: string) {
	app.bufs, app.active, app.files, app.mode, app.S, panes = nil, 0, nil, .Edit, 1, nil
	app.input, app.saving, app.format_only, app.toast, app.expanded, app.tree, app.panel_on = nil, nil, nil, "", nil, nil, false
	app.comps, app.shown, app.nav, app.nav_i, app.picks, app.hits, app.pick_kind = nil, nil, nil, 0, nil, nil, .Files
	jobs, git_busy, git_msg, git_note = nil, false, "", ""
	git_branch, git_root, git_remote, git_status, git_changes = "", "", "", nil, nil
	snippet_files, task_label, task_known, closed_tabs = nil, "", false, nil
	blame = {}
	project_root = pj(dir, "proj", allocator = context.allocator)
	zed.settings, zed.langs = nil, nil
	zed.data, zed.config = pj(dir, "zed", allocator = context.allocator), pj(dir, "zedconf", allocator = context.allocator)
	test_exe(dir, "xdg-open", `echo "$1" >> "$HOME/opened"`)
}

@(private = "file")
fresh_end :: proc() {
	for len(app.bufs) > 0 {
		app.bufs[0].dirty = false
		close_tab(0)
	}
	fresh("")
	project_root, zed.data, zed.config = "", "", ""
}

@(private = "file")
buf :: proc(text: string) -> ^Buffer {
	b := new(Buffer)
	b.path, b.tab_size, b.want_x = strings.clone("/x/a.txt"), 4, -1
	set_text(b, text)
	append(&app.bufs, b)
	app.active = len(app.bufs) - 1
	return b
}

@(private = "file")
git :: proc(args: ..string) -> string {
	out, _ := git_out(..args)
	return strings.trim_space(out)
}

@(private = "file")
repo :: proc() {
	git_run("init", "-q", "-b", "main")
	git_run("config", "user.name", "T")
	git_run("config", "user.email", "t@example.com")
}

@(test)
diff_parts :: proc(t: ^testing.T) {
	patch := "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -2 +2,2 @@ f\n-b\n+B\n+C\n@@ -9,2 +10,0 @@\n-i\n-j\n"
	hs := make([dynamic]Diff_Hunk, context.temp_allocator)
	parse_hunks(patch, &hs)
	testing.expect_value(t, len(hs), 2)
	testing.expect_value(t, hs[0], Diff_Hunk{1, 1, 1, 2})
	testing.expect_value(t, hs[1], Diff_Hunk{8, 2, 10, 0})
	testing.expect_value(t, hunk_patch(patch, 1), "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -9,2 +10,0 @@\n-i\n-j\n")
	testing.expect_value(t, hunk_patch(patch, 2), "")

	from, a, b := diff_words("let x = 1;", "let yy = 1;")
	testing.expect_value(t, from, 4)
	testing.expect_value(t, a, 5)
	testing.expect_value(t, b, 6)
	from, a, b = diff_words("あい", "あう") // the characters share their first bytes
	testing.expect_value(t, from, 3)
	testing.expect_value(t, a, 6)
	testing.expect_value(t, b, 6)
	from, a, b = diff_words("aa", "aaa")
	testing.expect(t, from <= a && from <= b, "never backwards")
}

@(test)
diff_and_history :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	repo()
	p := pj(project_root, "日本 a.txt")
	write(p, "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n")
	git_run("add", "-A")
	git_run("commit", "-qm", "first")
	write(p, "1\nTWO\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n")
	write(pj(project_root, "new.txt"), "n\n")
	git_status_refresh()
	testing.expect_value(t, len(git_changes), 2)

	file := open_file(p)
	diff_open(p, ":0", "")
	v := cur_view()
	testing.expect(t, v != nil && v.kind == .Diff, "a diff tab")
	testing.expect(t, cur_buf() == nil, "not a file to edit")
	testing.expect_value(t, len(all_bufs()), 1)
	d := &v.diff
	testing.expect_value(t, len(d.hunks), 2)
	testing.expect_value(t, d.rows[1], Diff_Row{1, 1, 0, 0})
	gaps := 0
	for r in d.rows do gaps += r.gap
	testing.expect_value(t, gaps, 13 - 2 * DIFF_CONTEXT) // lines 3..15 less the context
	last := d.rows[len(d.rows) - 1]
	testing.expect_value(t, d.new.lines[last.r][0] if last.r < len(d.new.lines) && len(d.new.lines[last.r]) > 0 else 0, 0) // the empty line after the last \n
	d.full = true
	diff_rows(d)
	for r in d.rows do testing.expect_value(t, r.gap, 0)

	// one of two changes goes to the index, and comes back
	ui_arg = 1
	diff_stage_hunk()
	testing.expect_value(t, git("show", ":日本 a.txt"), "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16")
	testing.expect_value(t, len(cur_view().diff.hunks), 1) // read again
	diff_open(p, "HEAD", ":0")
	testing.expect_value(t, len(cur_view().diff.hunks), 1)
	ui_arg = 0
	diff_stage_hunk()
	testing.expect_value(t, git("diff", "--cached", "--stat"), "")
	testing.expect_value(t, cur_view().diff.note, "違いはありません")

	// a new file is all added, with nothing to stage piece by piece
	diff_open(pj(project_root, "new.txt"), ":0", "")
	testing.expect(t, cur_view().diff.whole, "one side only")
	testing.expect_value(t, len(cur_view().diff.hunks), 1)

	// closing leaves the file open
	for len(app.bufs) > 1 do close_tab(1)
	testing.expect(t, cur_buf() == file, "back to the file")

	// history: newest first, files of a commit, a rename
	git_run("mv", "日本 a.txt", "b.txt")
	git_status_refresh()
	for r in git_rows() do if r.kind == .File && r.staged && git_changes[r.change].x == 'R' do git_row_diff(r)
	testing.expect(t, cur_view().kind == .Diff && !cur_view().diff.whole, "a renamed file is compared with its old name")
	testing.expect_value(t, cur_view().diff.note, "違いはありません")
	git_run("commit", "-qam", "second | with \"quotes\"")
	git_status_refresh()
	hist_open()
	finish_jobs()
	h := &cur_view().hist
	testing.expect_value(t, len(h.commits), 2)
	testing.expect_value(t, h.commits[0].subject, "second | with \"quotes\"")
	testing.expect_value(t, h.commits[1].author, "T")
	testing.expect(t, strings.contains(h.commits[0].refs, "main"), h.commits[0].refs)
	hist_expand(&h.commits[0])
	hist_expand(&h.commits[1])
	testing.expect_value(t, len(h.commits[1].files), 1)
	testing.expect_value(t, h.commits[1].files[0].status, 'A')
	renamed := false
	for f in h.commits[0].files do if f.status == 'R' && f.old == p do renamed = true
	testing.expect(t, renamed, "the rename has its old name")
	first := strings.clone(h.commits[1].hash, context.temp_allocator)
	diff_open(p, strings.concatenate({first, "^"}, context.temp_allocator), first)
	testing.expect(t, cur_view().diff.whole, "the first commit has nothing before it")
	hist_open(pj(project_root, "b.txt"))
	finish_jobs()
	testing.expect_value(t, len(cur_view().hist.commits), 2) // follows the rename

	// stash and amend
	write(pj(project_root, "b.txt"), "changed\n")
	git_status_refresh()
	git_stash()
	finish_jobs()
	testing.expect_value(t, git("status", "--porcelain"), "")
	git_stash_pop()
	finish_jobs()
	testing.expect(t, strings.contains(git("status", "--porcelain"), "b.txt"), "back")
	git_msg = strings.clone("better")
	git_amend()
	finish_jobs()
	testing.expect_value(t, git("log", "--format=%s"), "better\nfirst")
	testing.expect_value(t, git("status", "--porcelain"), "")
}

@(test)
blame_line :: proc(t: ^testing.T) {
	testing.expect_value(t, blame_short("0000000000000000000000000000000000000000 1 1 1\nauthor x\n\tline"), "まだコミットされていません")
	s := blame_short("abc 1 1 1\nauthor Ann B\nauthor-time 1000000000\nsummary Fix it\nfilename x\n\tauthor Evil\n")
	testing.expect(t, strings.has_prefix(s, "Ann B, ") && strings.has_suffix(s, " 年前 · Fix it"), s)
}

@(test)
tasks_found :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	testing.expect_value(t, shell_quote("a/b-1.txt"), "a/b-1.txt")
	testing.expect_value(t, shell_quote("it's"), `'it'\''s'`)
	testing.expect_value(t, shell_quote(""), "''")

	one :: proc(src: string) -> (Task, bool) {
		v, err := json.parse(transmute([]u8)src, .JSON5, allocator = context.temp_allocator)
		if err != .None do return {}, false
		return task_from_zed(v, task_vars())
	}
	_, ok := one(`{"label": "x", "command": "run $ZED_FILE"}`)
	testing.expect(t, !ok, "no file is open")
	b := buf("hello world")
	delete(b.path)
	b.path = strings.clone(pj(project_root, "a $(touch pwned) 'q'.txt"))
	b.anchor, b.cur = {0, 0}, {0, 5}

	task: Task
	task, ok = one(`{"label": "Java", "command": "/app/bin/host-spawn", "args": ["sh", "-c", "exec \"$HOME/x\" \"$1\"", "x", "$ZED_SELECTED_TEXT"], "save": "all"}`)
	testing.expect(t, ok, "Zed's task")
	testing.expect_value(t, task.line, `sh -c 'exec "$HOME/x" "$1"' x hello`)
	// a hostile file name is data, both as an argument and inside a command
	for src in ([?]string{`{"label": "x", "command": "printf", "args": ["%s", "$ZED_FILENAME"]}`, `{"label": "x", "command": "printf %s \"$ZED_FILENAME\""}`, `{"label": "x", "command": "printf %s \"${ZED_FILENAME:none}\""}`}) {
		task, ok = one(src)
		testing.expect(t, ok, src)
		st, out, _, err := os.process_exec({command = {"/bin/sh", "-c", task.line}, working_dir = dir}, context.temp_allocator)
		testing.expect(t, err == nil && st.exit_code == 0, task.line)
		testing.expect_value(t, string(out), "a $(touch pwned) 'q'.txt")
	}
	testing.expect(t, !os.exists(pj(dir, "pwned")), "nothing ran")

	mk := make_targets("CC := gcc\nall: build\n\ncc main.c\n.PHONY: all\nbuild: main.c\n\t@echo a:b\ntest-1:\n%.o: %.c\n")
	testing.expect_value(t, strings.join(mk, " ", context.temp_allocator), "all build test-1")

	test_exe(dir, "npm", "")
	test_exe(dir, "python3", "")
	write(pj(project_root, "package.json"), `{"scripts": {"start": "x", "build": "y"}}`)
	os.make_directory_all(pj(project_root, ".zed"))
	write(pj(project_root, ".zed/tasks.json"), "// mine\n[{\"label\": \"Mine\", \"command\": \"echo hi\"},]")
	delete(b.path)
	b.path = strings.clone(pj(project_root, "sub dir/a.py"))
	names := make([dynamic]string, context.temp_allocator)
	for x in tasks_collect() do append(&names, x.label)
	testing.expect_value(t, strings.join(names[:], "|", context.temp_allocator), "a.py を実行|Mine|npm run build|npm run start")
}

@(test)
settings_file :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	defer {zed.settings = nil; settings_defaults(); app.sticky, app.blame = false, false}
	zed.settings, _ = json.parse(transmute([]u8)string(`{"buffer_font_size": 17.0, "soft_wrap": "editor_width", "git": {"inline_blame": {"enabled": false}}}`), allocator = context.temp_allocator)
	settings_load()
	testing.expect_value(t, zed.font_size, 17)
	testing.expect(t, app.wrap && !app.blame && app.sticky, "Zed's values, our defaults")
	for s in SETTINGS do if s.name == "font_size" {
		s.num^ = 20
		settings_set(s)
	} else if s.name == "soft_wrap" {
		s.on^ = false
		settings_set(s)
	}
	settings_defaults()
	settings_load()
	testing.expect_value(t, zed.font_size, 20)
	testing.expect(t, !app.wrap, "ours wins")
	pref_set("settings", "font_size=9999\nsoft_wrap=on\njunk\n=x\n")
	settings_load()
	testing.expect_value(t, zed.font_size, 48)
}

@(test)
snippet_text :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, body, want: string, parts: []Snip_Part) {
		text, ps := snippet_parse(body, proc(name: string) -> string {return "F" if name == "TM_FILENAME" else ""})
		testing.expect_value(t, text, want)
		testing.expect_value(t, len(ps), len(parts))
		for p, i in parts do if i < len(ps) do testing.expect_value(t, ps[i], p)
	}
	check(t, "for ${1:i} in $2:\n\t$0", "for i in :\n\t", {{1, 4, 5}, {2, 9, 9}, {0, 12, 12}})
	check(t, "${1:a ${2:b} c}!", "a b c!", {{1, 0, 5}, {2, 2, 3}})
	check(t, "${1|x,y|} \\$5 \\} $ $TM_FILENAME ${TM_FILENAME:no} ${NOPE:yes}", "x $5 } $ F F yes", {{1, 0, 1}})
	check(t, "${1:unclosed", "unclosed", {{1, 0, 8}})
	check(t, "${", "${", {})
	check(t, "$99999999999999999999", "", {{9999, 0, 0}})
}

@(test)
snippet_tabs :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	b := buf("    f")
	// $1 twice: both are typed together
	snippet_insert(b, {0, 4}, {0, 5}, "for ${1:i} in $2 {\n\t$1;\n}$0")
	testing.expect_value(t, buffer_text(b), "    for i in  {\n        i;\n    }")
	testing.expect_value(t, len(b.extra), 1)
	each_caret(b, proc(b: ^Buffer) {insert_text(b, "k")})
	each_caret(b, proc(b: ^Buffer) {insert_text(b, "2")})
	testing.expect_value(t, buffer_text(b), "    for k2 in  {\n        k2;\n    }")
	testing.expect(t, snippet_next(b, 1), "to $2")
	testing.expect_value(t, b.cur, Pos{0, 14})
	testing.expect_value(t, len(b.extra), 0)
	insert_text(b, "xs")
	testing.expect(t, snippet_next(b, -1), "back to $1")
	testing.expect_value(t, text_range(b, b.anchor, b.cur), "k2")
	testing.expect(t, snippet_next(b, 1) && snippet_next(b, 1), "to the end")
	testing.expect_value(t, b.cur, Pos{2, 5})
	testing.expect(t, !snippet_next(b, 1), "over: Tab is Tab again")

	// leaving the place ends it
	snippet_insert(b, b.cur, b.cur, " $1 $2")
	b.cur, b.anchor = {0, 0}, {0, 0}
	testing.expect(t, !snippet_next(b, 1), "the caret went elsewhere")

	// neighbours: what is typed in $1 stays out of $2
	set_text(b, "")
	b.cur, b.anchor = {}, {}
	snippet_insert(b, {}, {}, "$1$2")
	insert_text(b, "a")
	insert_text(b, "b")
	snippet_next(b, 1)
	testing.expect_value(t, b.cur, Pos{0, 2})
	testing.expect(t, !has_sel(b), "nothing selected")
}

@(test)
snippet_lists :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	os.make_directory_all(pj(zed.config, "snippets"))
	write(pj(zed.config, "snippets", "snippets.json"), "// all\n{\"Log\": {\"prefix\": [\"log\", \"print\"], \"body\": [\"log($1)\", \"$0\"]}, \"Bad\": 3,}")
	b := buf("lo")
	b.cur, b.anchor = {0, 2}, {0, 2}
	testing.expect_value(t, len(snippets_for(b)), 2)
	testing.expect(t, buffer_words(b), "a snippet is a candidate")
	testing.expect_value(t, len(app.comps), 1)
	accept_completion(b)
	testing.expect_value(t, buffer_text(b), "log()\n")
	testing.expect_value(t, b.cur, Pos{0, 4})
	app.comps, app.shown = nil, nil
	snippets_forget()
}

@(test)
markdown_text :: proc(t: ^testing.T) {
	flat :: proc(s: string) -> (text: string, styles: []Md_Styles, links: [dynamic]string) {
		links.allocator = context.temp_allocator
		sb := strings.builder_make(context.temp_allocator)
		st := make([dynamic]Md_Styles, context.temp_allocator)
		for c in md_inline(s, &links) {
			strings.write_rune(&sb, c.r)
			append(&st, c.st)
		}
		return strings.to_string(sb), st[:], links
	}
	context.allocator = context.temp_allocator
	s, st, links := flat("a **b** `*c*` snake_case_x 2 * 3 * 4")
	testing.expect_value(t, s, "a b *c* snake_case_x 2 * 3 * 4")
	testing.expect_value(t, st[2], Md_Styles{.Bold})
	testing.expect_value(t, st[5], Md_Styles{.Code})
	testing.expect_value(t, st[12], Md_Styles{})
	s, st, links = flat("[![b](i.png)](https://x.y) see https://a.b/c. [t](d.md \"T\")")
	testing.expect_value(t, s, "[画像: b] see https://a.b/c. t")
	testing.expect_value(t, strings.join(links[:], " ", context.temp_allocator), "https://x.y https://a.b/c d.md")
	for bad in ([?]string{"[", "![", "[x](", "**", "`", "*", "[a](b", "<", "\\", "あ*"}) {
		s, _, _ = flat(bad)
		testing.expect_value(t, s, bad)
	}
	testing.expect_value(t, len(table_cells("| a | `x|y` | c\\|d |")), 3)
	testing.expect(t, is_table_rule("|---|:-:|") && !is_table_rule("---") && !is_table_rule("a | b"), "table rule")
}

@(test)
sticky_headers :: proc(t: ^testing.T) {
	app.bufs, app.active, app.wrap = nil, 0, false
	defer app.bufs, app.sticky, app.active = nil, false, 0
	b := buf("class A\n{\n    f()\n    {\n        x\n\n        y\n    }\n}\nz")
	app.sticky = true
	a := sticky_above(b, 6)
	testing.expect_value(t, len(a), 2)
	testing.expect_value(t, a[0], 0)
	testing.expect_value(t, a[1], 2)
	testing.expect_value(t, len(sticky_above(b, 9)), 0)
	testing.expect_value(t, len(sticky_above(b, 5)), 2) // a blank line belongs to what follows
	b.scroll_y = 4
	testing.expect_value(t, len(sticky_lines(b)), 2)
	b.scroll_y = 1
	testing.expect_value(t, len(sticky_lines(b)), 0) // the first line below is a "{" at the left edge
}

// What goes to a language server and what comes back, without the server.
@(test)
lsp_symbols_and_resolve :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	fd: [2]posix.FD
	posix.pipe(&fd)
	defer {posix.close(fd[0]); posix.close(fd[1])}
	posix.fcntl(fd[0], .SETFL, posix.fcntl(fd[0], .GETFL) | i32(posix.O_NONBLOCK))
	sent :: proc(fd: posix.FD) -> string {
		buf := make([]u8, 65536, context.temp_allocator)
		n := posix.read(fd, &buf[0], len(buf))
		return string(buf[:max(n, 0)])
	}
	answer :: proc(s: ^Server, body: string) {
		msg, err := json.parse(transmute([]u8)body, parse_integers = true, allocator = context.temp_allocator)
		if err == .None do handle(s, msg)
	}
	servers = nil
	defer servers = nil
	s := new(Server)
	s^ = {in_fd = fd[1], ready = true, can_symbols = true, can_resolve = true}
	servers["fake"] = s

	picker_open(.Symbols, "", make([dynamic]Pick))
	append(&app.input, "Ma\"in")
	run_search()
	out := sent(fd[0])
	testing.expect(t, strings.contains(out, `"workspace/symbol"`) && strings.contains(out, `{"query":"Ma\"in"}`), out)
	answer(s, `{"id":1,"result":[{"name":"Main","containerName":"App","location":{"uri":"file:///p/a%20b.py","range":{"start":{"line":4,"character":2},"end":{"line":4,"character":6}}}},{"name":"NoPlace"}]}`)
	testing.expect_value(t, len(app.hits), 1)
	testing.expect_value(t, app.picks[0].path, "/p/a b.py")
	testing.expect_value(t, app.picks[0].line, 4)
	app.mode = .Edit
	run_search()
	sent(fd[0])
	answer(s, `{"id":2,"result":[]}`)
	testing.expect_value(t, len(app.picks), 1) // the picker is closed: a late answer changes nothing

	// an action without its edit is completed by the server first, once
	b := buf("old\n")
	delete(b.path)
	b.path = strings.clone(pj(project_root, "a.txt"))
	write(b.path, "old\n")
	lsp_run_action(s, `{"title":"Fix","data":{"id":7}}`)
	out = sent(fd[0])
	testing.expect(t, strings.contains(out, `"codeAction/resolve"`) && strings.contains(out, `"data":{"id":7}`), out)
	answer(s, strings.concatenate({`{"id":3,"result":{"title":"Fix","edit":{"changes":{"`, uri(b.path), `":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"newText":"new"}]}}}}`}, context.temp_allocator))
	testing.expect_value(t, buffer_text(b), "new\n")
	lsp_run_action(s, `{"title":"Fix"}`, resolved = true)
	testing.expect_value(t, sent(fd[0]), "")
}
