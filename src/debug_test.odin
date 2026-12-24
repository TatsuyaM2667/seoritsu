package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
write :: proc(path, s: string) {_ = os.write_entire_file(path, transmute([]u8)s)}

@(private = "file")
fresh :: proc(dir: string) {
	app.bufs, app.active, app.files, app.mode, app.S, panes = nil, 0, nil, .Edit, 1, nil
	app.input, app.saving, app.format_only, app.toast, app.expanded, app.tree, app.panel_on = nil, nil, nil, "", nil, nil, false
	app.comps, app.shown, app.nav, app.nav_i, app.picks, app.hits, app.pick_kind, app.hover = nil, nil, nil, 0, nil, nil, .Files, ""
	app.panel_mode, app.panel_focus, app.panel_scroll, app.panel_sel, term.focus = .Files, false, 0, 0, false
	jobs, git_busy, git_msg, git_note = nil, false, "", ""
	git_branch, git_root, git_remote, git_status, git_changes = "", "", "", nil, nil
	snippet_files, task_label, task_known, closed_tabs = nil, "", false, nil
	breaks, dbg, dbg_out, dbg_building = nil, {}, nil, false
	key_wait = -1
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
buf :: proc(path, text: string) -> ^Buffer {
	b := new(Buffer)
	b.path, b.tab_size, b.want_x = strings.clone(path), 4, -1
	set_text(b, text)
	append(&app.bufs, b)
	app.active = len(app.bufs) - 1
	return b
}

@(private = "file")
parse :: proc(s: string) -> json.Value {
	v, _ := json.parse(transmute([]u8)s, parse_integers = true, allocator = context.temp_allocator)
	return v
}

@(test)
conflicts :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	TEXT :: "a\n<<<<<<< HEAD\nours\n||||||| base\nwas\n=======\ntheirs 1\ntheirs 2\n>>>>>>> other\nz\n<<<<<<< HEAD\n=======\nnew\n>>>>>>> other"
	b := buf("/x/a.txt", TEXT)
	testing.expect_value(t, len(conflicts_of(b)), 2)
	conflict_take(b, 4, .Ours)
	testing.expect_value(t, buffer_text(b), "a\nours\nz\n<<<<<<< HEAD\n=======\nnew\n>>>>>>> other")
	conflict_take(b, 3, .Ours) // our side is empty: nothing stays, not even a blank line
	testing.expect_value(t, buffer_text(b), "a\nours\nz")
	testing.expect_value(t, len(conflicts_of(b)), 0)
	undo(b)
	undo(b)
	testing.expect_value(t, buffer_text(b), TEXT) // one undo step each
	conflict_take(b, 1, .Both)
	testing.expect(t, strings.has_prefix(buffer_text(b), "a\nours\ntheirs 1\ntheirs 2\nz\n"), buffer_text(b))
	conflict_next(b)
	testing.expect_value(t, b.cur.line, 5)
	conflict_take(b, 5, .Theirs)
	testing.expect_value(t, buffer_text(b), "a\nours\ntheirs 1\ntheirs 2\nz\nnew")
	// a heading underline or a lone marker is no conflict
	c := buf("/x/b.md", "Title\n=======\n>>>>>>> x\n<<<<<<<< y\n=======\n>>>>>>> z")
	testing.expect_value(t, len(conflicts_of(c)), 0)
}

@(test)
local_history :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	p := pj(project_root, "a.txt")
	write(p, "one\n")
	b := open_file(p)
	replace(b, {0, 0}, {0, 3}, "two")
	finish_save(b)
	list := saves_list(p)
	testing.expect_value(t, len(list), 2) // the version before our first save, too
	mode, _ := os.stat(pj(saves_dir(p), fmt.tprint(list[0])), context.temp_allocator)
	testing.expect_value(t, mode.mode, os.Permissions{.Read_User, .Write_User})
	finish_save(b)
	testing.expect_value(t, len(saves_list(p)), 2) // the same text is kept once

	// compare and bring back
	diff_open(p, pj(saves_dir(p), fmt.tprint(list[1])), "")
	d := &cur_view().diff
	testing.expect_value(t, len(d.hunks), 1)
	testing.expect(t, strings.contains(rev_name(d.old_rev), "の保存"))
	saves_restore()
	testing.expect_value(t, buffer_text(cur_buf()), "one\n")
	testing.expect(t, cur_buf().dirty)
	data, _ := os.read_entire_file(p, context.temp_allocator)
	testing.expect_value(t, string(data), "two\n") // not saved by itself

	// only the newest ones stay
	for i in 0 ..< 60 do write(pj(saves_dir(p), fmt.tprint(1000 + i)), "x")
	finish_save(cur_buf())
	testing.expect_value(t, len(saves_list(p)), SAVES_MAX)

	s := open_file(pj(project_root, ".env"))
	replace(s, {}, {}, "TOKEN=1")
	finish_save(s)
	testing.expect_value(t, len(saves_list(s.path)), 0)
}

@(test)
own_keys :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	defer {
		os.remove(pj(state_dir(), "keys"))
		keymap_load()
	}
	keymap_load()
	find :: proc(name: string) -> int {
		for c, i in COMMANDS do if c.name == name do return i
		return -1
	}
	hist, save := find("保存の履歴"), find("保存")
	keymap_choose(hist)
	on_key(Ev{kind = .Key, key = 'x', text = "x"}) // would make x impossible to type
	testing.expect_value(t, key_wait, hist)
	on_key(Ev{kind = .Key, key = 0xffe3, mods = {.Ctrl}}) // Ctrl alone
	testing.expect_value(t, key_wait, hist)
	on_key(Ev{kind = .Key, key = 's', mods = {.Ctrl}})
	testing.expect_value(t, key_wait, -1)
	testing.expect_value(t, key_label(COMMANDS[hist]), "Ctrl+S")
	testing.expect_value(t, COMMANDS[save].key, 0)
	keymap_load() // from the file
	testing.expect_value(t, key_label(COMMANDS[hist]), "Ctrl+S")
	testing.expect_value(t, COMMANDS[save].key, 0)
	// the second of two shortcuts of one command
	redo2 := find("やり直し") + 1
	testing.expect_value(t, COMMANDS[redo2].name, "やり直し")
	keymap_choose(redo2)
	on_key(Ev{kind = .Key, key = 0xffc3})
	keymap_load()
	testing.expect_value(t, key_label(COMMANDS[redo2]), "F6")
	testing.expect_value(t, key_label(COMMANDS[redo2 - 1]), "Ctrl+Shift+Z")
	keymap_choose(-1)
	testing.expect_value(t, key_label(COMMANDS[save]), "Ctrl+S")
	keymap_load()
	testing.expect_value(t, key_label(COMMANDS[save]), "Ctrl+S")
}

@(test)
github_lists :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	testing.expect_value(t, gh_checks(parse(`[{"status":"COMPLETED","conclusion":"SUCCESS"},{"status":"COMPLETED","conclusion":"SKIPPED"}]`)), GH_State.Good)
	testing.expect_value(t, gh_checks(parse(`[{"state":"SUCCESS"},{"status":"IN_PROGRESS","conclusion":""}]`)), GH_State.Waiting)
	testing.expect_value(t, gh_checks(parse(`[{"status":"QUEUED"},{"status":"COMPLETED","conclusion":"FAILURE"}]`)), GH_State.Bad)
	testing.expect_value(t, gh_checks(nil), GH_State.None)
	test_exe(dir, "gh", `echo "$@" >> "$HOME/gh.log"
case "$1 $2" in
"pr list") echo '[{"number":7,"title":"Fix {it}","author":{"login":"kim"},"headRefName":"fix","isDraft":true,"reviewDecision":"APPROVED","statusCheckRollup":[],"updatedAt":"2026-12-01T00:00:00Z","url":"https://github.com/o/r/pull/7"}]';;
"run list") echo '[{"databaseId":51612710138,"displayTitle":"CI","status":"completed","conclusion":"failure","headBranch":"main","workflowName":"Build","createdAt":"2026-12-24T15:15:38Z","url":"https://github.com/o/r/actions/runs/51612710138"}]';;
"issue list") echo "error: no issues here" >&2; exit 1;;
esac`)
	wait :: proc() {
		for _ in 0 ..< 1000 {
			job_poll()
			if len(jobs) == 0 do return
			time.sleep(5 * time.Millisecond)
		}
	}
	git_remote = "git@github.com:o/r.git"
	defer git_remote = ""
	gh_view_open()
	v := cur_view()
	wait()
	testing.expect_value(t, len(v.gh.items[.Pulls]), 1)
	it := v.gh.items[.Pulls][0]
	testing.expect_value(t, it.title, "Fix {it}")
	testing.expect(t, strings.contains(it.meta, "#7   kim   fix") && strings.contains(it.meta, "下書き   承認済み"), it.meta)
	v.gh.list = .Runs
	gh_view_load(v)
	wait()
	testing.expect_value(t, v.gh.items[.Runs][0].id, "51612710138")
	testing.expect_value(t, v.gh.items[.Runs][0].state, GH_State.Bad)
	v.gh.list = .Issues
	gh_view_load(v)
	wait()
	testing.expect_value(t, v.gh.note[.Issues], "error: no issues here")
	// merging asks how first
	v.gh.list = .Pulls
	menu.on = false
	ui_arg = 0
	defer menu.items, menu.path, menu.on = nil, "", false
	menu.items, menu.path = nil, ""
	status_buttons = nil
	for b in ([?]int{0}) do ui_arg = b
	gh_merge("7", "--squash")
	wait()
	log, _ := os.read_entire_file(pj(dir, "gh.log"), context.temp_allocator)
	testing.expect(t, strings.contains(string(log), "pr merge 7 --squash"), string(log))
}

@(test)
breakpoints_move :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	p := pj(project_root, "a.py")
	write(p, "a\nb\nc\nd\n")
	b := open_file(p)
	break_toggle(b, 2)
	line :: proc() -> int {return breaks[0].line}
	replace(b, {0, 0}, {0, 0}, "new\n")
	testing.expect_value(t, line(), 3)
	replace(b, {3, 1}, {3, 1}, "\n") // Enter at the end of its line
	testing.expect_value(t, line(), 3)
	replace(b, {3, 0}, {3, 0}, "\n") // Enter at its start: the text moves down
	testing.expect_value(t, line(), 4)
	replace(b, {1, 0}, {3, 0}, "")
	testing.expect_value(t, line(), 2)
	write(p, "1\n2\n3\n4\n5\n")
	b.dirty = false
	testing.expect(t, buffer_reload(b)) // another program wrote it
	testing.expect_value(t, line(), 2)
	break_toggle(b, 2)
	testing.expect_value(t, len(breaks), 0)
	c := buf("/x/notes.md", "x")
	break_toggle(c, 0)
	testing.expect_value(t, len(breaks), 0)
	d := buf("/x/e.py", "print(self.items.count, add(3), 12)")
	testing.expect_value(t, dbg_expr_at(d, {0, 19}), "self.items.count")
	testing.expect_value(t, dbg_expr_at(d, {0, 12}), "self.items")
	testing.expect_value(t, dbg_expr_at(d, {0, 25}), "") // a call is never run by pointing at it
	testing.expect_value(t, dbg_expr_at(d, {0, 33}), "")
}

@(test)
debug_configs :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	test_exe(dir, "make", "")
	os.make_directory_all(pj(project_root, ".zed"))
	write(pj(project_root, ".zed/debug.json"), `[
	// Zed allows comments
	{"label": "Server", "adapter": "Debugpy", "request": "launch", "module": "app", "args": ["--port", "80"], "cwd": "$ZED_WORKTREE_ROOT", "env": {"A": "x\"y"}},
	{"label": "Tool", "adapter": "CodeLLDB", "program": "bin/tool", "build": {"command": "make", "args": ["a b"]}, "stopOnEntry": true},
	{"label": "Attach", "adapter": "GDB", "request": "attach"},
	{"label": "Web", "adapter": "JavaScript", "program": "x.js"},
	]`)
	testing.expect_value(t, open_file(pj(project_root, "sub/../it's.py")).path, pj(project_root, "it's.py")) // a file that is not there yet
	c := dbg_confs()
	testing.expect_value(t, len(c), 3)
	if len(c) != 3 do return
	testing.expect_value(t, c[0].label, "it's.py をデバッグ")
	v := parse(dbg_launch_json(c[1]))
	testing.expect_value(t, str(obj(v, "module")), "app")
	testing.expect_value(t, str(obj(obj(v, "env"), "A")), `x"y`)
	args, _ := obj(v, "args").(json.Array)
	testing.expect_value(t, len(args), 2)
	testing.expect_value(t, c[2].program, pj(project_root, "bin/tool"))
	testing.expect_value(t, c[2].build, "make 'a b'")
	entry, _ := obj(parse(dbg_launch_json(c[2])), "stopOnEntry").(json.Boolean)
	testing.expect(t, entry)
}

// The conversation without an adapter: what is sent, and what the answers do.
@(test)
debug_protocol :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	p := pj(project_root, "a.py")
	write(p, "x = 1\ny = 2\nz = 3\n")
	b := open_file(p)
	break_toggle(b, 1)
	breaks[0].cond = strings.clone(`x == "1"`)
	up, down: [2]posix.FD
	posix.pipe(&up)
	posix.pipe(&down)
	defer {posix.close(up[0]); posix.close(down[1])}
	for fd in ([2]posix.FD{up[0], down[0]}) do posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | i32(posix.O_NONBLOCK))
	sent :: proc(fd: posix.FD) -> string {
		buf := make([]u8, 65536, context.temp_allocator)
		n := posix.read(fd, &buf[0], len(buf))
		return string(buf[:max(n, 0)])
	}
	say :: proc(fd: posix.FD, body: string) {
		rpc_send(fd, body)
		dbg_poll()
	}
	dbg.launch = strings.clone(`{"program":"a.py"}`)
	dbg_begin(0, up[1], down[0])
	testing.expect(t, strings.contains(sent(up[0]), `"command":"initialize"`))
	say(down[1], `{"type":"response","request_seq":1,"success":true,"command":"initialize","body":{"exceptionBreakpointFilters":[{"filter":"raised","default":false},{"filter":"uncaught","default":true}]}}`)
	testing.expect(t, strings.contains(sent(up[0]), `"command":"launch","arguments":{"program":"a.py"}`))
	say(down[1], `{"type":"event","event":"initialized"}`)
	out := sent(up[0])
	testing.expect(t, strings.contains(out, `"breakpoints":[{"line":2,"condition":"x == \"1\""}]`), out)
	testing.expect(t, strings.contains(out, `{"filters":["uncaught"]}`) && strings.contains(out, `"configurationDone"`), out)
	say(down[1], `{"type":"response","request_seq":3,"success":true,"body":{"breakpoints":[{"id":5,"verified":false}]}}`)
	testing.expect(t, !breaks[0].ok)
	say(down[1], `{"type":"event","event":"breakpoint","body":{"breakpoint":{"id":5,"verified":true}}}`)
	testing.expect(t, breaks[0].ok)
	say(down[1], `{"type":"event","event":"output","body":{"category":"telemetry","output":"secret"}}`)
	say(down[1], `{"type":"event","event":"output","body":{"category":"stdout","output":"hello\n"}}`)
	testing.expect_value(t, len(dbg_out), 1)
	say(down[1], `{"type":"event","event":"stopped","body":{"reason":"breakpoint","threadId":9}}`)
	testing.expect(t, strings.contains(sent(up[0]), `"stackTrace","arguments":{"threadId":9`))
	say(down[1], fmt.tprintf(`{{"type":"response","request_seq":%d,"success":true,"body":{{"stackFrames":[{{"id":1,"name":"lib","line":4,"source":{{"path":"/no/such.py"}}}},{{"id":2,"name":"main","line":2,"source":{{"path":%s}}}}]}}}}`, dbg.next_id, q(p)))
	testing.expect_value(t, dbg.frame, 1) // the first one that has source
	testing.expect_value(t, dbg_line(b), 1)
	testing.expect_value(t, b.cur.line, 1)
	say(down[1], fmt.tprintf(`{{"type":"response","request_seq":%d,"success":true,"body":{{"scopes":[{{"name":"Locals","variablesReference":4}},{{"name":"Globals","variablesReference":5}}]}}}}`, dbg.next_id))
	say(down[1], fmt.tprintf(`{{"type":"response","request_seq":%d,"success":true,"body":{{"variables":[{{"name":"x","value":"[1]","variablesReference":6}},{{"name":"y","value":"2","variablesReference":0}}]}}}}`, dbg.next_id))
	testing.expect_value(t, len(dbg.vars), 4)
	testing.expect_value(t, dbg.vars[3].name, "Globals")
	dbg_var_toggle(1)
	say(down[1], fmt.tprintf(`{{"type":"response","request_seq":%d,"success":true,"body":{{"variables":[{{"name":"0","value":"1"}}]}}}}`, dbg.next_id))
	testing.expect_value(t, dbg.vars[2].depth, 2)
	sent(up[0])
	dbg_over()
	testing.expect(t, strings.contains(sent(up[0]), `"next","arguments":{"threadId":9}`))
	testing.expect_value(t, len(dbg.vars), 0)
	testing.expect_value(t, dbg_line(b), -1)
	dbg_over() // it runs: nothing to step
	testing.expect_value(t, sent(up[0]), "")
	say(down[1], `{"type":"request","seq":77,"command":"startDebugging","arguments":{}}`)
	testing.expect(t, strings.contains(sent(up[0]), `"request_seq":77,"command":"startDebugging","success":false`))
	say(down[1], `{"type":"event","event":"terminated"}`)
	testing.expect(t, strings.contains(sent(up[0]), `"disconnect","arguments":{"terminateDebuggee":true}`))
	testing.expect(t, dbg.on)
	dbg.bye = 1 // it never leaves
	dbg_poll()
	testing.expect(t, !dbg.on && !breaks[0].ok)
}

// With a real adapter: SEORITSU_DAP=<folder with debugpy>, or SEORITSU_DAP=native with gdb / lldb-dap and cc.
@(test)
debug_real :: proc(t: ^testing.T) {
	real := os.get_env("SEORITSU_DAP", context.temp_allocator)
	if real == "" do return
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	defer {
		term_close_all()
		term, terms, term_i = {}, nil, 0
	}
	term, terms, term_i = {}, nil, 0
	app.W, app.H = 1200, 800
	native := real == "native"
	p := pj(project_root, "a.c" if native else "a.py")
	write(p, "#include <stdio.h>\nint add(int n) {\n    int total = 0;\n    for (int i = 0; i < n; i++)\n        total += i;\n    return total;\n}\nint main(void) {\n    printf(\"sum %d\\n\", add(4));\n    return 0;\n}\n" if native else
		"import os\ndef add(n):\n    total = 0\n    for i in range(n):\n        total += i\n    return total\nif 1:\n    r = add(4)\n    open('out.txt', 'w').write(str(r))\n")
	if !native {
		os.make_directory_all(data_dir())
		testing.expect(t, os.symlink(real, pj(data_dir(), "debugpy")) == nil)
	}
	b := open_file(p)
	break_toggle(b, 4)
	breaks[0].cond = strings.clone("i == 2")
	until :: proc(done: proc() -> bool) -> bool {
		for _ in 0 ..< 3000 {
			job_poll()
			dbg_poll()
			term_poll_all()
			if done() do return true
			time.sleep(5 * time.Millisecond)
		}
		return false
	}
	c, ok := dbg_file_conf(p)
	testing.expect(t, ok)
	dbg_run(c)
	ready :: proc() -> bool {
		for v in dbg.vars do if v.name == "total" do return true
		return false
	}
	ok = until(ready)
	testing.expect(t, ok, fmt.tprintf("%v %s %v", dbg.on, app.toast, dbg_out[:]))
	if !ok do return
	value :: proc(name: string) -> string {
		for v in dbg.vars do if v.name == name do return v.value
		return "?"
	}
	testing.expect_value(t, value("i"), "2") // the condition held it back twice
	testing.expect_value(t, value("total"), "1")
	testing.expect_value(t, dbg_line(b), 4)
	testing.expect_value(t, dbg.frames[1].name, "main" if native else "<module>")
	testing.expect(t, breaks[0].ok)
	dbg_eval("total + 40")
	testing.expect(t, until(proc() -> bool {return len(dbg_out) > 0 && strings.contains(dbg_out[len(dbg_out) - 1], "41")}), fmt.tprint(dbg_out[:]))
	dbg_over()
	testing.expect(t, until(ready))
	testing.expect_value(t, value("total"), "3")
	dbg_outof()
	testing.expect(t, until(proc() -> bool {return len(dbg.frames) == 1 || (dbg.stopped && len(dbg.frames) > 0 && dbg.frames[0].name != "add")}))
	dbg_continue()
	testing.expect(t, until(proc() -> bool {return !dbg.on}))
	if native do testing.expect(t, strings.contains(strings.join(dbg_out[:], "\n", context.temp_allocator), "sum 6"), fmt.tprint(dbg_out[:]))
	else {
		out, _ := os.read_entire_file(pj(project_root, "out.txt"), context.temp_allocator)
		testing.expect_value(t, string(out), "6")
	}
}
