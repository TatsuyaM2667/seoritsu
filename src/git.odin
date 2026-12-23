package main

// Git panel (left panel tab): staged / unstaged files, stage with a click, commit what is
// staged. Plus next / previous change, a popup with the old text, and blame for one line.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

Git_Change :: struct {
	path: string, // absolute
	x, y: u8, // porcelain status: index, worktree
}
git_changes: [dynamic]Git_Change // filled by git_status_refresh

Git_Row_Kind :: enum {Commit, Staged_Header, Changes_Header, File}
Git_Row :: struct {
	kind:   Git_Row_Kind,
	change: int, // index in git_changes
	staged: bool,
	n:      int, // files below a header
}

// A file with both staged and newer edits is listed twice, like in `git status`.
git_rows :: proc() -> []Git_Row {
	rows := make([dynamic]Git_Row, context.temp_allocator)
	append(&rows, Git_Row{kind = .Commit})
	for staged in ([2]bool{true, false}) {
		h := len(rows)
		append(&rows, Git_Row{kind = .Staged_Header if staged else .Changes_Header, staged = staged})
		for c, i in git_changes {
			conflict := c.x == 'U' || c.y == 'U' || (c.x == c.y && (c.x == 'A' || c.x == 'D'))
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
}

// Stages / unstages one file, or everything in the section for a header row.
git_toggle_stage :: proc(row: Git_Row) {
	if row.kind == .Commit || (row.kind != .File && row.n == 0) do return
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

git_commit_staged_prompt :: proc() {
	git_status_refresh()
	if git_rows()[1].n == 0 {
		toast("ステージ済みの変更がありません")
		return
	}
	prompt_open("コミットメッセージ (ステージ済みの変更だけをコミット)", 0xe729, "", proc(q: string) {
		if strings.trim_space(q) == "" do return
		ok, msg := git_run("commit", "-m", q)
		toast("コミットしました" if ok else msg)
		after_git()
	})
}

git_row_open :: proc(row: Git_Row) {
	switch row.kind {
	case .Commit: git_commit_staged_prompt()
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

git_panel_click :: proc(i: int, x: f32) {
	rows := git_rows()
	if i < 0 || i >= len(rows) do return
	app.panel_sel = i
	if rows[i].kind != .Commit && x > app.panel.x + app.panel.w - 34 * app.S do git_toggle_stage(rows[i])
	else do git_row_open(rows[i])
}

// ↑↓ move, Space stages / unstages, Enter opens, c commits.
git_panel_key :: proc(ev: Ev) {
	rows := git_rows()
	app.panel_sel = clamp(app.panel_sel, 0, len(rows) - 1)
	switch ev.key {
	case K_ESCAPE: app.panel_focus = false
	case K_UP: app.panel_sel = max(app.panel_sel - 1, 0)
	case K_DOWN: app.panel_sel = min(app.panel_sel + 1, len(rows) - 1)
	case ' ': git_toggle_stage(rows[app.panel_sel])
	case 'c': git_commit_staged_prompt()
	case K_RETURN, K_KP_ENTER: git_row_open(rows[app.panel_sel])
	}
	panel_scroll_to_sel()
}

draw_git_panel :: proc() {
	S := app.S
	r := app.panel
	top := r.y + PANEL_TOP * S
	small := app.ui - i32(S)
	if git_branch == "" {
		text(r.x + 14 * S, top + 20 * S, "git リポジトリではありません", small, col("text.muted"))
		return
	}
	area := Rect{r.x, top, r.w, r.h - PANEL_TOP * S}
	rh := PANEL_ROW * S
	for g, i in git_rows() {
		y := top + f32(i) * rh - app.panel_scroll
		if y + rh < top do continue
		if y > r.y + r.h do break
		set_clip(area)
		row := Rect{r.x + 4 * S, y, r.w - 8 * S, rh}
		hot := contains(row, app.mx, app.my)
		if app.panel_focus && i == app.panel_sel do rrect(row, 5 * S, col("element.selected"))
		else if hot do rrect(row, 5 * S, col("element.hover"))
		bl := baseline(row, app.ui)
		if g.kind == .Commit {
			draw_glyph_c(row.x + 10 * S, bl, 0xe729, app.ui, col("text.accent"))
			text(row.x + 32 * S, bl, "ステージ済みをコミット…", app.ui, col("text"))
			continue
		}
		if g.kind == .File || g.n > 0 {
			mark := "−" if g.staged else "+"
			text(row.x + row.w - 20 * S, bl, mark, app.ui, col("text") if hot else col("text.muted"))
		}
		set_clip({area.x, area.y, area.w - 30 * S, area.h}) // long names stop before the +/− column
		if g.kind != .File {
			text(row.x + 8 * S, bl, fmt.tprintf("%s (%d)", "ステージ済み" if g.staged else "変更", g.n), small, col("text.muted"))
			continue
		}
		c := git_changes[g.change]
		code := c.x if g.staged else c.y
		kc := col("modified")
		if code == 'A' || code == '?' do kc = col("created")
		else if code == 'D' || code == 'U' do kc = col("deleted")
		text(row.x + 10 * S, bl, fmt.tprintf("%c", rune(code)), app.ui, kc)
		x := row.x + 28 * S
		x += text(x, bl, filepath.base(c.path), app.ui, col("text")) + 8 * S
		if d := rel_path(filepath.dir(c.path)); d != "" do text(x, bl, d, small, col("text.muted"))
	}
	reset_clip()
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
