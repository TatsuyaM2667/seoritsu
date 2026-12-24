package main

// ▶ Run: what this project (or the open file) can be started with, in the built-in terminal.
// Zed's tasks.json (the user's and the project's), build files, scripts. Nothing runs by itself:
// only what the user picks, and the list shows the command.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Task :: struct {
	label, line: string, // what the list shows, what the shell gets
	dir:         string, // "": the project
	save:        string, // "all" (default), "current", "none"
	detached:    bool, // Zed's "reveal": "never": a program with its own window
}

// 'It'\''s'
shell_quote :: proc(s: string) -> string {
	plain := s != ""
	for i in 0 ..< len(s) do if c := s[i]; !(is_word_byte(c) && c < 0x80) && strings.index_byte("-./:=@%+,", c) < 0 do plain = false
	if plain do return s
	q, _ := strings.replace_all(s, "'", `'\''`, context.temp_allocator)
	return fmt.tprintf("'%s'", q)
}

// $ZED_FILE and friends for the open file.
task_vars :: proc() -> map[string]string {
	m := make(map[string]string, context.temp_allocator)
	m["ZED_WORKTREE_ROOT"] = project_root
	m["ZED_WORKTREE_NAME"] = filepath_base(project_root)
	if b := cur_buf(); b != nil {
		m["ZED_FILE"] = b.path
		m["ZED_FILENAME"] = filepath.base(b.path)
		m["ZED_DIRNAME"] = filepath.dir(b.path)
		m["ZED_RELATIVE_FILE"] = rel_path(b.path)
		m["ZED_RELATIVE_DIR"] = rel_path(filepath.dir(b.path))
		m["ZED_STEM"] = filepath.stem(b.path)
		m["ZED_ROW"] = fmt.tprint(b.cur.line + 1)
		m["ZED_COLUMN"] = fmt.tprint(b.cur.col + 1)
		m["ZED_LANGUAGE"] = b.lang.name if b.lang != nil else ""
		m["ZED_SELECTED_TEXT"] = text_range(b, b.anchor, b.cur)
	}
	return m
}

// $ZED_X, ${ZED_X}, ${ZED_X:default}. ok = false: one without a value or default is used (Zed hides such tasks).
task_expand :: proc(s: string, vars: map[string]string) -> (out: string, ok: bool) {
	sb := strings.builder_make(context.temp_allocator)
	ok = true
	for i := 0; i < len(s); {
		if strings.has_prefix(s[i:], "$ZED_") || strings.has_prefix(s[i:], "${ZED_") {
			from := i + (2 if s[i + 1] == '{' else 1)
			j := from
			for j < len(s) && (s[j] == '_' || (s[j] >= 'A' && s[j] <= 'Z')) do j += 1
			name, def, has_def := s[from:j], "", false
			if s[i + 1] == '{' {
				e := strings.index_byte(s[j:], '}')
				if e < 0 do return s, false
				if s[j] == ':' do def, has_def = s[j + 1:j + e], true
				j += e + 1
			}
			v := vars[name] or_else ""
			if v == "" {
				v = def
				if !has_def && name != "ZED_SELECTED_TEXT" do ok = false
			}
			strings.write_string(&sb, v)
			i = j
			continue
		}
		strings.write_byte(&sb, s[i])
		i += 1
	}
	return strings.to_string(sb), ok
}

// A Zed task as one shell line. Arguments are filled in here and quoted; a command that is a piece of shell
// gets the values as environment variables, so a file name is never read as shell code.
task_from_zed :: proc(v: json.Value, vars: map[string]string) -> (t: Task, ok: bool) {
	label, command := str(obj(v, "label")), str(obj(v, "command"))
	args, _ := obj(v, "args").(json.Array)
	words := make([dynamic]string, context.temp_allocator)
	for a in args do append(&words, str(a))
	// Zed in a Flatpak leaves its sandbox with this; we are outside already
	if filepath.base(command) == "host-spawn" && len(words) > 0 do command = pop_front(&words)
	else do for p in ([?]string{"/app/bin/host-spawn ", "flatpak-spawn --host "}) do command = strings.trim_prefix(command, p)
	if label == "" || command == "" do return
	sb := strings.builder_make(context.temp_allocator)
	if env, has := obj(v, "env").(json.Object); has do for k, e in env {
		if !task_name_ok(k) do return
		x := task_expand(str(e), vars) or_return
		fmt.sbprintf(&sb, "%s=%s ", k, shell_quote(x))
	}
	if strings.contains(command, "ZED_") {
		_ = task_expand(command, vars) or_return
		for k, val in vars do if strings.contains(command, k) do fmt.sbprintf(&sb, "%s=%s ", k, shell_quote(val))
		for k in vars do command, _ = strings.replace_all(command, fmt.tprintf("${{%s:", k), fmt.tprintf("${{%s:-", k), context.temp_allocator) // the shell's way to write a default
		fmt.sbprintf(&sb, "sh -c %s", shell_quote(command))
	} else do strings.write_string(&sb, command)
	for a in words {
		x := task_expand(a, vars) or_return
		fmt.sbprintf(&sb, " %s", shell_quote(x))
	}
	t.label = task_expand(label, vars) or_return
	t.line = strings.to_string(sb)
	t.dir = task_expand(str(obj(v, "cwd")), vars) or_return
	t.save = str(obj(v, "save"))
	t.detached = str(obj(v, "reveal")) == "never"
	return t, true
}

task_name_ok :: proc(s: string) -> bool {
	for i in 0 ..< len(s) do if c := s[i]; !is_word_byte(c) || c >= 0x80 do return false
	return s != ""
}

@(private = "file")
zed_tasks :: proc(path: string, out: ^[dynamic]Task) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, .JSON5, allocator = context.temp_allocator)
	if perr != .None {
		toast(fmt.tprintf("読めません: %s", path))
		return
	}
	vars := task_vars()
	arr, _ := v.(json.Array)
	for x in arr do if t, ok := task_from_zed(x, vars); ok do append(out, t)
}

// How to run one file, by its ending.
@(private = "file")
file_task :: proc(path: string) -> string {
	f := shell_quote(filepath.base(path))
	if strings.has_prefix(f, "-") do f = fmt.tprintf("./%s", f) // not an option
	bin := fmt.tprintf("\"${{TMPDIR:-/tmp}}/seoritsu-run-%x\"", hash.fnv32a(transmute([]u8)path))
	exe, line := "", ""
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".py": exe, line = "python3", fmt.tprintf("python3 %s", f)
	case ".js", ".mjs", ".cjs", ".ts", ".mts": exe, line = "node", fmt.tprintf("node %s", f)
	case ".sh": exe, line = "sh", fmt.tprintf("sh %s", f)
	case ".bash": exe, line = "bash", fmt.tprintf("bash %s", f)
	case ".zsh": exe, line = "zsh", fmt.tprintf("zsh %s", f)
	case ".rb": exe, line = "ruby", fmt.tprintf("ruby %s", f)
	case ".lua": exe, line = "lua", fmt.tprintf("lua %s", f)
	case ".pl": exe, line = "perl", fmt.tprintf("perl %s", f)
	case ".php": exe, line = "php", fmt.tprintf("php %s", f)
	case ".java": exe, line = "java", fmt.tprintf("java %s", f)
	case ".go": exe, line = "go", fmt.tprintf("go run %s", f)
	case ".zig": exe, line = "zig", fmt.tprintf("zig run %s", f)
	case ".odin": exe, line = "odin", fmt.tprintf("odin run %s -file", f)
	case ".c": exe, line = "cc", fmt.tprintf("cc -Wall -o %s %s -lm && %s", bin, f, bin)
	case ".cpp", ".cc", ".cxx": exe, line = "c++", fmt.tprintf("c++ -Wall -o %s %s && %s", bin, f, bin)
	case ".rs": exe, line = "rustc", fmt.tprintf("rustc -o %s %s && %s", bin, f, bin)
	}
	return line if exe != "" && find_app(exe) != "" else ""
}

make_targets :: proc(makefile: string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for l in strings.split_lines(makefile, context.temp_allocator) {
		i := strings.index_byte(l, ':')
		if i <= 0 || (i + 1 < len(l) && l[i + 1] == '=') || strings.has_prefix(l[i:], "::=") do continue
		ok := l[0] != '.'
		for k in 0 ..< i do if c := l[k]; !is_word_byte(c) && c != '-' && c != '.' && c != '/' do ok = false
		if ok && !slice.contains(out[:], l[:i]) do append(&out, l[:i])
		if len(out) >= 30 do break
	}
	return out[:]
}

tasks_collect :: proc() -> []Task {
	out := make([dynamic]Task, context.temp_allocator)
	root := project_root
	if b := cur_buf(); b != nil do if line := file_task(b.path); line != "" do append(&out, Task{label = fmt.tprintf("%s を実行", filepath.base(b.path)), line = line, dir = filepath.dir(b.path)})
	if root != "" {
		zed_tasks(pj(root, ".zed/tasks.json"), &out)
		read :: proc(name: string) -> (string, bool) {
			data, err := os.read_entire_file(pj(project_root, name), context.temp_allocator)
			return string(data), err == nil
		}
		add :: proc(out: ^[dynamic]Task, exe: string, lines: ..string) {
			if find_app(exe) != "" do for l in lines do append(out, Task{label = l, line = l})
		}
		for s in ([?]string{"build.sh", "run.sh", "test.sh"}) do if os.exists(pj(root, s)) {
			line := fmt.tprintf("./%s", s) if is_exe(pj(root, s)) else fmt.tprintf("sh %s", s)
			append(&out, Task{label = line, line = line})
		}
		if data, ok := read("package.json"); ok {
			pm := "npm"
			for lock in ([?][2]string{{"pnpm-lock.yaml", "pnpm"}, {"yarn.lock", "yarn"}, {"bun.lock", "bun"}, {"bun.lockb", "bun"}}) do if os.exists(pj(root, lock[0])) do pm = lock[1]
			if v, err := json.parse(transmute([]u8)data, allocator = context.temp_allocator); err == .None && find_app(pm) != "" {
				names := make([dynamic]string, context.temp_allocator)
				scripts, _ := obj(v, "scripts").(json.Object)
				for k in scripts do append(&names, k)
				slice.sort(names[:]) // a JSON object has no order here
				for k in names do append(&out, Task{label = fmt.tprintf("%s run %s", pm, k), line = fmt.tprintf("%s run %s", pm, shell_quote(k))})
			}
		}
		if os.exists(pj(root, "Cargo.toml")) do add(&out, "cargo", "cargo run", "cargo test", "cargo build --release", "cargo clippy")
		if os.exists(pj(root, "build.zig")) do add(&out, "zig", "zig build", "zig build run", "zig build test")
		if os.exists(pj(root, "go.mod")) do add(&out, "go", "go run .", "go test ./...", "go build ./...")
		if os.exists(pj(root, "CMakeLists.txt")) do add(&out, "cmake", "cmake -B build && cmake --build build")
		if os.exists(pj(root, "meson.build")) do add(&out, "meson", "meson setup build --reconfigure && meson compile -C build")
		for m in ([?]string{"GNUmakefile", "makefile", "Makefile"}) do if data, ok := read(m); ok && find_app("make") != "" {
			append(&out, Task{label = "make", line = "make"})
			for t in make_targets(data) do append(&out, Task{label = fmt.tprintf("make %s", t), line = fmt.tprintf("make %s", t)})
			break
		}
	}
	zed_tasks(pj(zed.config, "tasks.json"), &out)
	return out[:]
}

@(private = "file")
task_pref :: proc() -> string {return fmt.tprintf("%x.task", hash.fnv64a(transmute([]u8)project_root))}

// The task the ▶ button starts: the last one of this project, "" = none yet.
task_last :: proc() -> string {
	if !task_known {
		task_known = true
		task_label = strings.clone(pref_get(task_pref()))
	}
	return task_label
}
task_label: string
task_known: bool

task_again :: proc() {
	last := task_last()
	b := cur_buf()
	for t in tasks_collect() do if last != "" && (t.label == last || (last == "*file*" && b != nil && t.label == fmt.tprintf("%s を実行", filepath.base(b.path)))) {
		task_run(t)
		return
	}
	task_picker()
}

task_picker :: proc() {
	items := make([dynamic]Pick)
	for t in tasks_collect() do append(&items, Pick{label = strings.clone(t.label), detail = strings.clone(t.line if t.line != t.label else "")})
	if len(items) == 0 {
		delete(items)
		toast("実行できるものが見つかりません (.zed/tasks.json に書くと増やせます)")
		return
	}
	picker_open(.Task, "実行するものを選ぶ… (次からは F5)", items)
}

// What runs is what the list showed, even if a file changed in between.
task_choose :: proc(p: Pick) {
	for t in tasks_collect() do if t.label == p.label && t.line == (p.detail if p.detail != "" else p.label) {
		task_run(t)
		return
	}
	toast("一覧が変わりました。もう一度選んでください")
}

task_run :: proc(t: Task) {
	delete(task_label)
	task_known = true
	b := cur_buf()
	// "this file" stays "this file" when another one is open
	is_file := b != nil && t.label == fmt.tprintf("%s を実行", filepath.base(b.path))
	task_label = strings.clone("*file*" if is_file else t.label)
	pref_set(task_pref(), task_label)
	if !dump_run do switch t.save {
	case "none":
	case "current": if b != nil && b.dirty do finish_save(b)
	case: for x in all_bufs() do if x.dirty do finish_save(x)
	}
	if t.detached {
		spawn_detached({"/bin/sh", "-c", t.line}, t.dir if t.dir != "" else project_root)
		return
	}
	term_command(t.line, t.dir if t.dir != "" else project_root)
}

// Runs a line in the built-in terminal; a shell that waits at its prompt is used again.
term_command :: proc(line, dir: string) {
	started := !term.alive || !term_idle() // a new one starts in the project's folder
	if term.alive && !term_idle() do term_new()
	else do if !term.on do term_toggle()
	if !term.alive do return
	term.on, term.focus = true, true
	cd := fmt.tprintf("cd %s && ", shell_quote(dir)) if (project_root if started else term_cwd()) != dir && dir != "" else ""
	term_write(fmt.tprintf("\x15%s%s\r", cd, line)) // Ctrl+U: drops what was typed but not sent
}
