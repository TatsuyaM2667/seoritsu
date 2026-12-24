package main

// Staged / unstaged files of the git panel (git_panel.odin draws it). Plus next / previous change, a popup with the old text, and blame for one line.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

Git_Change :: struct {
	path: string, // absolute
	x, y: u8, // porcelain status: index, worktree
	old:  string, // its name before a staged rename
}
git_changes: [dynamic]Git_Change // filled by git_status_refresh

Git_Row_Kind :: enum {Staged_Header, Changes_Header, File}
Git_Row :: struct {
	kind:   Git_Row_Kind,
	change: int, // index in git_changes
	staged: bool,
	n:      int, // files below a header
}

// A file with both staged and newer edits is listed twice, like in `git status`.
git_rows :: proc() -> []Git_Row {
	rows := make([dynamic]Git_Row, context.temp_allocator)
	for staged in ([2]bool{true, false}) {
		h := len(rows)
		append(&rows, Git_Row{kind = .Staged_Header if staged else .Changes_Header, staged = staged})
		for c, i in git_changes {
			conflict := git_conflicted(c)
			in_index := !conflict && c.x != ' ' && c.x != '?'
			in_tree := conflict || c.y != ' '
			if in_index if staged else in_tree do append(&rows, Git_Row{.File, i, staged, 0})
		}
		rows[h].n = len(rows) - h - 1
	}
	return rows[:]
}

git_panel_toggle :: proc() {
	if app.panel_on && app.panel_mode == .Git {
		app.panel_mode = .Files
		return
	}
	app.panel_on, app.panel_mode, app.panel_scroll, app.panel_sel = true, .Git, 0, 0
	git_status_refresh()
	gh_refresh()
}

// Stages / unstages one file, or everything in the section for a header row.
git_toggle_stage :: proc(row: Git_Row) {
	if git_busy || (row.kind != .File && row.n == 0) do return
	path := git_changes[row.change].path if row.kind == .File else ""
	ok: bool
	msg: string
	switch { // literal: a file called "*" or ":x" is not a pattern
	case row.staged && path == "": ok, msg = git_run("reset", "-q")
	case row.staged: ok, msg = git_run("--literal-pathspecs", "reset", "-q", "--", path)
	case path == "": ok, msg = git_run("add", "-A", ":/")
	case: ok, msg = git_run("--literal-pathspecs", "add", "-A", "--", path)
	}
	if !ok do toast(msg)
	git_status_refresh()
}

git_row_open :: proc(row: Git_Row) {
	switch row.kind {
	case .Staged_Header, .Changes_Header:
	case .File:
		p := git_changes[row.change].path
		if !os.exists(p) || os.is_dir(p) {
			toast(fmt.tprintf("開けません (削除されたファイルかフォルダです): %s", rel_path(p)))
			return
		}
		push_nav()
		if b := open_file(p); b != nil && len(b.git) > 0 {
			clear(&b.extra)
			go(b, {int(b.git[0].line), 0}, false)
			scroll_center(b, b.cur)
		}
	}
}

// The change of one row side by side; what has no diff (a conflict, a folder) is opened.
git_row_diff :: proc(row: Git_Row) {
	if row.kind != .File do return
	c := git_changes[row.change]
	if git_conflicted(c) || os.is_dir(c.path) {
		git_row_open(row)
		return
	}
	if row.staged do diff_open(c.path, "HEAD", ":0", c.old)
	else do diff_open(c.path, ":0", "")
}

// ---------------------------------------------------------------------------
// Changes inside the file

// dir 1 / -1: the next / previous block of changed lines, wrapping around.
goto_change :: proc(b: ^Buffer, dir: int) {
	starts := make([dynamic]int, context.temp_allocator)
	for g, i in b.git do if i == 0 || g.line > b.git[i - 1].line + 1 do append(&starts, min(int(g.line), len(b.lines) - 1))
	if len(starts) == 0 {
		toast("git の変更はありません")
		return
	}
	l := starts[0] if dir > 0 else starts[len(starts) - 1]
	if dir > 0 {
		for s in starts do if s > b.cur.line {
			l = s
			break
		}
	} else {
		#reverse for s in starts do if s < b.cur.line {
			l = s
			break
		}
	}
	clear(&b.extra)
	go(b, {l, 0}, false)
	scroll_center(b, b.cur)
}

// Popup with the HEAD version of the change under the caret.
git_show_old :: proc(b: ^Buffer) {
	hunks, ok := buffer_hunks(b)
	if !ok {
		toast("git の前の版がありません (新しいファイルか、リポジトリの外です)")
		return
	}
	h, found := hunk_at(hunks[:], b.cur.line)
	switch {
	case !found: toast("カーソルの行に git の変更はありません")
	case len(h.old) == 0: toast("新しく追加された行です")
	case:
		app.hover_pos = b.cur
		show_hover(strings.join(h.old, "\n", context.temp_allocator))
	}
}

// Who last changed the caret's line. Blames the text as it is now, so unsaved edits don't shift lines.
git_blame_line :: proc(b: ^Buffer) {
	tmp := pj(state_dir(), "blame-buffer")
	defer os.remove(tmp)
	if os.write_entire_file(tmp, transmute([]u8)buffer_text(b)) != nil do return
	n := b.cur.line + 1
	st, out, _, err := os.process_exec({command = {"git", "-C", filepath.dir(b.path), "blame", "--porcelain", "--contents", tmp, "-L", fmt.tprintf("%d,%d", n, n), "--", b.path}}, context.temp_allocator)
	if err != nil || st.exit_code != 0 {
		toast("この行の履歴がありません")
		return
	}
	app.hover_pos = b.cur
	show_hover(blame_text(string(out)))
}

blame_text :: proc(porcelain: string) -> string {
	author, summary, date: string
	lines := strings.split_lines(porcelain, context.temp_allocator)
	hash := lines[0][:min(len(lines[0]), 8)]
	if hash == "00000000" do return "まだコミットされていない行です"
	for l in lines[1:] {
		if strings.has_prefix(l, "\t") do break // the line itself
		switch {
		case strings.has_prefix(l, "author "): author = l[7:]
		case strings.has_prefix(l, "summary "): summary = l[8:]
		case strings.has_prefix(l, "author-time "):
			sec, _ := strconv.parse_i64(l[12:])
			y, m, d := time.date(time.unix(sec, 0))
			date = fmt.tprintf("%04d-%02d-%02d", y, int(m), d)
		}
	}
	return fmt.tprintf("%s\n%s  %s  %s", summary, author, date, hash)
}
