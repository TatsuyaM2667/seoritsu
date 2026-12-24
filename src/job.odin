package main

// Commands that may take a while (git over the network, gh, npm, curl, formatters) run in the
// background: the window keeps working, `done` is called from the main loop when they end.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

Job :: struct {
	label: string, // shown in the status bar while it runs, "" = nothing to show
	pid:   posix.pid_t,
	fd:    posix.FD,
	out:   [dynamic]u8, // stdout and stderr
	eof:   bool,
	line:  proc(line: string), // each line as it arrives
	seen:  int, // bytes of `out` already given to `line`
	done:  proc(ok: bool, out: string),
	// for `done`: what the job is about
	buf:     ^Buffer,
	version: int,
	tag:     string,
}
jobs: [dynamic]^Job
job_now: ^Job // while its `done` runs

// Never waits for an answer on a terminal: git and ssh fail instead (or use a graphical SSH_ASKPASS).
JOB_ENV := [][2]string{{"GIT_TERMINAL_PROMPT", "0"}, {"GIT_EDITOR", "true"}, {"GH_PROMPT_DISABLED", "1"}, {"NO_COLOR", "1"}, {"LC_ALL", "C.UTF-8"}}

job_start :: proc(label: string, argv: []string, cwd: string, done: proc(ok: bool, out: string), line: proc(line: string) = nil) -> ^Job {
	args := make([]string, len(argv), context.temp_allocator)
	copy(args, argv)
	exe := argv[0] if strings.has_prefix(argv[0], "/") else find_app(argv[0])
	if exe == "" {
		toast(fmt.tprintf("%s が見つかりません", argv[0]))
		return nil
	}
	args[0] = exe
	pid, in_fd, out_fd, ok := spawn_piped(args, cwd if cwd != "" else "/", JOB_ENV, cli = true)
	if !ok {
		toast(fmt.tprintf("%s を起動できません", argv[0]))
		return nil
	}
	posix.close(in_fd)
	j := new(Job)
	j^ = {label = strings.clone(label), pid = pid, fd = out_fd, done = done, line = line}
	append(&jobs, j)
	return j
}

job_fds :: proc(out: ^[dynamic]posix.FD) {
	for j in jobs do if !j.eof do append(out, j.fd)
}

job_label :: proc() -> string {
	for j in jobs do if j.label != "" do return j.label
	return ""
}

job_running :: proc(label: string) -> bool {
	for j in jobs do if j.label == label do return true
	return false
}

@(private = "file")
job_read :: proc(j: ^Job) {
	buf: [65536]u8
	for !j.eof {
		n := posix.read(j.fd, &buf[0], len(buf))
		if n > 0 {
			append(&j.out, ..buf[:n])
			continue
		}
		if n < 0 && posix.errno() == .EINTR do continue
		if n == 0 || posix.errno() != .EAGAIN do j.eof = true
		break
	}
}

// Over when the process is, not when its output is: git's credential helpers may keep the pipe open.
job_poll :: proc() -> bool {
	changed := false
	for i := 0; i < len(jobs); {
		j := jobs[i]
		status: i32
		ended := posix.waitpid(j.pid, &status, {.NOHANG}) != 0
		job_read(j)
		for j.line != nil {
			n := strings.index_byte(string(j.out[j.seen:]), '\n')
			if n < 0 do break
			l := string(j.out[j.seen:][:n])
			j.seen += n + 1
			j.line(l)
			changed = true
		}
		if !ended {
			i += 1
			continue
		}
		ordered_remove(&jobs, i)
		job_now = j
		if j.done != nil do j.done(status == 0, string(j.out[:])) // may start the next one
		job_now = nil
		posix.close(j.fd)
		delete(j.out)
		delete(j.label)
		delete(j.tag)
		free(j)
		changed = true
	}
	return changed
}

job_cancel :: proc(label: string) {
	for j in jobs do if j.label == label do posix.kill(-j.pid, .SIGTERM)
}

// The line that says what went wrong: git and gh often follow it with hints.
job_error :: proc(out: string) -> string {
	last := ""
	for l in strings.split_lines(out, context.temp_allocator) {
		s := strings.trim_space(l)
		if s == "" do continue
		for p in ([?]string{"fatal: ", "error: ", "ERROR: ", "npm error ", "remote: error: "}) do if strings.has_prefix(s, p) do return s
		if strings.contains(s, "[rejected]") || strings.contains(s, "[remote rejected]") do return s
		if !strings.has_prefix(s, "hint:") do last = s
	}
	return last if last != "" else "失敗しました"
}

open_url :: proc(url: string) {
	if !strings.has_prefix(url, "https://") do return
	if find_in_path("xdg-open") == "" do toast(fmt.tprintf("ブラウザで開いてください: %s", url))
	else do spawn_detached({"xdg-open", url}, "/")
}

// ~/.local/share/seoritsu: what the editor installed itself (extensions, npm packages).
data_dir :: proc() -> string {
	dir := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if !strings.has_prefix(dir, "/") do dir = pj(os.get_env("HOME", context.temp_allocator), ".local/share")
	return pj(dir, "seoritsu")
}

// A small state file: one choice of the user.
pref_get :: proc(name: string) -> string {
	data, _ := os.read_entire_file(pj(state_dir(), name), context.temp_allocator)
	return strings.trim_space(string(data))
}
pref_set :: proc(name, value: string) {
	_ = os.write_entire_file(pj(state_dir(), name), transmute([]u8)value)
}

// ---------------------------------------------------------------------------
// npm packages (Copilot, Prettier, language servers written in JavaScript)

npm_dir :: proc() -> string {return pj(data_dir(), "npm")}

// No install scripts: these packages don't need them.
npm_install :: proc(label: string, pkgs: []string, done: proc(ok: bool, out: string), optional := false) -> bool {
	if find_app("npm") == "" {
		toast("npm が見つかりません (Node.js を入れてください)")
		return false
	}
	os.make_directory_all(npm_dir())
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "npm", "install", "--prefix", npm_dir(), "--ignore-scripts", "--no-audit", "--no-fund", "--loglevel=error")
	if !optional do append(&argv, "--omit=optional") // hundreds of MB of programs for other jobs
	append(&argv, ..pkgs)
	return job_start(label, argv[:], npm_dir(), done) != nil
}

// Node for the programs Zed or we downloaded: the system's, else Zed's own.
node_exe :: proc() -> string {
	if p := find_app("node"); p != "" do return p
	ents, _ := os.read_all_directory_by_path(pj(zed.data, "node"), context.temp_allocator)
	for e in ents do if p := pj(e.fullpath, "bin/node"); os.exists(p) do return strings.clone(p)
	return ""
}

// ---------------------------------------------------------------------------
// Sign in with a device code (GitHub, Copilot): a card with the code to type in the browser

device: struct {
	on:              bool,
	title, code, url: string,
	cancel:          proc(),
}

device_show :: proc(title, code, url: string, cancel: proc()) {
	delete(device.title)
	delete(device.code)
	delete(device.url)
	device = {true, strings.clone(title), strings.clone(code), strings.clone(url), cancel}
	plat_set_clipboard_text(code)
	open_url(url)
}

device_close :: proc() {
	device.on = false
	if device.cancel != nil do device.cancel()
	device.cancel = nil
}

draw_device :: proc() {
	if !device.on do return
	clear(&status_buttons) // only the card's own buttons work now
	S := app.S
	w, h := 420 * S, 210 * S
	r := Rect{(app.W - w) / 2, (app.H - h) / 2, w, h}
	popup(r)
	small := app.ui - i32(S)
	text(r.x + 24 * S, r.y + 36 * S, device.title, app.ui, col("text"))
	size := app.ui * 2
	text(r.x + (w - f32(text_width(device.code, size, false))) / 2, r.y + 88 * S, device.code, size, col("text.accent"), false)
	text(r.x + 24 * S, r.y + 122 * S, "開いたページにこのコードを貼り付けてください", small, col("text.muted"))
	text(r.x + 24 * S, r.y + 142 * S, "(コピー済みです。終わるとこの画面は自動で閉じます)", small, col("text.muted"))
	x := r.x + 24 * S
	x += ui_button(x, r.y + h - 44 * S, "コードをコピー", proc() {plat_set_clipboard_text(device.code)}, true) + 8 * S
	x += ui_button(x, r.y + h - 44 * S, "ページをもう一度開く", proc() {open_url(device.url)}) + 8 * S
	ui_button(x, r.y + h - 44 * S, "やめる", device_close)
}

// A framed button; returns its width. w = 0: as wide as its label.
ui_button :: proc(x, y: f32, label: string, run: proc(), primary := false, w: f32 = 0, icon: rune = 0, enabled := true) -> f32 {
	S := app.S
	size := app.ui - i32(S)
	lw := f32(text_width(label, size, true)) + (18 * S if icon != 0 else 0)
	w := w if w > 0 else lw + 20 * S
	r := Rect{x, y, w, 28 * S}
	if primary do rrect(r, 6 * S, col("element.selected"))
	if enabled && contains(r, app.mx, app.my) do rrect(r, 6 * S, col("element.hover"))
	rrect(r, 6 * S, col("accent") if primary && enabled else col("border"), max(S, 1))
	c := col("text") if enabled else col("text.placeholder")
	bl := baseline(r, size)
	tx := x + (w - lw) / 2
	if icon != 0 {
		draw_glyph_c(tx, bl, icon, size, col("text.accent") if enabled else c)
		tx += 18 * S
	}
	text(tx, bl, label, size, c)
	if enabled do append(&status_buttons, Ui_Button{r, run, 0})
	return w
}
