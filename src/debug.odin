package main

// Debugger: a Debug Adapter Protocol client. debugpy for Python; gdb (14 or newer) or lldb-dap for programs
// with debug info (C, C++, Rust, Zig, Odin). Breakpoints are clicks in the gutter (F9), F4 starts,
// the panel shows variables, the call stack and what the program printed.
// Nothing starts by itself: what .zed/debug.json of the project describes runs only when it is picked.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"

Break :: struct {
	path, cond: string,
	line:       int, // 0-based, moves with the text
	id:         int, // the adapter's number for it
	ok:         bool, // the adapter found a place for it
}
breaks: [dynamic]Break

Dbg_Kind :: enum {Python, Native}

Dbg_Conf :: struct {
	label:                  string,
	kind:                   Dbg_Kind,
	program, module, cwd:   string,
	args:                   []string,
	env:                    [][2]string,
	build, dir:             string, // shell line that makes the program, and where
	entry:                  bool, // stop at the start
}

Dbg_Var :: struct {
	name, value: string,
	ref:         int, // > 0: has parts
	depth:       int,
	open, asked: bool,
}

Dbg_Frame :: struct {
	id, line:   int,
	name, path: string, // path "": no source here
}

Dbg_Ask :: enum {Other, Init, Launch, Breaks, Stack, Scopes, Vars, Eval, Hover}
Dbg_Req :: struct {
	kind: Dbg_Ask,
	ref:  int,
	text: string, // owned: the path (Breaks) or the expression
}

dbg: struct {
	on:            bool,
	pid:           posix.pid_t,
	in_fd, out_fd: posix.FD,
	rbuf:          [dynamic]u8,
	next_id:       int,
	pending:       map[int]Dbg_Req,
	kind:          Dbg_Kind,
	label, launch: string, // launch: arguments of the launch request
	filters:       string, // JSON list: which exceptions stop the program
	ready:         bool, // breakpoints may be sent
	stopped:       bool,
	thread, frame: int,
	frames:        [dynamic]Dbg_Frame,
	vars:          [dynamic]Dbg_Var,
	bye:           i64, // asked to end; at this time it is killed
	hover_at:      Pos,
}
dbg_out: [dynamic]string // what the program and the debugger said, kept after the end
dbg_building: bool

// ---------------------------------------------------------------------------
// Breakpoints

dbg_language :: proc(b: ^Buffer) -> bool {
	switch strings.to_lower(filepath.ext(b.path), context.temp_allocator) {
	case ".py", ".c", ".h", ".cpp", ".cc", ".cxx", ".hpp", ".rs", ".zig", ".odin": return true
	}
	return false
}

break_at :: proc(path: string, line: int) -> int {
	for br, i in breaks do if br.line == line && br.path == path do return i
	return -1
}

break_toggle :: proc(b: ^Buffer, line: int) {
	if i := break_at(b.path, line); i >= 0 {
		delete(breaks[i].path)
		delete(breaks[i].cond)
		ordered_remove(&breaks, i)
	} else if !dbg_language(b) {
		toast("この種類のファイルはデバッグに対応していません")
		return
	} else do append(&breaks, Break{path = strings.clone(b.path), line = line})
	dbg_send_breaks(b.path)
}

break_condition :: proc(b: ^Buffer) {
	if break_at(b.path, b.cur.line) < 0 do break_toggle(b, b.cur.line)
	i := break_at(b.path, b.cur.line)
	if i < 0 do return
	prompt_open("止まる条件の式 (例: i == 3、空にすると必ず止まる)", 0xf188, breaks[i].cond, proc(q: string) {
		b := cur_buf()
		if b == nil do return
		if i := break_at(b.path, b.cur.line); i >= 0 {
			delete(breaks[i].cond)
			breaks[i].cond = strings.clone(strings.trim_space(q))
			dbg_send_breaks(b.path)
		}
	})
}

// Called by `replace`: a breakpoint stays with its line.
breaks_edit :: proc(b: ^Buffer, a, z, e: Pos) {
	for &br in breaks do if br.path == b.path do br.line = shift_pos({br.line, 0}, a, z, e).line
}

@(private = "file")
dbg_send_breaks :: proc(path: string) {
	if !dbg.on || !dbg.ready do return
	sb := strings.builder_make(context.temp_allocator)
	for br in breaks do if br.path == path {
		if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ',')
		fmt.sbprintf(&sb, `{{"line":%d`, br.line + 1)
		if br.cond != "" do fmt.sbprintf(&sb, `,"condition":%s`, q(br.cond))
		strings.write_byte(&sb, '}')
	}
	dbg_ask(.Breaks, "setBreakpoints", fmt.tprintf(`{{"source":{{"name":%s,"path":%s}},"breakpoints":[%s]}}`, q(filepath.base(path)), q(path), strings.to_string(sb)), text = path)
}

// ---------------------------------------------------------------------------
// What can be debugged

@(private = "file")
dbg_bin :: proc() -> string {return pj(state_dir(), "debug-program")}

// The open file by itself.
dbg_file_conf :: proc(path: string) -> (c: Dbg_Conf, ok: bool) {
	c = {label = fmt.tprintf("%s をデバッグ", filepath.base(path)), kind = .Native, program = dbg_bin(), cwd = filepath.dir(path), dir = filepath.dir(path)}
	f, bin := shell_quote(path), shell_quote(dbg_bin())
	exe := ""
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".py": return {label = c.label, kind = .Python, program = path, cwd = c.cwd}, true
	case ".c": exe, c.build = "cc", fmt.tprintf("cc -g -O0 -o %s %s -lm", bin, f)
	case ".cpp", ".cc", ".cxx": exe, c.build = "c++", fmt.tprintf("c++ -g -O0 -o %s %s", bin, f)
	case ".rs": exe, c.build = "rustc", fmt.tprintf("rustc -g -o %s %s", bin, f)
	case ".zig": exe, c.build = "zig", fmt.tprintf("zig build-exe %s -O Debug -femit-bin=%s", f, bin)
	case ".odin": exe, c.build = "odin", fmt.tprintf("odin build %s -file -debug -out:%s", f, bin)
	}
	return c, exe != "" && find_app(exe) != ""
}

// One entry of Zed's debug.json. Other adapters and "attach" are left out.
dbg_from_zed :: proc(v: json.Value, vars: map[string]string) -> (c: Dbg_Conf, ok: bool) {
	switch str(obj(v, "adapter")) {
	case "Debugpy": c.kind = .Python
	case "GDB", "CodeLLDB": c.kind = .Native
	case: return
	}
	if r := str(obj(v, "request")); r != "" && r != "launch" do return
	c.label = task_expand(str(obj(v, "label")), vars) or_return
	c.program = task_expand(str(obj(v, "program")), vars) or_return
	c.module = task_expand(str(obj(v, "module")), vars) or_return
	c.cwd = task_expand(str(obj(v, "cwd")), vars) or_return
	if c.cwd == "" do c.cwd = project_root
	if c.program != "" && !strings.has_prefix(c.program, "/") do c.program = pj(c.cwd, c.program)
	args := make([dynamic]string, context.temp_allocator)
	arr, _ := obj(v, "args").(json.Array)
	for a in arr do append(&args, task_expand(str(a), vars) or_return)
	c.args = args[:]
	env := make([dynamic][2]string, context.temp_allocator)
	m, _ := obj(v, "env").(json.Object)
	for k, e in m do append(&env, [2]string{k, task_expand(str(e), vars) or_return})
	c.env = env[:]
	c.entry, _ = obj(v, "stopOnEntry").(json.Boolean)
	#partial switch build in obj(v, "build") {
	case json.String: // a task by its name
		for t in tasks_collect() do if t.label == build do c.build, c.dir = t.line, t.dir
		if c.build == "" do return
	case json.Object:
		o := make(json.Object, context.temp_allocator)
		for k, x in build do o[k] = x
		o["label"] = json.String("build")
		t := task_from_zed(o, vars) or_return
		c.build, c.dir = t.line, t.dir
	}
	return c, c.label != "" && (c.program != "" || (c.module != "" && c.kind == .Python))
}

dbg_confs :: proc() -> []Dbg_Conf {
	out := make([dynamic]Dbg_Conf, context.temp_allocator)
	if b := cur_buf(); b != nil do if c, ok := dbg_file_conf(b.path); ok do append(&out, c)
	if project_root == "" do return out[:]
	if data, err := os.read_entire_file(pj(project_root, ".zed/debug.json"), context.temp_allocator); err == nil {
		v, perr := json.parse(data, .JSON5, allocator = context.temp_allocator)
		if perr != .None do toast("読めません: .zed/debug.json")
		arr, _ := v.(json.Array)
		vars := task_vars()
		for x in arr do if c, ok := dbg_from_zed(x, vars); ok do append(&out, c)
	}
	if data, err := os.read_entire_file(pj(project_root, "Cargo.toml"), context.temp_allocator); err == nil && find_app("cargo") != "" {
		// [package] name = "x" makes target/debug/x
		in_package := false
		for l in strings.split_lines(string(data), context.temp_allocator) {
			s := strings.trim_space(l)
			if strings.has_prefix(s, "[") do in_package = s == "[package]"
			if !in_package || !strings.has_prefix(s, "name") do continue
			if parts := strings.split(s, `"`, context.temp_allocator); len(parts) >= 2 && os.exists(pj(project_root, "src/main.rs")) {
				append(&out, Dbg_Conf{label = fmt.tprintf("cargo: %s", parts[1]), kind = .Native, program = pj(project_root, "target/debug", parts[1]), cwd = project_root, build = "cargo build", dir = project_root})
			}
			break
		}
	}
	return out[:]
}

dbg_start :: proc() {
	if dbg.on {
		dbg_continue()
		return
	}
	if dbg_building do return
	items := make([dynamic]Pick)
	for c in dbg_confs() do append(&items, Pick{label = strings.clone(c.label), detail = strings.clone(c.build if c.build != "" else c.program if c.program != "" else c.module)})
	append(&items, Pick{label = strings.clone("実行ファイルのパスを入力…"), path = strings.clone("*")})
	picker_open(.Debug, "デバッグするものを選ぶ…", items)
}

dbg_choose :: proc(p: Pick) {
	if p.path == "*" {
		prompt_open("デバッグ情報付きの実行ファイル (パス)", 0xf188, "", proc(q: string) {
			path := strings.trim_space(q)
			if path == "" do return
			if !strings.has_prefix(path, "/") do path = pj(project_root, path)
			if !is_exe(path) do toast(fmt.tprintf("実行できるファイルではありません: %s", path))
			else do dbg_run({label = filepath.base(path), kind = .Native, program = path, cwd = project_root if project_root != "" else filepath.dir(path)})
		})
		return
	}
	// what runs is what the list showed
	for c in dbg_confs() do if c.label == p.label && p.detail == (c.build if c.build != "" else c.program if c.program != "" else c.module) {
		dbg_run(c)
		return
	}
	toast("一覧が変わりました。もう一度選んでください")
}

dbg_run :: proc(c: Dbg_Conf) {
	for l in dbg_out do delete(l)
	clear(&dbg_out)
	if !dump_run do for b in all_bufs() do if b.dirty do finish_save(b)
	argv := dbg_adapter(c.kind)
	if argv == nil do return
	delete(dbg.launch)
	delete(dbg.label)
	dbg.kind, dbg.label, dbg.launch = c.kind, strings.clone(c.label), strings.clone(dbg_launch_json(c))
	if app.panel_on || c.build != "" do dbg_show()
	if c.build == "" {
		dbg_spawn(argv)
		return
	}
	dbg_building = job_start("ビルド中…", {"/bin/sh", "-c", c.build}, c.dir if c.dir != "" else project_root, proc(ok: bool, out: string) {
		dbg_building = false
		if strings.trim_space(out) != "" do dbg_say(out)
		if ok do dbg_spawn(dbg_adapter(dbg.kind))
		else do toast("ビルドできませんでした。デバッグパネルの出力を見てください")
	}) != nil
}

dbg_launch_json :: proc(c: Dbg_Conf) -> string {
	list :: proc(s: []string) -> string {
		sb := strings.builder_make(context.temp_allocator)
		for x, i in s do fmt.sbprintf(&sb, "%s%s", "," if i > 0 else "", q(x))
		return strings.to_string(sb)
	}
	env := strings.builder_make(context.temp_allocator)
	for e, i in c.env do fmt.sbprintf(&env, "%s%s:%s", "," if i > 0 else "", q(e[0]), q(e[1]))
	if c.kind == .Native {
		return fmt.tprintf(`{{"program":%s,"args":[%s],"cwd":%s,"env":{{%s}},"stopOnEntry":%v,"stopAtBeginningOfMainSubprogram":%v}}`,
			q(c.program), list(c.args), q(c.cwd), strings.to_string(env), c.entry, c.entry)
	}
	what := fmt.tprintf(`"module":%s`, q(c.module)) if c.module != "" else fmt.tprintf(`"program":%s`, q(c.program))
	// the terminal, so that input() works
	return fmt.tprintf(`{{"type":"python","request":"launch",%s,"args":[%s],"cwd":%s,"env":{{%s}},"python":[%s],"stopOnEntry":%v,"console":"integratedTerminal","justMyCode":true}}`,
		what, list(c.args), q(c.cwd), strings.to_string(env), q(dbg_python()), c.entry)
}

// The project's virtual environment first: that is where its packages are.
@(private = "file")
dbg_python :: proc() -> string {
	if project_root != "" do for d in ([?]string{".venv", "venv"}) do if p := pj(project_root, d, "bin/python"); is_exe(p) do return p
	return find_app("python3")
}

// The adapter's command line; nil: it is missing (being installed, or the user is told).
dbg_adapter :: proc(kind: Dbg_Kind) -> []string {
	args := make([dynamic]string, context.temp_allocator)
	if kind == .Native {
		if p := find_app("gdb"); p != "" do append(&args, p, "-q", "-i", "dap")
		else if p := find_app("lldb-dap"); p != "" do append(&args, p)
		else {
			toast("gdb (14 以上) か lldb-dap を入れてください")
			return nil
		}
		return args[:]
	}
	py := find_app("python3")
	if py == "" {
		toast("python3 が見つかりません")
		return nil
	}
	if own := pj(data_dir(), "debugpy/debugpy/adapter"); os.is_dir(own) {
		append(&args, py, own)
		return args[:]
	}
	if st, _, _, err := os.process_exec({command = {py, "-I", "-c", "import debugpy"}}, context.temp_allocator); err == nil && st.exit_code == 0 {
		append(&args, py, "-m", "debugpy.adapter")
		return args[:]
	}
	dbg_install(py)
	return nil
}

// debugpy (MIT, Microsoft) from PyPI: the pure Python wheel, checked against PyPI's own hash. pip isn't needed.
@(private = "file")
DEBUGPY_INSTALL :: `
import hashlib, io, json, os, shutil, sys, urllib.request, zipfile
dest = sys.argv[1]
get = lambda u: urllib.request.urlopen(u, timeout=60).read()
files = json.loads(get("https://pypi.org/pypi/debugpy/json"))["urls"]
f = next(f for f in files if f["filename"].endswith("-none-any.whl"))
data = get(f["url"])
if hashlib.sha256(data).hexdigest() != f["digests"]["sha256"]: sys.exit("error: checksum mismatch")
tmp = dest + ".part"
shutil.rmtree(tmp, ignore_errors=True)
zipfile.ZipFile(io.BytesIO(data)).extractall(tmp)
os.rename(tmp, dest)
`

@(private = "file")
dbg_install :: proc(py: string) {
	LABEL :: "Python のデバッガ (debugpy) を入れています…"
	if job_running(LABEL) do return
	os.make_directory_all(data_dir())
	job_start(LABEL, {py, "-I", "-c", DEBUGPY_INSTALL, pj(data_dir(), "debugpy")}, "", proc(ok: bool, out: string) {
		toast("debugpy を入れました。もう一度 F4 で始められます" if ok else fmt.tprintf("debugpy を入れられませんでした: %s", job_error(out)))
	})
}

// ---------------------------------------------------------------------------
// The conversation

@(private = "file")
dbg_spawn :: proc(argv: []string) {
	if argv == nil || dbg.on do return
	pid, in_fd, out_fd, ok := spawn_piped(argv, "/")
	if !ok {
		toast("デバッガを起動できません")
		return
	}
	dbg_begin(pid, in_fd, out_fd)
}

dbg_begin :: proc(pid: posix.pid_t, in_fd, out_fd: posix.FD) {
	dbg.on, dbg.pid, dbg.in_fd, dbg.out_fd = true, pid, in_fd, out_fd
	dbg.ready, dbg.stopped, dbg.bye, dbg.next_id = false, false, 0, 0
	for &br in breaks do br.ok, br.id = false, 0
	dbg_ask(.Init, "initialize", `{"clientID":"seoritsu","clientName":"Seoritsu","adapterID":"seoritsu","pathFormat":"path","linesStartAt1":true,"columnsStartAt1":true,"supportsRunInTerminalRequest":true,"supportsVariableType":true}`)
}

@(private = "file")
dbg_send :: proc(body: string) {
	if !rpc_send(dbg.in_fd, body) do dbg_close()
}

dbg_ask :: proc(kind: Dbg_Ask, command, args: string, ref := 0, text := "") {
	if !dbg.on do return
	dbg.next_id += 1
	dbg.pending[dbg.next_id] = {kind, ref, strings.clone(text)}
	dbg_send(fmt.tprintf(`{{"seq":%d,"type":"request","command":%s,"arguments":%s}}`, dbg.next_id, q(command), args))
}

dbg_fds :: proc(out: ^[dynamic]posix.FD) {
	if dbg.on do append(out, dbg.out_fd)
}

dbg_poll :: proc() -> bool {
	if !dbg.on do return false
	if dbg.bye != 0 && ticks_ms() > dbg.bye {
		dbg_close()
		return true
	}
	buf: [65536]u8
	ended := false
	for {
		n := posix.read(dbg.out_fd, &buf[0], len(buf))
		if n > 0 {
			append(&dbg.rbuf, ..buf[:n])
			continue
		}
		ended = n == 0 || (posix.errno() != .EAGAIN && posix.errno() != .EINTR)
		break
	}
	changed := ended
	for dbg.on {
		body := rpc_next(&dbg.rbuf) or_break
		if v, err := json.parse(transmute([]u8)body, parse_integers = true, allocator = context.temp_allocator); err == .None {
			dbg_handle(v)
			changed = true
		}
	}
	if ended && dbg.on {
		if !dbg.ready do toast("デバッガが終了しました (gdb は 14 以上が必要です)" if dbg.kind == .Native else "デバッガが終了しました")
		dbg_close()
	}
	return changed
}

// The session is over: nothing of it stays but the output and the breakpoints.
dbg_close :: proc() {
	if !dbg.on do return
	dbg.on = false
	posix.close(dbg.in_fd)
	posix.close(dbg.out_fd)
	if dbg.pid > 0 {
		posix.kill(dbg.pid, .SIGKILL)
		posix.waitpid(dbg.pid, nil, {})
	}
	clear(&dbg.rbuf)
	for _, r in dbg.pending do delete(r.text)
	clear(&dbg.pending)
	dbg_moving()
	delete(dbg.filters)
	dbg.filters = ""
	for &br in breaks do br.ok, br.id = false, 0
}

// Runs on: frames and variables of the last stop are no longer valid.
@(private = "file")
dbg_moving :: proc() {
	dbg.stopped = false
	for f in dbg.frames {delete(f.name); delete(f.path)}
	for v in dbg.vars {delete(v.name); delete(v.value)}
	clear(&dbg.frames)
	clear(&dbg.vars)
	dbg.frame = 0
}

dbg_say :: proc(s: string) {
	for l in strings.split_lines(strings.trim_right(s, "\r\n"), context.temp_allocator) do append(&dbg_out, strings.clone(strings.trim_right(l, "\r")))
	if n := len(dbg_out) - 500; n > 0 {
		for l in dbg_out[:n] do delete(l)
		remove_range(&dbg_out, 0, n)
	}
}

dbg_handle :: proc(v: json.Value) {
	body := obj(v, "body")
	switch str(obj(v, "type")) {
	case "event": dbg_event(str(obj(v, "event")), body)
	case "request": // the adapter wants something from us
		ok := str(obj(v, "command")) == "runInTerminal"
		if ok do dbg_terminal(obj(v, "arguments"))
		dbg.next_id += 1
		dbg_send(fmt.tprintf(`{{"seq":%d,"type":"response","request_seq":%d,"command":%s,"success":%v,"body":{{}}}}`, dbg.next_id, num(obj(v, "seq")), q(str(obj(v, "command"))), ok))
	case "response":
		id := num(obj(v, "request_seq"))
		req, known := dbg.pending[id]
		if !known do return
		delete_key(&dbg.pending, id)
		defer delete(req.text)
		if ok, _ := obj(v, "success").(json.Boolean); !ok {
			why := str(obj(obj(body, "error"), "format"))
			if why == "" do why = str(obj(v, "message"))
			#partial switch req.kind {
			case .Init, .Launch:
				if dbg.bye == 0 {
					dbg_say(why)
					toast(fmt.tprintf("デバッグを始められません: %s", why))
					dbg_stop()
				}
			case .Eval: dbg_say(why)
			case .Hover: if b := cur_buf(); b != nil do lsp_hover(b, dbg.hover_at)
			}
			return
		}
		dbg_answer(req, body)
	}
}

@(private = "file")
dbg_answer :: proc(req: Dbg_Req, body: json.Value) {
	#partial switch req.kind {
	case .Init:
		sb := strings.builder_make(context.temp_allocator)
		arr, _ := obj(body, "exceptionBreakpointFilters").(json.Array)
		for f in arr do if on, _ := obj(f, "default").(json.Boolean); on {
			if strings.builder_len(sb) > 0 do strings.write_byte(&sb, ',')
			strings.write_string(&sb, q(str(obj(f, "filter"))))
		}
		delete(dbg.filters)
		dbg.filters = strings.clone(strings.to_string(sb))
		dbg_ask(.Launch, "launch", dbg.launch)
	case .Breaks: // the same order as they were sent
		arr, _ := obj(body, "breakpoints").(json.Array)
		k := 0
		for &br in breaks do if br.path == req.text && k < len(arr) {
			br.id = num(obj(arr[k], "id"))
			br.ok, _ = obj(arr[k], "verified").(json.Boolean)
			k += 1
		}
	case .Stack:
		if !dbg.stopped do return
		arr, _ := obj(body, "stackFrames").(json.Array)
		for f in dbg.frames {delete(f.name); delete(f.path)}
		clear(&dbg.frames)
		for f in arr {
			path := str(obj(obj(f, "source"), "path"))
			if !strings.has_prefix(path, "/") || !os.exists(path) do path = ""
			append(&dbg.frames, Dbg_Frame{num(obj(f, "id")), max(num(obj(f, "line")) - 1, 0), strings.clone(str(obj(f, "name"))), strings.clone(path)})
		}
		for f, i in dbg.frames do if f.path != "" { // the innermost one with source
			dbg_frame(i)
			return
		}
		if len(dbg.frames) > 0 do dbg_frame(0)
	case .Scopes:
		if dbg.frame >= len(dbg.frames) || dbg.frames[dbg.frame].id != req.ref || len(dbg.vars) > 0 do return // another one was picked since
		arr, _ := obj(body, "scopes").(json.Array)
		for s in arr {
			name := str(obj(s, "name"))
			costly, _ := obj(s, "expensive").(json.Boolean)
			open := !costly && !strings.contains(name, "lobal") && name != "Registers"
			append(&dbg.vars, Dbg_Var{name = strings.clone(name), ref = num(obj(s, "variablesReference")), open = open})
		}
		for &x in dbg.vars do if x.open do dbg_ask_vars(&x)
	case .Vars:
		arr, _ := obj(body, "variables").(json.Array)
		for x, at in dbg.vars do if x.ref == req.ref {
			for c, i in arr {
				inject_at(&dbg.vars, at + 1 + i, Dbg_Var{name = strings.clone(str(obj(c, "name"))), value = strings.clone(str(obj(c, "value"))), ref = num(obj(c, "variablesReference")), depth = x.depth + 1})
			}
			break
		}
	case .Eval:
		dbg_say(str(obj(body, "result")))
	case .Hover:
		if app.mode == .Edit do show_hover(fmt.tprintf("%s = %s", req.text, str(obj(body, "result"))))
	}
}

@(private = "file")
dbg_event :: proc(name: string, body: json.Value) {
	switch name {
	case "initialized":
		dbg.ready = true
		sent := make(map[string]bool, context.temp_allocator)
		for br in breaks do if !sent[br.path] {
			sent[br.path] = true
			dbg_send_breaks(br.path)
		}
		dbg_ask(.Other, "setExceptionBreakpoints", fmt.tprintf(`{{"filters":[%s]}}`, dbg.filters))
		dbg_ask(.Other, "configurationDone", "{}")
	case "output":
		if str(obj(body, "category")) != "telemetry" do dbg_say(str(obj(body, "output")))
	case "stopped":
		dbg_moving()
		dbg.stopped = true
		if t := num(obj(body, "threadId")); t != 0 do dbg.thread = t
		if r := str(obj(body, "reason")); r == "exception" || r == "signal" {
			why := str(obj(body, "text"))
			if why == "" do why = str(obj(body, "description"))
			dbg_say(fmt.tprintf("例外で停止: %s", why))
			toast(fmt.tprintf("例外で停止: %s", why))
		}
		dbg_show()
		term.focus = false // the keys belong to the code now
		dbg_ask(.Stack, "stackTrace", fmt.tprintf(`{{"threadId":%d,"startFrame":0,"levels":50}}`, dbg.thread))
	case "continued": dbg_moving()
	case "breakpoint":
		br := obj(body, "breakpoint")
		if id := num(obj(br, "id")); id != 0 do for &x in breaks do if x.id == id do x.ok, _ = obj(br, "verified").(json.Boolean)
	case "exited": dbg_say(fmt.tprintf("終了コード %d", num(obj(body, "exitCode"))))
	case "terminated": dbg_stop()
	}
}

// debugpy starts the program through a command in our terminal.
@(private = "file")
dbg_terminal :: proc(a: json.Value) {
	sb := strings.builder_make(context.temp_allocator)
	env, _ := obj(a, "env").(json.Object)
	n := 0
	for k, v in env do if s, is_str := v.(json.String); is_str && task_name_ok(k) {
		fmt.sbprintf(&sb, "%s%s=%s", " " if n > 0 else "env ", k, shell_quote(s))
		n += 1
	}
	args, _ := obj(a, "args").(json.Array)
	for x, i in args do fmt.sbprintf(&sb, "%s%s", " " if i > 0 || n > 0 else "", shell_quote(str(x)))
	term_command(strings.to_string(sb), str(obj(a, "cwd")))
}

// ---------------------------------------------------------------------------
// What the user does

dbg_frame :: proc(i: int) {
	if i < 0 || i >= len(dbg.frames) do return
	dbg.frame = i
	for v in dbg.vars {delete(v.name); delete(v.value)}
	clear(&dbg.vars)
	f := dbg.frames[i]
	if f.path != "" do goto_location(f.path, f.line, 0, false)
	dbg_ask(.Scopes, "scopes", fmt.tprintf(`{{"frameId":%d}}`, f.id), ref = f.id)
}

@(private = "file")
dbg_ask_vars :: proc(x: ^Dbg_Var) {
	if x.asked || x.ref == 0 do return
	x.asked = true
	dbg_ask(.Vars, "variables", fmt.tprintf(`{{"variablesReference":%d}}`, x.ref), ref = x.ref)
}

dbg_var_toggle :: proc(i: int) {
	if i < 0 || i >= len(dbg.vars) || dbg.vars[i].ref == 0 do return
	x := &dbg.vars[i]
	x.open = !x.open
	if x.open do dbg_ask_vars(x)
}

@(private = "file")
dbg_move :: proc(command: string) {
	if !dbg.on || !dbg.stopped {
		toast("デバッグ中に、止まっているときだけ使えます")
		return
	}
	dbg_ask(.Other, command, fmt.tprintf(`{{"threadId":%d}}`, dbg.thread))
	dbg_moving()
}

dbg_continue :: proc() {dbg_move("continue")}
dbg_over :: proc() {dbg_move("next")}
dbg_into :: proc() {dbg_move("stepIn")}
dbg_outof :: proc() {dbg_move("stepOut")}

dbg_pause :: proc() {
	if dbg.on && !dbg.stopped do dbg_ask(.Other, "pause", fmt.tprintf(`{{"threadId":%d}}`, max(dbg.thread, 1)))
}

// Ends the program, too. An adapter that doesn't leave by itself is killed two seconds later.
dbg_stop :: proc() {
	if !dbg.on || dbg.bye != 0 do return
	dbg_moving()
	dbg.bye = ticks_ms() + 2000
	dbg_ask(.Other, "disconnect", `{"terminateDebuggee":true}`)
}

// The editor closes: give the program a moment to be ended.
dbg_quit :: proc() {
	dbg_stop()
	for dbg.on {
		dbg_poll()
		time.sleep(10 * time.Millisecond)
	}
}

dbg_eval_prompt :: proc() {
	if !dbg.stopped {
		toast("止まっているときだけ計算できます")
		return
	}
	b := cur_buf()
	sel := text_range(b, b.anchor, b.cur) if b != nil && has_sel(b) && b.anchor.line == b.cur.line else ""
	prompt_open("計算する式", 0xf188, sel, proc(s: string) {
		e := strings.trim_space(s)
		if e == "" || !dbg.stopped || dbg.frame >= len(dbg.frames) do return
		dbg_eval(e)
	})
}

dbg_eval :: proc(e: string) {
	dbg_say(fmt.tprintf("> %s", e))
	how := "repl" if dbg.kind == .Python else "watch" // to gdb "repl" means gdb commands
	dbg_ask(.Eval, "evaluate", fmt.tprintf(`{{"expression":%s,"frameId":%d,"context":%s}}`, q(e), dbg.frames[dbg.frame].id, q(how)))
}

// The variable under the mouse, with what stands before its dots: a.b.c
dbg_expr_at :: proc(b: ^Buffer, p: Pos) -> string {
	a, z := word_at(b, p)
	s := line_str(b, p.line)
	if a.line != p.line || z.line != p.line || a.col >= z.col || !is_word_byte(s[a.col]) || (s[a.col] >= '0' && s[a.col] <= '9') do return ""
	from := a.col
	for from > 1 && s[from - 1] == '.' && is_word_byte(s[from - 2]) {
		from -= 1
		for from > 0 && is_word_byte(s[from - 1]) do from -= 1
	}
	if z.col < len(s) && s[z.col] == '(' do return "" // a call would run something
	return s[from:z.col]
}

// true: the debugger answers instead of the language server.
dbg_hover :: proc(b: ^Buffer, p: Pos) -> bool {
	if !dbg.on || !dbg.stopped || dbg.frame >= len(dbg.frames) do return false
	e := dbg_expr_at(b, p)
	if e == "" do return false
	dbg.hover_at = p
	dbg_ask(.Hover, "evaluate", fmt.tprintf(`{{"expression":%s,"frameId":%d,"context":"hover"}}`, q(e), dbg.frames[dbg.frame].id), text = e)
	return true
}

// ---------------------------------------------------------------------------
// The panel

dbg_show :: proc() {
	if app.panel_on && app.panel_mode == .Debug do return
	app.panel_on, app.panel_mode, app.panel_focus, app.panel_scroll = true, .Debug, false, 0
}

dbg_toggle :: proc() {
	if app.panel_on && app.panel_mode == .Debug do app.panel_on = false
	else do dbg_show()
}

// The line the program stands at in the shown frame, -1: not in this file.
dbg_line :: proc(b: ^Buffer) -> int {
	if !dbg.stopped || dbg.frame >= len(dbg.frames) || dbg.frames[dbg.frame].path != b.path do return -1
	return dbg.frames[dbg.frame].line
}

draw_debug :: proc() {
	S := app.S
	r := app.panel
	small := app.ui - i32(S)
	x, w := r.x + 8 * S, r.w - 16 * S
	y := r.y + PANEL_TOP * S + 2 * S
	set_clip(r)
	defer reset_clip()
	if !dbg.on {
		ui_button(x, y, "ビルド中…" if dbg_building else "デバッグを始める", dbg_start, true, w, 0xf188, !dbg_building)
		y += 36 * S
		if len(breaks) == 0 do y = panel_note(y, "行番号をクリックすると、その行で止まります (F9)。始めるのは F4。", col("text.muted"))
	} else {
		state := "実行中…"
		if dbg.bye != 0 do state = "終了しています…"
		else if dbg.stopped {
			state = "停止中"
			if dbg.frame < len(dbg.frames) do state = fmt.tprintf("停止中: %s:%d", filepath.base(dbg.frames[dbg.frame].path), dbg.frames[dbg.frame].line + 1)
		}
		text(x + 4 * S, y + 16 * S, state, small, col("text.accent") if dbg.stopped else col("text.muted"))
		y += 26 * S
		b := (w - 16 * S) / 5
		if dbg.stopped do ui_button(x, y, "", dbg_continue, true, b, 0xf04b)
		else do ui_button(x, y, "", dbg_pause, false, b, 0xf04c, dbg.bye == 0)
		ui_button(x + (b + 4 * S), y, "", dbg_over, false, b, 0xf064, dbg.stopped)
		ui_button(x + 2 * (b + 4 * S), y, "", dbg_into, false, b, 0xf063, dbg.stopped)
		ui_button(x + 3 * (b + 4 * S), y, "", dbg_outof, false, b, 0xf062, dbg.stopped)
		ui_button(x + 4 * (b + 4 * S), y, "", dbg_stop, false, b, 0xf04d, dbg.bye == 0)
		TIPS := [5]string{"続ける (F5)" if dbg.stopped else "一時停止", "次の行へ (F10)", "関数の中へ (F11)", "関数の外へ (Shift+F11)", "終了 (Shift+F5)"}
		tip := ""
		for t, i in TIPS do if contains({x + f32(i) * (b + 4 * S), y, b, 28 * S}, app.mx, app.my) do tip = t
		y += 32 * S
		if tip != "" do text(x + 4 * S, y + 10 * S, tip, small, col("text.muted"))
		y += 18 * S
	}

	area := Rect{r.x, y, r.w - 1, r.y + r.h - y}
	set_clip(area)
	top := y
	y -= app.panel_scroll
	rh := 24 * S
	head :: proc(y: ^f32, area: Rect, label: string) {
		S := app.S
		text(area.x + 12 * S, y^ + 20 * S, label, app.ui - i32(S), col("text.accent"))
		y^ += 28 * S
	}
	row :: proc(y: ^f32, area: Rect, indent: f32, name, rest: string, c: Color, on: bool, run: proc(), arg: int, chevron := 0) {
		S := app.S
		small := app.ui - i32(S)
		rr := Rect{area.x + 4 * S, y^, area.w - 8 * S, 24 * S}
		y^ += rr.h
		if rr.y + rr.h < area.y || rr.y > area.y + area.h do return
		if on do rrect(rr, 5 * S, col("element.selected"))
		else if run != nil && contains(rr, app.mx, app.my) && contains(area, app.mx, app.my) do rrect(rr, 5 * S, col("element.hover"))
		bl := baseline(rr, small)
		x := rr.x + 8 * S + indent
		if chevron != 0 do draw_glyph_c(x, bl, 0xf078 if chevron > 0 else 0xf054, small - 4 * i32(S), col("text.muted"))
		x += 14 * S
		x += text(x, bl, name, small, c) + 8 * S
		text(x, bl, rest, small, col("text.muted"))
		if run != nil do click_area(rr, area, run, arg)
	}
	if len(dbg.vars) > 0 {
		head(&y, area, "変数")
		hidden := -1 // depth of a closed part
		for v, i in dbg.vars {
			if hidden >= 0 && v.depth > hidden do continue
			hidden = -1
			if v.asked && !v.open do hidden = v.depth
			row(&y, area, f32(v.depth) * 12 * S, v.name, v.value, col("text"), false, proc() {dbg_var_toggle(ui_arg)}, i, (1 if v.open else -1) if v.ref > 0 else 0)
		}
	}
	if len(dbg.frames) > 0 {
		head(&y, area, "呼び出し")
		for f, i in dbg.frames do row(&y, area, 0, f.name, fmt.tprintf("%s:%d", filepath.base(f.path), f.line + 1) if f.path != "" else "", col("text") if f.path != "" else col("text.muted"), i == dbg.frame, proc() {dbg_frame(ui_arg)}, i)
	}
	if len(breaks) > 0 {
		head(&y, area, "ブレークポイント")
		for br, i in breaks {
			yy := y
			del := Rect{area.x + area.w - 30 * S, yy, 24 * S, rh}
			click_area(del, area, proc() {break_remove(ui_arg)}, i) // before the row: the first match gets the click
			row(&y, area, 4 * S, fmt.tprintf("%s:%d", filepath.base(br.path), br.line + 1), br.cond, col("text"), false, proc() {
				if ui_arg < len(breaks) do goto_location(breaks[ui_arg].path, breaks[ui_arg].line, 0, false)
			}, i)
			rrect({area.x + 14 * S, yy + 8 * S, 8 * S, 8 * S}, 4 * S, col("error") if br.ok || !dbg.on else col("text.muted"))
			draw_glyph_c(del.x + 6 * S, baseline(del, small), 0xf00d, small - 2 * i32(S), col("text.muted"))
		}
	}
	if len(dbg_out) > 0 || dbg.stopped {
		head(&y, area, "出力")
		if dbg.stopped do row(&y, area, 0, "式を計算…", "", col("text.accent"), false, dbg_eval_prompt, 0)
		for l in dbg_out do for part in ai_wrap(l, area.w - 28 * S, small, true) {
			if y > area.y - 20 * S && y < area.y + area.h do text(area.x + 14 * S, y + 14 * S, part, small, col("text"))
			y += 19 * S
		}
	}
	app.panel_scroll = clamp(app.panel_scroll, 0, max(y + app.panel_scroll - top + 12 * S - area.h, 0))
}

break_remove :: proc(i: int) {
	if i < 0 || i >= len(breaks) do return
	path := breaks[i].path
	delete(breaks[i].cond)
	ordered_remove(&breaks, i)
	dbg_send_breaks(path)
	delete(path)
}

// In the gutter: the dot of a breakpoint, a pale one under the mouse, and where the program stands.
draw_break :: proc(b: ^Buffer, l: int, y: f32) {
	S := app.S
	d := 10 * S
	at := Rect{app.gutter.x + 7 * S, y + (app.line_h - d) / 2, d, d}
	if i := break_at(b.path, l) if len(breaks) > 0 else -1; i >= 0 {
		c := col("error") if breaks[i].ok || !dbg.on else col("text.muted")
		if breaks[i].cond != "" do rrect(at, 2 * S, c)
		else do rrect(at, d / 2, c)
	} else if app.my >= y && app.my < y + app.line_h && gutter_hit(app.mx, app.my) && dbg_language(b) {
		if kind, _ := runnable(b, l); kind != .None && run_hit(app.mx, app.my) do return // ▶ is there
		rrect(at, d / 2, with_alpha(col("error"), 90))
	}
	if dbg_line(b) == l do draw_glyph_c(app.gutter.x + 7 * S, y + app.line_h * 0.7, 0xf0da, app.fs, col("warning"))
}

// The part of the gutter that sets breakpoints: up to the end of the line number.
gutter_hit :: proc(x, y: f32) -> bool {
	return contains(app.gutter, x, y) && x < app.gutter.x + app.gutter.w - 2.6 * app.cell_w
}
