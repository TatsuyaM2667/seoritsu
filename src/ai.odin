package main

// AI panel: questions go to the user's own AI command (claude / copilot / opencode / agy, already logged in),
// one process per question, the answer streams back as JSON lines. Read-only on purpose: it can look
// at the project's files but not run commands or write; changes are made by the editor (ai_edit.odin). None of them asks whether the folder is
// trusted when it runs like this, so the project's own settings, hooks, plugins and MCP servers must
// not be loaded either (checked against a repository with hostile ones, see ai_command).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

AI_Kind :: enum {Claude, Copilot, Opencode, Agy}

AI_INFO := [AI_Kind]struct {
	title, exe: string,
	accent:     u32,
} {
	.Claude   = {"Claude Code", "claude", 0xD97757},
	.Copilot  = {"GitHub Copilot", "copilot", 0x8957E5},
	.Opencode = {"opencode", "opencode", 0xFAB283},
	.Agy      = {"Antigravity", "agy", 0x3186FF},
}

AI_Role :: enum {User, Assistant}

AI_Msg :: struct {
	role: AI_Role,
	text: string,
}

ai: struct {
	kind:       AI_Kind,
	items:      [dynamic]AI_Msg,
	busy:       bool,
	pid:        posix.pid_t,
	fd:         posix.FD,
	rbuf:       [dynamic]u8,
	session:    string, // conversation to continue, "" = a new one
	tool:       string, // what it is doing right now
	step:       int, // agy: the step whose text is arriving
	noise:      [dynamic]u8, // output that is not JSON: the reason when it fails to start
	max_scroll: f32,
	splash:     i64, // ticks_ms when the launch animation started, 0 = not playing
	greeted:    bool, // it has played for this conversation
	done:       bool, // the answer arrived completely
	report:     string, // what became of its last changes, told with the next question
}

AI_MAX_SELECTION :: 16 * 1024 // well below a pipe's buffer, so writing the question never blocks the window
AI_MAX_UNSAVED :: 24 * 1024 // bytes of unsaved files sent along
AI_MAX_FILES :: 24 * 1024 // bytes of file names given to agy

ai_pref_path :: proc() -> string {return pj(state_dir(), "ai")}

// The saved choice, else the first installed one.
ai_load :: proc() {
	saved, _ := os.read_entire_file(ai_pref_path(), context.temp_allocator)
	for info, k in AI_INFO do if info.exe == strings.trim_space(string(saved)) {
		ai.kind = k
		return
	}
	for info, k in AI_INFO do if p := find_app(info.exe); p != "" {
		delete(p)
		ai.kind = k
		return
	}
}

ai_choose :: proc() {
	items := make([dynamic]Pick)
	for info, k in AI_INFO {
		p := find_app(info.exe)
		detail := "インストールされていません" if p == "" else "使用中" if k == ai.kind else ""
		delete(p)
		append(&items, Pick{label = strings.clone(info.title), detail = strings.clone(detail), path = strings.clone(info.exe)})
	}
	picker_open(.AI, "使う AI を選ぶ… (会話は新しくなります)", items)
}

ai_set :: proc(exe: string) {
	for info, k in AI_INFO do if info.exe == exe && k != ai.kind {
		ai_clear()
		ai.kind = k
		_ = os.write_entire_file(ai_pref_path(), transmute([]u8)exe)
	}
	ai_show()
}

// Its own program is an optional package of the npm one.
copilot_cli_install :: proc() {
	npm_install("Copilot CLI をインストール中…", {"@github/copilot"}, proc(ok: bool, out: string) {
		toast("Copilot CLI を入れました。質問できます" if ok else job_error(out))
	}, optional = true)
}

ai_clear :: proc() {
	ai_stop()
	for m in ai.items do delete(m.text)
	clear(&ai.items)
	delete(ai.session)
	delete(ai.report)
	ai.session, ai.report, ai.splash, ai.greeted = "", "", 0, false
}

ai_new :: proc() {
	ai_clear()
	ai_show()
}

// Scrolled to the end; a new conversation starts with the launch animation.
ai_show :: proc() {
	app.panel_on, app.panel_mode, app.panel_scroll, ai.max_scroll = true, .AI, 0, 0
	if len(ai.items) == 0 && !ai.greeted do ai.splash, ai.greeted = ticks_ms(), true
}

ai_animating :: proc() -> bool {return ai.splash != 0 && app.panel_on && app.panel_mode == .AI}

ai_toggle :: proc() {
	if app.panel_on && app.panel_mode == .AI do app.panel_mode = .Files
	else do ai_show()
}

ai_prompt :: proc() {
	if ai.busy {
		toast("返答を待っています (「AI: 停止」で中断できます)")
		return
	}
	prompt_open("質問 (ファイル名と選択範囲も送ります)", 0xe6a9, "", ai_submit)
}

// The question plus what the user is looking at.
ai_question :: proc(q: string) -> string {
	sb := strings.builder_make(context.temp_allocator)
	if ai.session == "" {
		strings.write_string(&sb, AI_EDIT_RULES)
		fmt.sbprintf(&sb, "[The project root is %s]\n", project_root)
		if ai.kind == .Agy { // it runs outside the project and can only read files, not list them
			fmt.sbprintf(&sb, "[Read its files by absolute path. Listing and searching are not possible; these are its files:]\n")
			collect_files()
			end := len(sb.buf) + AI_MAX_FILES
			for f in app.files {
				if len(sb.buf) > end {
					strings.write_string(&sb, "[... more files, not listed]\n")
					break
				}
				fmt.sbprintln(&sb, rel_path(f))
			}
			strings.write_string(&sb, "[End of files]\n")
		}
	}
	if b := cur_buf(); b != nil {
		fmt.sbprintf(&sb, "[Editor: %s, line %d]\n", rel_path(b.path), b.cur.line + 1)
		if has_sel(b) {
			a, z := order(b.anchor, b.cur)
			sel := text_range(b, a, z)
			cut := len(sel) > AI_MAX_SELECTION
			if cut do sel = strings.to_valid_utf8(sel[:AI_MAX_SELECTION], "", context.temp_allocator)
			fmt.sbprintf(&sb, "[Selected lines %d-%d%s]\n%s\n[End of selection]\n", a.line + 1, z.line + 1, ", truncated" if cut else "", sel)
		}
	}
	// the files on disk are older than what the editor shows (its own last changes, too)
	left := AI_MAX_UNSAVED
	for b in all_bufs() do if b.dirty && is_under(b.path, project_root) {
		if t := buffer_text(b); len(t) <= left {
			left -= len(t)
			fmt.sbprintf(&sb, "[%s is not saved; use this text, not the file on disk]\n%s\n[End of %s]\n", rel_path(b.path), t, rel_path(b.path))
		} else do fmt.sbprintf(&sb, "[%s has unsaved changes that are not on disk]\n", rel_path(b.path))
	}
	if ai.report != "" do fmt.sbprintf(&sb, "[Result of your last changes: %s]\n", ai.report)
	fmt.sbprintf(&sb, "\n%s", q)
	return strings.to_string(sb)
}

AI_Command :: struct {
	argv:  [dynamic]string,
	env:   [][2]string,
	cwd:   string,
	stdin: string,
}

ai_command :: proc(exe, question: string) -> (c: AI_Command) {
	c.argv.allocator = context.temp_allocator
	c.cwd = project_root
	append(&c.argv, exe)
	switch ai.kind {
	case .Claude:
		append(&c.argv, "-p", "--restricted", "--strict-mcp-config", "--tools", "Read,Grep,Glob")
		append(&c.argv, "--output-format", "stream-json", "--verbose", "--include-partial-messages")
		if ai.session != "" do append(&c.argv, "--resume", ai.session)
		c.stdin = question
	case .Copilot:
		// in a folder nobody trusted it leaves out hooks and MCP servers itself; only these tools exist for it
		append(&c.argv, "--output-format", "json", "--stream", "on", "--available-tools", "view", "grep", "glob")
		append(&c.argv, "--deny-tool", "shell", "write", "--no-custom-instructions", "--disable-builtin-mcps")
		append(&c.argv, "--no-ask-user", "--no-auto-update", "--disallow-temp-dir")
		if ai.session != "" do append(&c.argv, "--session-id", ai.session)
		@(static) copilot_env := [][2]string{{"COPILOT_ALLOW_ALL", "0"}} // its "true" would trust the folder and every tool
		c.env = copilot_env
		c.stdin = question
	case .Opencode:
		// --standalone: a server already running in the background would ignore these settings
		append(&c.argv, "run", "--standalone", "--agent", "seoritsu", "--format", "json")
		if ai.session != "" do append(&c.argv, "--session", ai.session)
		@(static) env := [][2]string {
			{"OPENCODE_DISABLE_PROJECT_CONFIG", "1"},
			{"OPENCODE_CONFIG_CONTENT", `{"agent":{"seoritsu":{"mode":"primary","permission":{"*":"deny","read":"allow","grep":"allow","glob":"allow","list":"allow"}}}}`},
		}
		c.env = env
		c.stdin = question
	case .Agy:
		// it runs the hooks and MCP servers of the folder it is started in (also of --add-dir) whatever
		// the permissions say, so it starts in an empty one
		c.cwd = pj(state_dir(), "agy")
		os.make_directory_all(c.cwd)
		append(&c.argv, fmt.tprintf("--print=%s", question), "--output-format", "stream-json", "--sandbox", "--disable-slash-commands", "--settings")
		append(&c.argv, agy_settings())
		if ai.session != "" do append(&c.argv, "--conversation", ai.session)
	}
	return
}

// It may read any file that isn't denied, so a repository's text could talk it into reading keys:
// everything hidden in the home folder (.ssh, .config, browser profiles ...) is denied.
@(private = "file")
agy_settings :: proc() -> string {
	sb := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&sb, `{{"allowNonWorkspaceAccess":false,"permissions":{{"allow":[%s],"deny":["command(*)","write_file(*)","read_url(*)","mcp(*)"`, q(fmt.tprintf("read_file(%s)", project_root)))
	home := os.get_env("HOME", context.temp_allocator)
	ents, _ := os.read_all_directory_by_path(home, context.temp_allocator)
	for e in ents do if strings.has_prefix(e.name, ".") && !is_under(project_root, pj(home, e.name)) {
		fmt.sbprintf(&sb, ",%s", q(fmt.tprintf("read_file(%s)", pj(home, e.name))))
	}
	strings.write_string(&sb, "]}}")
	return strings.to_string(sb)
}

ai_submit :: proc(q: string) {
	s := strings.trim_space(q)
	if s == "" || ai.busy do return
	append(&ai.items, AI_Msg{.User, strings.clone(s)}, AI_Msg{.Assistant, strings.clone("")})
	ai.splash = 0
	ai_show()
	if project_root == "" {
		ai_say("先にフォルダを開いてください。")
		return
	}
	exe := find_app(AI_INFO[ai.kind].exe)
	if exe == "" {
		ai_say(fmt.tprintf("%s コマンドが見つかりません。", AI_INFO[ai.kind].exe))
		if ai.kind == .Copilot do copilot_cli_install()
		return
	}
	defer delete(exe)
	c := ai_command(exe, ai_question(s))
	if ai.pid > 0 do posix.waitpid(ai.pid, nil, {.NOHANG}) // the previous one, if it was slow to exit
	pid, in_fd, out_fd, ok := spawn_piped(c.argv[:], c.cwd, c.env, cli = true)
	if !ok {
		ai_say(fmt.tprintf("%s を起動できませんでした。", AI_INFO[ai.kind].exe))
		return
	}
	ai.pid, ai.fd, ai.busy, ai.done, ai.step = pid, out_fd, true, false, 0
	clear(&ai.rbuf)
	clear(&ai.noise)
	data := transmute([]u8)c.stdin
	for len(data) > 0 {
		n := posix.write(in_fd, raw_data(data), uint(len(data)))
		if n > 0 do data = data[n:]
		else if posix.errno() != .EINTR do break
	}
	posix.close(in_fd) // they wait for the end of their input
}

// Adds to the answer being written.
ai_say :: proc(s: string) {
	if len(ai.items) == 0 do return
	m := &ai.items[len(ai.items) - 1]
	old := m.text
	m.text = strings.concatenate({old, s})
	delete(old)
}

@(private = "file")
ai_end :: proc() {
	posix.close(ai.fd)
	posix.waitpid(ai.pid, nil, {.NOHANG})
	ai.busy = false
	delete(ai.tool)
	ai.tool = ""
}

ai_stop :: proc() {
	if !ai.busy do return
	posix.kill(-ai.pid, .SIGTERM) // its whole group: opencode is a script that starts others
	ai_end()
	ai_say("\n(停止しました)")
}

ai_poll :: proc() -> bool {
	if !ai.busy do return false
	buf: [65536]u8
	changed, eof := false, false
	for {
		n := posix.read(ai.fd, &buf[0], len(buf))
		if n > 0 {
			append(&ai.rbuf, ..buf[:n])
			continue
		}
		eof = n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR)
		break
	}
	start := 0
	for {
		n := strings.index_byte(string(ai.rbuf[start:]), '\n')
		if n < 0 do break
		ai_line(string(ai.rbuf[start:][:n]))
		start += n + 1
		changed = true
	}
	remove_range(&ai.rbuf, 0, start)
	if eof {
		if len(ai.rbuf) > 0 do ai_line(string(ai.rbuf[:]))
		clear(&ai.rbuf)
		ai_end()
		if ai.items[len(ai.items) - 1].text == "" {
			ai_say(fmt.tprintf("%s が返答せずに終了しました。\n", AI_INFO[ai.kind].exe))
			ai_say(string(ai.noise[:min(len(ai.noise), 1000)]))
		} else if ai.done { // never the changes of an answer that broke off
			delete(ai.report)
			ai.report = strings.clone(ai_apply(ai.items[len(ai.items) - 1].text))
			if ai.report != "" do ai_say(fmt.tprintf("\n\n%s", ai.report))
		}
		changed = true
	}
	return changed
}

@(private = "file")
ai_set_tool :: proc(name: string) {
	delete(ai.tool)
	ai.tool = strings.clone(name)
}

// Text after a tool call is a new paragraph.
@(private = "file")
ai_paragraph :: proc() {
	if ai.items[len(ai.items) - 1].text != "" do ai_say("\n\n")
}

@(private = "file")
ai_set_session :: proc(id: string) {
	if id == ai.session do return
	delete(ai.session)
	ai.session = strings.clone(id)
}

// A conversation that can't be continued must not break the next question: it starts a new one.
@(private = "file")
ai_fail :: proc(msg: string) {
	ai.done = false
	ai_set_session("")
	if ai.items[len(ai.items) - 1].text != msg do ai_say(fmt.tprintf("\nエラー: %s", msg))
}

// One line of the JSON stream.
ai_line :: proc(line: string) {
	if strings.trim_space(line) == "" do return
	v, err := json.parse(transmute([]u8)line, parse_integers = true, allocator = context.temp_allocator)
	type := str(obj(v, "event" if ai.kind == .Agy else "type"))
	if err != .None || type == "" {
		append(&ai.noise, line)
		append(&ai.noise, "\n")
		return
	}
	switch ai.kind {
	case .Claude:
		switch type {
		case "stream_event":
			e := obj(v, "event")
			switch str(obj(e, "type")) {
			case "content_block_start":
				cb := obj(e, "content_block")
				ai_set_tool(str(obj(cb, "name")))
				if str(obj(cb, "type")) == "text" do ai_paragraph()
			case "content_block_delta":
				if d := obj(e, "delta"); str(obj(d, "type")) == "text_delta" do ai_say(str(obj(d, "text")))
			}
		case "result":
			if !truthy(obj(v, "is_error")) && str(obj(v, "subtype")) == "success" {
				ai_set_session(str(obj(v, "session_id")))
				ai.done = true
				return
			}
			msg := str(obj(v, "result"))
			if errs, ok := obj(v, "errors").(json.Array); ok && msg == "" && len(errs) > 0 do msg = str(errs[0])
			ai_fail(msg if msg != "" else str(obj(v, "subtype")))
		}
	case .Copilot:
		d := obj(v, "data")
		switch type {
		case "assistant.message_start": ai_paragraph()
		case "assistant.message_delta": ai_say(str(obj(d, "deltaContent")))
		case "tool.execution_start": ai_set_tool(str(obj(d, "toolName")))
		case "session.error": ai_fail(str(obj(d, "message")))
		case "result":
			if num(obj(v, "exitCode")) != 0 do return
			ai_set_session(str(obj(v, "sessionId")))
			ai.done = true
		}
	case .Opencode: // whole paragraphs, not pieces of text
		part := obj(v, "part")
		switch type {
		case "tool_use": ai_set_tool(str(obj(part, "tool")))
		case "text":
			ai_set_tool("")
			ai_paragraph()
			ai_say(str(obj(part, "text")))
		case "step_finish": ai.done = str(obj(part, "reason")) == "stop"
		case "error":
			e := obj(v, "error")
			msg := str(obj(obj(e, "data"), "message"))
			if msg == "" do msg = str(obj(e, "message"))
			ai_fail(msg if msg != "" else str(obj(e, "name")))
			return
		}
		if id := str(obj(v, "sessionID")); id != "" do ai_set_session(id)
	case .Agy:
		switch type {
		case "step_update":
			u := obj(v, "step_update")
			ai_set_tool(str(obj(u, "tool_name")))
			if d := str(obj(u, "text_delta")); d != "" {
				if n := num(obj(u, "step_index")); n != ai.step {
					ai.step = n
					ai_paragraph()
				}
				ai_say(d)
			}
		case "result":
			r := obj(v, "result")
			if status := str(obj(r, "status")); status != "SUCCESS" {
				msg := str(obj(r, "error"))
				ai_fail(msg if msg != "" else status)
				return
			}
			ai_set_session(str(obj(r, "conversation_id")))
			ai.done = true
			if ai.items[len(ai.items) - 1].text == "" do ai_say(str(obj(r, "response")))
		}
	}
}

ai_menu :: proc(x, y: f32) {
	menu_open(x, y, {
		{label = "最後の返答をコピー", run = proc() {
			if n := len(ai.items); n > 0 do plat_set_clipboard_text(ai.items[n - 1].text)
		}},
		cmd_item("AI: 直前の変更を元に戻す"),
		cmd_item("AI: 質問する", sep = true),
		cmd_item("AI: 停止"),
		cmd_item("AI: 新しい会話"),
		cmd_item("AI: 使う AI を選ぶ"),
	})
}

// ---------------------------------------------------------------------------
// Drawing

// Pieces of one line that fit maxw: English breaks at spaces, Japanese anywhere.
ai_wrap :: proc(s: string, maxw: f32, size: i32, ui: bool) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	start, space := 0, -1
	w: f32
	for r, i in s {
		rw := f32(get_glyph(r, size, ui).adv)
		if w + rw > maxw && i > start {
			cut := space + 1 if space > start && r < 0x80 && is_word_byte(u8(r)) else i
			append(&out, s[start:cut])
			start, space = cut, -1
			w = f32(text_width(s[start:i], size, ui))
		}
		if r == ' ' do space = i
		w += rw
	}
	append(&out, s[start:])
	return out[:]
}

@(private = "file")
AI_Row :: struct {
	y:    f32, // baseline, from the top of the conversation
	s:    string,
	size: i32,
	c:    Color,
	code: bool,
}

// shortcut: the whole conversation is wrapped again on every redraw, cache the rows per message if long ones get slow
@(private = "file")
ai_rows :: proc(w, lh: f32) -> (rows: [dynamic]AI_Row, height: f32) {
	rows.allocator = context.temp_allocator
	small := app.ui - i32(app.S)
	muted := col("text.muted")
	name := AI_INFO[ai.kind].title
	y: f32
	add :: proc(rows: ^[dynamic]AI_Row, y: ^f32, lh: f32, s: string, size: i32, c: Color, code := false) {
		y^ += lh
		append(rows, AI_Row{y^, s, size, c, code})
	}
	if len(ai.items) == 0 {
		hint := fmt.tprintf("手元の %s に質問できます (Ctrl+Alt+I)。コードの変更も頼めます (未保存のまま開くので、確かめてから保存できます)。コマンドは実行しません。", name)
		for l in ai_wrap(hint, w, small, true) do add(&rows, &y, lh, l, small, muted)
	}
	for m, i in ai.items {
		add(&rows, &y, lh, "あなた" if m.role == .User else name, small, col("text.accent") if m.role == .User else muted)
		code := false
		ink := col("text") // inside a change: the old lines, then the new ones
		change := 0
		for l in strings.split_lines(strings.trim_space(m.text), context.temp_allocator) {
			if m.role == .Assistant {
				if strings.has_prefix(l, "<<<<<<< ") {
					for piece in ai_wrap(l[len("<<<<<<< "):], w, small, true) do add(&rows, &y, lh, piece, small, col("text.accent"))
					ink, change = col("deleted"), 1
					continue
				}
				if change == 1 && l == "=======" {
					ink, change = col("created"), 2
					continue
				}
				if change > 0 && strings.has_prefix(l, ">>>>>>>") {
					ink, change = col("text"), 0
					continue
				}
			}
			if change == 0 && strings.has_prefix(strings.trim_left_space(l), "```") {
				code = !code
				continue
			}
			code := code || change > 0
			size := small if code else app.ui
			s, _ := strings.replace_all(l, "\t", "    ", context.temp_allocator)
			for piece in ai_wrap(s, w, size, !code) do add(&rows, &y, lh, piece, size, ink, code)
		}
		if ai.busy && i == len(ai.items) - 1 do add(&rows, &y, lh, fmt.tprintf("%s…", ai.tool) if ai.tool != "" else "考え中…", small, muted)
		y += 10 * app.S
	}
	return rows, y
}

ai_draw :: proc() {
	S := app.S
	r := app.panel
	top := r.y + PANEL_TOP * S
	small := app.ui - i32(S)
	field := Rect{r.x + 8 * S, r.y + r.h - 42 * S, r.w - 16 * S, 34 * S}
	bar := Rect{field.x, field.y - 32 * S, field.w, 28 * S}
	area := Rect{r.x, top, r.w - 1, max(bar.y - top - 4 * S, 0)}
	fill(area, col("editor.background"))
	set_clip(area)
	lh := f32(int(f32(app.ui) * 1.5))
	rows, height := ai_rows(r.w - 24 * S, lh)
	// at the end: follow the answer as it grows; scrolled up: stay there
	follow := app.panel_scroll >= ai.max_scroll - 1
	ai.max_scroll = max(height + 12 * S - area.h, 0)
	app.panel_scroll = ai.max_scroll if follow else min(app.panel_scroll, ai.max_scroll)
	for row in rows {
		y := top + 6 * S - app.panel_scroll + row.y
		if y < top || y - lh > area.y + area.h do continue
		if row.code do fill({r.x + 8 * S, y - lh * 0.75, r.w - 16 * S, lh}, col("element.hover"))
		text(r.x + 12 * S, y, row.s, row.size, row.c, !row.code)
	}
	reset_clip()
	if ai.splash != 0 {
		if s := f32(ticks_ms() - ai.splash) / 1000; s < SPLASH_LEN do splash_draw(ai.kind, area, s)
		else do ai.splash = 0
	}

	// which AI, new conversation
	info := AI_INFO[ai.kind]
	button :: proc(r: Rect, run: proc()) {
		if contains(r, app.mx, app.my) do rrect(r, 5 * app.S, col("element.hover"))
		append(&status_buttons, Ui_Button{r, run, 0})
	}
	bl := baseline(bar, small)
	tw := f32(text_width(info.title, small, true))
	button({bar.x, bar.y, tw + 52 * S, bar.h}, ai_choose)
	draw_logo(ai.kind, {bar.x + 14 * S, bar.y + bar.h / 2}, 8 * S, 1)
	text(bar.x + 28 * S, bl, info.title, small, col("text"))
	draw_glyph_c(bar.x + 34 * S + tw, bl, 0xf078, small - 4 * i32(S), col("text.muted"))
	label := "新しい会話"
	lw := f32(text_width(label, small, true)) + 16 * S
	button({bar.x + bar.w - lw, bar.y, lw, bar.h}, ai_new)
	text(bar.x + bar.w - lw + 8 * S, bl, label, small, col("text.muted"))

	rrect(field, 6 * S, col("element.hover") if contains(field, app.mx, app.my) else col("editor.background"))
	rrect(field, 6 * S, col("border.variant"), max(S, 1))
	text(field.x + 10 * S, baseline(field, small), "クリックで停止" if ai.busy else "質問を入力…", small, col("text.muted"))
	append(&status_buttons, Ui_Button{field, ai_stop if ai.busy else ai_prompt, 0})
}
