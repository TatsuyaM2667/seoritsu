package main

// GitHub Copilot: gray suggestions at the caret from GitHub's own language server (the program Zed
// and Neovim use, too). It keeps the login itself. Off until the user turns it on, because the text of
// open files goes to GitHub then; files that usually hold secrets are never sent.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

Copilot_State :: enum {Off, Installing, Starting, Signed_Out, Ready, Problem}

copilot: struct {
	state:     Copilot_State,
	note:      string, // what is wrong
	srv:       ^Server,
	login:     bool, // the user asked: sign in as soon as the server is up
	sent:      map[^Buffer]int, // version the server has
	// the change being waited for
	buf:       ^Buffer,
	version:   int,
	pos:       Pos,
	due:       i64,
	// the suggestion: replaces [a, end of line - tail] of its line
	sug_buf:   ^Buffer,
	a:         Pos,
	tail:      int,
	text, raw: string,
	shown:     bool,
}

COPILOT_INSTALL :: "Copilot をインストール中…"
COPILOT_MAX :: 1024 * 1024 // bytes; the whole file is sent after every pause in typing

copilot_on :: proc() -> bool {return copilot.state != .Off}

// Its files watcher is a glibc library; without it (musl) everything but file watching works.
@(private = "file")
SHIM :: `const M = require('module'), load = M._extensions['.node'];
M._extensions['.node'] = function (m, f) { try { return load.apply(this, arguments) } catch (e) { m.exports = {} } };
`

@(private = "file")
copilot_js :: proc() -> string {
	for d in ([2]string{npm_dir(), pj(zed.data, "copilot")}) do if p := pj(d, "node_modules/@github/copilot-language-server/dist/language-server.js"); os.exists(p) do return p
	return ""
}

@(private = "file")
copilot_argv :: proc() -> []string {
	argv := make([dynamic]string, context.temp_allocator)
	if exe := find_in_path("copilot-language-server"); exe != "" {
		append(&argv, exe, "--stdio")
		return argv[:]
	}
	js, node := copilot_js(), node_exe()
	if js == "" || node == "" do return nil
	shim := pj(state_dir(), "node-shim.js")
	if os.write_entire_file(shim, transmute([]u8)string(SHIM)) != nil do return nil
	append(&argv, node, "--require", shim, js, "--stdio")
	return argv[:]
}

copilot_enable :: proc() {
	pref_set("copilot", "on")
	if copilot.state != .Off && copilot.state != .Problem do return
	argv := copilot_argv()
	if argv == nil {
		if node_exe() == "" {
			copilot_problem("Copilot には Node.js が必要です")
			return
		}
		if npm_install(COPILOT_INSTALL, {"@github/copilot-language-server"}, proc(ok: bool, out: string) {
			if copilot.state != .Installing do return // turned off meanwhile
			copilot.state = .Off
			if ok && copilot_js() != "" do copilot_enable()
			else do copilot_problem(job_error(out))
		}) {
			copilot.state = .Installing
		} else do copilot_problem("npm が見つかりません")
		return
	}
	init, _ := json.parse_string(`{"editorInfo":{"name":"Seoritsu","version":"1.0"},"editorPluginInfo":{"name":"seoritsu-copilot","version":"1.0"}}`)
	settings, _ := json.parse_string(`{"telemetry":{"telemetryLevel":"off"}}`)
	// not in the project: it only needs what it is sent
	s := spawn_server("copilot", {argv = argv, init_opts = init, settings = settings})
	if s == nil {
		copilot_problem("Copilot を起動できません")
		return
	}
	servers["copilot"] = s
	copilot.srv, copilot.state = s, .Starting
}

copilot_disable :: proc() {
	pref_set("copilot", "off")
	if s := copilot.srv; s != nil && !s.dead do lsp_kill(s)
	delete_key(&servers, "copilot")
	clear(&copilot.sent)
	copilot_clear()
	copilot.srv, copilot.state, copilot.due = nil, .Off, 0
	copilot.buf, copilot.login = nil, false
}

@(private = "file")
copilot_problem :: proc(msg: string) {
	delete(copilot.note)
	copilot.note = strings.clone(msg)
	copilot.state = .Problem
	toast(fmt.tprintf("Copilot: %s", msg))
}

copilot_start :: proc() {
	if pref_get("copilot") == "on" do copilot_enable()
}

copilot_login :: proc() {
	copilot_enable()
	#partial switch copilot.state {
	case .Signed_Out: request(copilot.srv, .Copilot_Sign_In, nil, "signIn", "{}")
	case .Ready: toast("Copilot にログイン済みです")
	case .Installing, .Starting: copilot.login = true
	}
}

copilot_logout :: proc() {
	if copilot.state != .Ready do return
	request(copilot.srv, .Copilot_Status, nil, "signOut", "{}")
	copilot.state = .Signed_Out
	copilot_clear()
}

copilot_menu :: proc() {
	on := copilot_on()
	label := "Copilot を有効にする"
	switch copilot.state {
	case .Off:
	case .Installing: label = "インストール中…"
	case .Starting: label = "起動中…"
	case .Signed_Out: label = "GitHub Copilot にログイン"
	case .Ready: label = "Tab で提案を入力、Esc で消す"
	case .Problem: label = "もう一度起動する"
	}
	items := make([dynamic]Menu_Item, context.temp_allocator)
	append(&items, Menu_Item{label = label, run = copilot_login})
	if copilot.state == .Ready do append(&items, Menu_Item{label = "ログアウト", run = copilot_logout, sep = true})
	if on do append(&items, Menu_Item{label = "Copilot を無効にする", run = copilot_disable, sep = copilot.state != .Ready})
	menu_open(app.mx, app.my, items[:])
}

// Never sent: keys, passwords, environment files.
copilot_allowed :: proc(b: ^Buffer) -> bool {
	name := strings.to_lower(filepath.base(b.path), context.temp_allocator)
	if strings.has_prefix(name, ".env") || strings.has_prefix(name, "id_") do return false
	if name == ".netrc" || name == ".npmrc" || name == ".pypirc" || name == ".pgpass" || name == ".git-credentials" do return false
	for w in ([?]string{"secret", "credential", "password"}) do if strings.contains(name, w) do return false
	switch filepath.ext(name) {
	case ".pem", ".key", ".p12", ".pfx", ".crt", ".cert", ".kdbx", ".keystore", ".jks", ".tfvars", ".tfstate": return false
	}
	return true
}

copilot_clear :: proc() {
	delete(copilot.text)
	delete(copilot.raw)
	copilot.text, copilot.raw, copilot.sug_buf, copilot.shown = "", "", nil, false
}

copilot_closed :: proc(b: ^Buffer) {
	if copilot.sug_buf == b do copilot_clear()
	if copilot.buf == b do copilot.buf, copilot.due = nil, 0
	if b in copilot.sent {
		delete_key(&copilot.sent, b)
		if copilot.srv != nil && !copilot.srv.dead do notify(copilot.srv, "textDocument/didClose", fmt.tprintf(`{{"textDocument":%s}}`, doc(b)))
	}
}

// Once per turn of the main loop: asks a moment after typing pauses.
copilot_tick :: proc() {
	if s := copilot.srv; s != nil && s.dead && copilot.state != .Problem do copilot_problem("サーバーが止まりました")
	b := cur_buf()
	if copilot.state != .Ready || b == nil do return
	if b != copilot.buf || b.version != copilot.version || b.cur != copilot.pos {
		typed := b == copilot.buf && b.version != copilot.version
		copilot.buf, copilot.version, copilot.pos = b, b.version, b.cur
		copilot.due = ticks_ms() + 120 if typed && app.mode == .Edit && !term.focus && len(b.extra) == 0 && !has_sel(b) else 0
	}
	if copilot.due == 0 || ticks_ms() < copilot.due do return
	copilot.due = 0
	if !copilot_allowed(b) do return
	s := copilot.srv
	if v, open := copilot.sent[b]; !open || v != b.version {
		t := buffer_text(b)
		if len(t) > COPILOT_MAX do return
		if !open {
			notify(s, "textDocument/didOpen", fmt.tprintf(`{{"textDocument":{{"uri":%s,"languageId":%s,"version":%d,"text":%s}}}}`, q(uri(b.path)), q(language_id(b)), b.version, q(t)))
			notify(s, "textDocument/didFocus", fmt.tprintf(`{{"textDocument":%s}}`, doc(b)))
		} else do notify(s, "textDocument/didChange", fmt.tprintf(`{{"textDocument":{{"uri":%s,"version":%d}},"contentChanges":[{{"text":%s}}]}}`, q(uri(b.path)), b.version, q(t)))
		copilot.sent[b] = b.version
	}
	request(s, .Copilot_Suggest, b, "textDocument/inlineCompletion", fmt.tprintf(
		`{{"textDocument":{{"uri":%s,"version":%d}},"position":%s,"context":{{"triggerKind":2}},"formattingOptions":{{"tabSize":%d,"insertSpaces":%v}}}}`,
		q(uri(b.path)), b.version, pos_json(s, b, b.cur), b.tab_size, !b.hard_tabs))
}

// Answers and notices of the Copilot server (from the LSP client).
copilot_reply :: proc(req: Req, v: json.Value) {
	s, result := copilot.srv, obj(v, "result")
	#partial switch req.kind {
	case .Copilot_Status:
		copilot_status(str(obj(result, "status")))
	case .Copilot_Sign_In:
		if code := str(obj(result, "userCode")); code != "" {
			device_show("GitHub Copilot にログイン", code, str(obj(result, "verificationUri")), nil)
			// answers when the user is done in the browser
			request(s, .Copilot_Status, nil, "workspace/executeCommand", `{"command":"github.copilot.finishDeviceFlow","arguments":[]}`)
		} else if e := obj(v, "error"); e != nil do toast(fmt.tprintf("Copilot: %s", str(obj(e, "message"))))
		else do copilot_status(str(obj(result, "status")))
	case .Copilot_Suggest:
		b := req.buf
		if !buffer_alive(b) || b != cur_buf() || b.version != req.version || b.cur != copilot.pos do return
		copilot_clear()
		items, _ := obj(result, "items").(json.Array)
		if len(items) == 0 do return
		a, z := range_of(s, b, obj(items[0], "range"))
		text, _ := strings.remove_all(str(obj(items[0], "insertText")), "\r", context.temp_allocator)
		if text == "" || a.line != b.cur.line || z.line != b.cur.line || lt(b.cur, a) || lt(z, b.cur) do return
		copilot.sug_buf, copilot.a, copilot.tail = b, a, len(b.lines[z.line]) - z.col
		copilot.text = strings.clone(text)
		copilot.raw = strings.clone(string(json.marshal(items[0], allocator = context.temp_allocator) or_else nil))
	}
}

copilot_status :: proc(status: string) {
	switch status {
	case "OK", "MaybeOK", "AlreadySignedIn":
		if copilot.state != .Ready && device.on && device.title == "GitHub Copilot にログイン" {
			device_close()
			toast("Copilot にログインしました")
		}
		copilot.state = .Ready
	case "NotSignedIn":
		copilot.state = .Signed_Out
		if copilot.login do copilot_login()
		copilot.login = false
	case "NotAuthorized": copilot_problem("この GitHub アカウントでは Copilot を使えません")
	}
}

// didChangeStatus: {"kind": "Normal" | "Error" | ..., "message": ...}
copilot_notice :: proc(params: json.Value) {
	msg := str(obj(params, "message"))
	if str(obj(params, "kind")) == "Error" && copilot.state == .Ready && msg != "" do toast(fmt.tprintf("Copilot: %s", msg))
	if copilot.srv != nil && copilot.srv.ready && copilot.state != .Ready do request(copilot.srv, .Copilot_Status, nil, "checkStatus", "{}")
}

// What is left to insert at the caret; the suggestion stays while the user types the same text.
copilot_ghost :: proc(b: ^Buffer) -> (rest: string, ok: bool) {
	if b == nil || copilot.sug_buf != b || copilot.text == "" || len(b.extra) > 0 || has_sel(b) || app.mode != .Edit || vim_normal() do return
	a, p := copilot.a, b.cur
	if p.line != a.line || p.col < a.col do return
	line := line_str(b, p.line)
	z := len(line) - copilot.tail
	if z < p.col || !strings.has_prefix(copilot.text, line[a.col:p.col]) do return
	rest = copilot.text[p.col - a.col:]
	// text between the caret and the end of the range is already there, usually a closing bracket
	if there := line[p.col:z]; there != "" {
		if !strings.has_suffix(rest, there) do return "", false
		rest = rest[:len(rest) - len(there)]
	}
	return rest, rest != ""
}

copilot_accept :: proc(b: ^Buffer) -> bool {
	rest, ok := copilot_ghost(b)
	if !ok do return false
	end := replace(b, b.cur, b.cur, strings.clone(rest, context.temp_allocator))
	go(b, end, false)
	if s := copilot.srv; s != nil && !s.dead {
		v, _ := json.parse(transmute([]u8)copilot.raw, parse_integers = true, allocator = context.temp_allocator)
		if c := obj(v, "command"); c != nil do request(s, .Execute, nil, "workspace/executeCommand", string(json.marshal(c, allocator = context.temp_allocator) or_else nil))
	}
	copilot_clear()
	app.comp_on = false
	return true
}

@(private = "file")
copilot_shown :: proc() {
	if copilot.shown || copilot.srv == nil || copilot.srv.dead do return
	copilot.shown = true
	notify(copilot.srv, "textDocument/didShowCompletion", fmt.tprintf(`{{"item":%s}}`, copilot.raw))
}

// The first line of the suggestion in the caret's row; returns its width.
draw_ghost :: proc(rest: string, x, baseline: f32) -> f32 {
	copilot_shown()
	first := rest
	if i := strings.index_byte(rest, '\n'); i >= 0 do first = rest[:i]
	s, _ := strings.replace_all(first, "\t", "    ", context.temp_allocator)
	return text(x, baseline, s, app.fs, with_alpha(col("text.muted"), 170), false)
}

// The other lines, below the caret's row.
draw_ghost_more :: proc(rest: string, x, y: f32) {
	i := strings.index_byte(rest, '\n')
	if i < 0 || app.comp_on do return
	S := app.S
	lines := strings.split_lines(rest[i + 1:], context.temp_allocator)
	lines = lines[:min(len(lines), 16)]
	w: f32
	for &l in lines {
		l, _ = strings.replace_all(l, "\t", "    ", context.temp_allocator)
		w = max(w, f32(text_width(l, app.fs, false)))
	}
	set_clip(app.text)
	r := Rect{x - 6 * S, y, w + 12 * S, f32(len(lines)) * app.line_h + 4 * S}
	rrect(r, 4 * S, col("elevated_surface.background"))
	for l, k in lines {
		row := Rect{x, y + 2 * S + f32(k) * app.line_h, w, app.line_h}
		text(x, baseline(row, app.fs, false), l, app.fs, with_alpha(col("text.muted"), 200), false)
	}
	reset_clip()
}
