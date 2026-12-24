package main

// Zed-like workspace: title bar (project + git branch), breadcrumbs, git colors in the
// project panel, keyboard file operations in the panel, and an external terminal.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

git_branch: string // "" = not a repository, "HEAD" = detached
git_root: string
git_remote: string // its URL, "" = none
git_upstream, git_unborn: bool // the branch is on the remote / has no commit yet
git_ahead, git_behind: int
git_status: map[string]u8 // abs path -> 'M' modified, 'A' added/untracked, 'D' deleted (dirs: worst child)

git_status_refresh :: proc() {
	if project_root == "" do return
	defer views_refresh()
	for k in git_status do delete(k)
	clear(&git_status)
	for c in git_changes {delete(c.path); delete(c.old)}
	clear(&git_changes)
	delete(git_branch)
	delete(git_root)
	delete(git_remote)
	git_branch, git_root, git_remote = "", "", ""
	git_upstream, git_unborn, git_ahead, git_behind = false, false, 0, 0
	st, top, _, err := os.process_exec({command = {"git", "-C", project_root, "rev-parse", "--show-toplevel"}}, context.temp_allocator)
	if err != nil || st.exit_code != 0 do return
	root := strings.trim_space(string(top))
	if root == "" do return
	git_root = strings.clone(root)
	_, url, _, _ := os.process_exec({command = {"git", "-C", project_root, "config", "--get", "remote.origin.url"}}, context.temp_allocator)
	git_remote = strings.clone(strings.trim_space(string(url)))
	_, out, _, serr := os.process_exec({command = {"git", "-C", project_root, "status", "--porcelain", "--branch", "-z", "--untracked-files=all"}}, context.temp_allocator)
	if serr != nil do return
	// -z: names come raw, not quoted / escaped (Japanese file names)
	entries := strings.split(string(out), "\x00", context.temp_allocator)
	for i := 0; i < len(entries); i += 1 {
		l := entries[i]
		if i == 0 && strings.has_prefix(l, "## ") {
			git_head(l[3:])
			continue
		}
		if len(l) < 4 do continue
		xy := l[:2]
		p := l[3:]
		old := ""
		if (xy[0] == 'R' || xy[0] == 'C') && i + 1 < len(entries) { // the old name follows
			i += 1
			old = pj(root, entries[i], allocator = context.allocator)
		}
		kind: u8 = 'M'
		if xy == "??" || strings.contains_rune(xy, 'A') do kind = 'A'
		else if strings.contains_rune(xy, 'D') do kind = 'D'
		abs := pj(root, p)
		git_status[strings.clone(abs)] = kind
		append(&git_changes, Git_Change{strings.clone(abs), xy[0], xy[1], old})
		// mark parent folders up to the project root
		for d := filepath.dir(abs); len(d) > len(project_root) && strings.has_prefix(d, project_root); d = filepath.dir(d) {
			if d not_in git_status do git_status[strings.clone(d)] = 'M'
		}
	}
}

// "main...origin/main [ahead 1, behind 2]", "No commits yet on main", "HEAD (no branch)"
git_head :: proc(line: string) {
	s := line
	if strings.has_prefix(s, "No commits yet on ") do s, git_unborn = s[len("No commits yet on "):], true
	if i := strings.index(s, " ["); i >= 0 {
		info := strings.trim_suffix(s[i + 2:], "]")
		s = s[:i]
		git_upstream = info != "gone"
		for part in strings.split(info, ", ", context.temp_allocator) {
			if strings.has_prefix(part, "ahead ") do git_ahead, _ = strconv.parse_int(part[6:])
			if strings.has_prefix(part, "behind ") do git_behind, _ = strconv.parse_int(part[7:])
		}
	} else do git_upstream = strings.contains(s, "...")
	if i := strings.index(s, "..."); i >= 0 do s = s[:i]
	if i := strings.index_byte(s, ' '); i >= 0 do s = s[:i]
	git_branch = strings.clone(s)
}

git_color :: proc(path: string, fallback: Color) -> Color {
	switch git_status[path] {
	case 'M': return col("modified")
	case 'A': return col("created")
	case 'D': return col("deleted")
	}
	return fallback
}

// ---------------------------------------------------------------------------
// Activity bar: the always-visible icon rail beside the project panel. Every
// icon runs an existing command, so nothing here is a second implementation.

ACTIVITY_W :: 44 // unscaled

Activity :: enum {Files, Search, Git, Debug, Outline, AI, Extensions, Terminal, Commands}

activity_row :: proc(a: Activity) -> Rect {
	S := app.S
	r := app.activity
	y := r.y + 8 * S + f32(int(a)) * 50 * S
	if a == .Commands do y = r.y + r.h - 50 * S
	return {r.x + 4 * S, y, r.w - 8 * S, 42 * S}
}

activity_at :: proc(x, y: f32) -> (Activity, bool) {
	for a in Activity {
		if contains(activity_row(a), x, y) do return a, true
	}
	return .Files, false
}

activity_tip :: proc(a: Activity) -> string {
	switch a {
	case .Files: return "プロジェクトパネル"
	case .Search: return "プロジェクト内を検索"
	case .Git: return "git"
	case .Debug: return "デバッグ"
	case .Outline: return "アウトライン"
	case .AI: return "AI パネル"
	case .Extensions: return "拡張機能とテーマ"
	case .Terminal: return "ターミナル"
	case .Commands: return "コマンドパレット"
	}
	return ""
}

activity_icon :: proc(a: Activity) -> rune {
	switch a {
	case .Files: return 0xf07c
	case .Search: return 0xf002
	case .Git: return 0xf126
	case .Debug: return 0xf188
	case .Outline: return 0xf03a
	case .AI: return 0xe6a9
	case .Extensions: return 0xf12e
	case .Terminal: return 0xf120
	case .Commands: return 0xf0c9
	}
	return 0xf15b
}

activity_active :: proc(a: Activity) -> bool {
	switch a {
	case .Files: return app.panel_on && app.panel_mode == .Files
	case .Search: return app.mode == .Picker && app.pick_kind == .Search
	case .Git: return app.panel_on && app.panel_mode == .Git
	case .Debug: return app.panel_on && app.panel_mode == .Debug
	case .Outline: return app.panel_on && app.panel_mode == .Outline
	case .AI: return app.panel_on && app.panel_mode == .AI
	case .Extensions: return app.panel_on && app.panel_mode == .Extensions
	case .Terminal: return term.on
	case .Commands: return app.mode == .Picker && app.pick_kind == .Commands
	}
	return false
}

activity_run :: proc(a: Activity) {
	switch a {
	case .Files:
		if app.panel_on && app.panel_mode == .Files {
			app.panel_on, app.panel_focus = false, false
		} else {
			app.panel_on, app.panel_mode, app.panel_focus, app.panel_scroll = true, .Files, false, 0
		}
	case .Search: open_search()
	case .Git: git_panel_toggle()
	case .Debug: dbg_toggle()
	case .Outline: outline_toggle()
	case .AI: ai_toggle()
	case .Extensions: ext_toggle()
	case .Terminal: term_toggle()
	case .Commands: open_palette()
	}
}

activity_click :: proc(x, y: f32) -> bool {
	if app.activity.w <= 0 || !contains(app.activity, x, y) do return false
	if a, ok := activity_at(x, y); ok do activity_run(a)
	return true
}

draw_activity :: proc() {
	if app.activity.w <= 0 do return
	S := app.S
	r := app.activity
	size := app.ui + 2 * i32(S)
	fill(r, col("toolbar.background"))
	fill({r.x + r.w - 1, r.y, 1, r.h}, col("border"))
	set_clip(r)
	hovered, has_hover := activity_at(app.mx, app.my)
	for a in Activity {
		row := activity_row(a)
		on, hot := activity_active(a), has_hover && a == hovered
		if on do rrect(row, 6 * S, col("element.selected"))
		else if hot do rrect(row, 6 * S, col("element.hover"))
		if on do fill({r.x, row.y + 6 * S, 2 * S, row.h - 12 * S}, col("accent"))
		c := with_alpha(col("text"), 210) if !on && !hot else (col("text") if hot else col("text.accent"))
		icon := activity_icon(a)
		sz := size
		g := get_glyph(icon, sz, true)
		if g.h > 0 {
			n := i32(max(8, int(f32(sz) * f32(app.ui) / f32(g.h))))
			if n != sz do g, sz = get_glyph(icon, n, true), n
		}
		ix := i32(row.x + (row.w - f32(g.adv)) / 2)
		iy := i32(row.y + (row.h - f32(g.h)) / 2 + f32(g.top))
		glyph(ix, iy, icon, sz, c, true)
	}
	reset_clip()
	if has_hover {
		label := activity_tip(hovered)
		w := f32(text_width(label, app.ui, true)) + 20 * S
		h := 26 * S
		tr := activity_row(hovered)
		tip := Rect{
			min(r.x + r.w + 6 * S, app.W - w - 4 * S),
			clamp(tr.y + (tr.h - h) / 2, r.y, r.y + r.h - h),
			w, h,
		}
		popup(tip)
		text(tip.x + 10 * S, baseline(tip, app.ui), label, app.ui, col("text"))
	}
}

draw_start :: proc() {
	S := app.S
	r := app.editor
	set_clip(r)
	w := min(520 * S, r.w - 48 * S)
	h := min(492 * S, r.h - 48 * S)
	x, y := r.x + (r.w - w) / 2, r.y + (r.h - h) / 2
	card := Rect{x, y, w, h}
	rrect(card, 12 * S, col("panel.background"))
	rrect(card, 12 * S, col("border"), max(S, 1))
	text(x + 32 * S, y + 56 * S, "Seoritsu", app.ui * 3, col("text.accent"))
	text(x + 32 * S, y + 88 * S, "Zed の設定と言語サーバーを使う、軽いコードエディタ", app.ui, col("text.muted"))
	button :: proc(by, S, x, w, end: f32, icon: rune, label, hint: string, run: proc()) {
		br := Rect{x + 32 * S, by, w - 64 * S, 44 * S}
		if br.y + br.h > end do return // a low window: no room
		if contains(br, app.mx, app.my) do rrect(br, 8 * S, col("element.hover"))
		else do rrect(br, 8 * S, col("editor.background"))
		rrect(br, 8 * S, col("border.variant"), max(S, 1))
		draw_glyph_c(br.x + 14 * S, baseline(br, app.ui), icon, app.ui, col("text.accent"))
		text(br.x + 40 * S, baseline(br, app.ui), label, app.ui, col("text"))
		sz := app.ui - i32(S)
		hw := f32(text_width(hint, sz, true))
		text(br.x + br.w - hw - 14 * S, baseline(br, sz), hint, sz, col("text.muted"))
		append(&status_buttons, Ui_Button{br, run, 0})
	}
	by, end := y + 124 * S, y + h - 40 * S
	button(by, S, x, w, end, 0xf07b, "フォルダを開く", "Ctrl+O", proc() {open_folder_prompt()})
	button(by + 52 * S, S, x, w, end, 0xf15b, "ファイルを開く", "Ctrl+P", proc() {
		if project_root == "" do open_file_prompt()
		else do open_files_picker()
	})
	button(by + 104 * S, S, x, w, end, 0xf013, "最近のプロジェクト", "Ctrl+Alt+O", proc() {recent_picker()})
	button(by + 156 * S, S, x, w, end, 0xf15b, "新しいファイル", "Ctrl+N", proc() {new_file_prompt()})
	button(by + 208 * S, S, x, w, end, 0xf09b, "GitHub からクローン", "", gh_clone_picker)
	button(by + 260 * S, S, x, w, end, 0xf2d0, "新しいウィンドウ", "Ctrl+Shift+N", proc() {new_window()})
	text(x + 32 * S, y + h - 24 * S, "Ctrl+Shift+P  コマンドパレット", app.ui - i32(S), col("text.muted"))
	reset_clip()
}

// Editor and terminal start after the rail and the (optional) project panel.
panel_right :: proc() -> f32 {
	return app.panel.x + app.panel.w if app.panel_on else app.activity.w
}

// ---------------------------------------------------------------------------
// Title bar and breadcrumbs

draw_titlebar :: proc() {
	S := app.S
	r := app.titlebar
	fill(r, col("title_bar.background"))
	bl := baseline(r, app.ui)
	x := 8 * S
	title_button :: proc(x: f32, icon: rune, label: string, c: Color, run: proc()) -> f32 {
		S := app.S
		r := app.titlebar
		w := f32(text_width(label, app.ui, true)) + (20 * S if icon != 0 else 0) + 12 * S
		br := Rect{x, r.y + 4 * S, w, r.h - 8 * S}
		if contains(br, app.mx, app.my) do rrect(br, 5 * S, col("element.hover"))
		bl := baseline(r, app.ui)
		tx := x + 6 * S
		if icon != 0 {
			draw_glyph_c(tx, bl, icon, app.ui, col("text.muted"))
			tx += 20 * S
		}
		text(tx, bl, label, app.ui, c)
		append(&status_buttons, Ui_Button{br, run, 0})
		return w
	}
	root_label := "Seoritsu" if project_root == "" else filepath.base(project_root)
	x += title_button(x, 0, root_label, col("text"), recent_picker) + 4 * S
	if git_branch != "" do title_button(x, 0xe725, git_branch, col("text.muted"), branch_picker)
	if project_root != "" || cur_buf() != nil {
		last := task_last()
		b := cur_buf()
		if last == "*file*" do last = fmt.tprintf("%s を実行", filepath.base(b.path)) if b != nil else ""
		label := last if last != "" && utf8.rune_count(last) < 30 else "実行"
		w := f32(text_width(label, app.ui, true)) + 32 * S
		rx := r.w - 48 * S - 26 * S - w
		if rx > r.w / 2 {
			title_button(rx, 0xf04b, label, col("text.muted"), task_again)
			title_button(rx + w, 0xf078, "", col("text.muted"), task_picker)
		}
	}
	// window close (no server-side decorations on tiling compositors)
	cx := r.w - 40 * S
	if contains({cx, 0, 40 * S, r.h}, app.mx, app.my) do fill({cx, 0, 40 * S, r.h}, hex(0xf85149, 0x80))
	draw_glyph_c(cx + 14 * S, bl, 0xf00d, app.ui, col("text.muted"))
	fill({0, r.h - 1, r.w, 1}, col("border"))
}

draw_breadcrumbs :: proc() {
	S := app.S
	r := app.crumbs
	fill(r, col("toolbar.background"))
	if v := cur_view(); v != nil {
		draw_view_bar(v)
		return
	}
	b := cur_buf()
	if b == nil do return
	set_clip(r)
	sz := app.ui - i32(S)
	bl := baseline(r, sz)
	x := r.x + 14 * S
	parts := strings.split(rel_path(b.path), "/", context.temp_allocator)
	for p, i in parts {
		last := i == len(parts) - 1
		if last {
			g, gc := lang_glyph(p)
			draw_glyph_c(x, bl, g, sz, hex(gc))
			x += 18 * S
		}
		x += text(x, bl, p, sz, col("text") if last else col("text.muted"))
		if !last {
			x += 6 * S
			x += text(x, bl, "›", sz, col("text.muted")) + 6 * S
		}
	}
	reset_clip()
}

// ---------------------------------------------------------------------------
// Project panel: keyboard focus and file operations (Zed's keys)

PANEL_TOP :: PANEL_TABS + 4 // px above the first row (below the tabs), unscaled
PANEL_ROW :: 26

panel_focus_toggle :: proc() {
	if app.panel_on && app.panel_focus {
		app.panel_focus = false
		return
	}
	app.panel_on, app.panel_focus = true, true
	if b := cur_buf(); b != nil do panel_reveal(b.path)
}

// Expands the folders above path and selects its row.
panel_reveal :: proc(path: string) {
	if app.panel_mode != .Files do return // the other tabs use panel_sel / panel_scroll for their own rows
	for d := filepath.dir(path); len(d) > len(project_root) && strings.has_prefix(d, project_root); d = filepath.dir(d) {
		if !app.expanded[d] do app.expanded[strings.clone(d)] = true
	}
	rebuild_tree()
	for n, i in app.tree do if n.path == path do app.panel_sel = i
	panel_scroll_to_sel()
}

panel_scroll_to_sel :: proc(top: f32 = 0) {
	if app.panel.h == 0 do return // before the first layout there is no height to scroll in
	rh := PANEL_ROW * app.S
	y := f32(app.panel_sel) * rh
	if y < app.panel_scroll do app.panel_scroll = y
	h := app.panel.y + app.panel.h - (top if top > 0 else app.panel.y + PANEL_TOP * app.S)
	if y + rh > app.panel_scroll + h do app.panel_scroll = y + rh - h
}

panel_set_expanded :: proc(path: string, open: bool) {
	if open do app.expanded[strings.clone(path)] = true
	else do delete_key(&app.expanded, path)
	sel := app.tree[app.panel_sel].path if app.panel_sel < len(app.tree) else ""
	rebuild_tree()
	for n, i in app.tree do if n.path == sel do app.panel_sel = i
}

// Folder new entries go in: the selected folder, or the selected file's folder.
panel_target_dir :: proc() -> string {
	if app.panel_sel >= len(app.tree) do return project_root
	n := app.tree[app.panel_sel]
	return n.path if n.dir else filepath.dir(n.path)
}

panel_key :: proc(ev: Ev) {
	if app.panel_mode == .AI {
		ai.splash = 0 // any key skips the animation
		switch ev.key {
		case K_ESCAPE: app.panel_focus = false
		case K_RETURN, K_KP_ENTER: ai_prompt()
		}
		return
	}
	if app.panel_mode == .Extensions {
		switch ev.key {
		case K_ESCAPE: app.panel_focus = false
		case K_RETURN, K_KP_ENTER: ext_search_prompt()
		case K_DOWN: app.panel_scroll += EXT_ROW * app.S
		case K_UP: app.panel_scroll = max(app.panel_scroll - EXT_ROW * app.S, 0)
		}
		return
	}
	if app.panel_mode == .Debug {
		if ev.key == K_ESCAPE do app.panel_focus = false
		return
	}
	if app.panel_mode == .Git {
		git_panel_key(ev)
		return
	}
	if app.panel_mode == .Outline { // ↑↓ walk the symbols, Enter jumps
		n := len(outline.items)
		switch ev.key {
		case K_ESCAPE: app.panel_focus = false
		case K_UP: app.panel_sel = max(app.panel_sel - 1, 0)
		case K_DOWN: app.panel_sel = min(app.panel_sel + 1, max(n - 1, 0))
		case K_RETURN, K_KP_ENTER:
			outline_click(app.panel_sel)
			app.panel_focus = false
		}
		return
	}
	app.panel_sel = clamp(app.panel_sel, 0, max(len(app.tree) - 1, 0))
	has := len(app.tree) > 0
	shift := .Shift in ev.mods
	switch {
	case ev.key == K_ESCAPE:
		app.panel_focus = false
	case ev.key == K_UP:
		app.panel_sel = max(app.panel_sel - 1, 0)
	case ev.key == K_DOWN:
		app.panel_sel = min(app.panel_sel + 1, max(len(app.tree) - 1, 0))
	case ev.key == K_RIGHT && has:
		n := app.tree[app.panel_sel]
		if n.dir && !app.expanded[n.path] do panel_set_expanded(n.path, true)
		else if n.dir do app.panel_sel = min(app.panel_sel + 1, len(app.tree) - 1)
	case ev.key == K_LEFT && has:
		n := app.tree[app.panel_sel]
		if n.dir && app.expanded[n.path] {
			panel_set_expanded(n.path, false)
		} else {
			parent := filepath.dir(n.path)
			for m, i in app.tree do if m.path == parent do app.panel_sel = i
		}
	case (ev.key == K_RETURN || ev.key == K_KP_ENTER) && has:
		n := app.tree[app.panel_sel]
		if n.dir {
			panel_set_expanded(n.path, !app.expanded[n.path])
		} else {
			push_nav()
			open_file(n.path)
			app.panel_focus = false
		}
	case ev.key == 'A' || (ev.key == 'a' && shift):
		panel_input(.New_Dir, "")
	case ev.key == 'a':
		panel_input(.New_File, "")
	case (ev.key == 'r' || ev.key == K_F2_) && has:
		panel_input(.Rename_File, app.tree[app.panel_sel].name)
	case (ev.key == K_DELETE || ev.key == K_BACKSPACE) && has:
		n := app.tree[app.panel_sel]
		if app.trash_armed != n.path {
			delete(app.trash_armed)
			app.trash_armed = strings.clone(n.path)
			toast(fmt.tprintf("もう一度押すと %s をゴミ箱へ移動します", n.name))
			return
		}
		trash_with_toast(n.path)
	}
	delete(app.trash_armed)
	app.trash_armed = ""
	panel_scroll_to_sel()
}

panel_input :: proc(m: Mode, initial: string) {
	app.panel_target = strings.clone(panel_target_dir() if m != .Rename_File else app.tree[app.panel_sel].path)
	app.mode = m
	clear(&app.input)
	append(&app.input, initial)
}

refresh_tree :: proc() {
	git_status_refresh()
	rebuild_tree()
	app.panel_sel = clamp(app.panel_sel, 0, max(len(app.tree) - 1, 0))
}

// Enter in the new file / folder / rename bar.
submit_file_op :: proc(name: string) {
	defer {
		delete(app.panel_target)
		app.panel_target = ""
	}
	mode := app.mode
	app.mode = .Edit
	name := strings.trim_space(name)
	if name == "" || strings.contains(name, "..") || strings.has_prefix(name, "/") {
		toast("その名前は使えません")
		return
	}
	switch mode {
	case .New_File, .New_Dir:
		p := pj(app.panel_target, name)
		if os.exists(p) {
			toast(fmt.tprintf("すでにあります: %s", name))
			return
		}
		if mode == .New_Dir {
			if os.make_directory_all(p) != nil do toast("フォルダを作れませんでした")
			refresh_tree()
			panel_reveal(p)
			return
		}
		os.make_directory_all(filepath.dir(p))
		if os.write_entire_file(p, []u8{}) != nil {
			toast("ファイルを作れませんでした")
			return
		}
		refresh_tree()
		panel_reveal(p)
		open_file(p)
		app.panel_focus = false
	case .Rename_File:
		old := app.panel_target
		p := pj(filepath.dir(old), name)
		if p == old do return
		if os.exists(p) {
			toast(fmt.tprintf("すでにあります: %s", name))
			return
		}
		if os.rename(old, p) != nil {
			toast("名前を変更できませんでした")
			return
		}
		retarget_buffers(old, p)
		refresh_tree()
		panel_reveal(p)
	case .Edit, .Find, .Replace, .Line, .Rename, .Picker, .Prompt:
	}
}

// Open tabs follow a moved / renamed file (or everything under a moved folder).
retarget_buffers :: proc(old, new: string) {
	for b in all_bufs() {
		if !is_under(b.path, old) do continue
		lsp_close(b)
		np := strings.concatenate({new, b.path[len(old):]})
		delete(b.path)
		b.path = np
		lsp_open(b)
	}
}

close_buffers_under :: proc(path: string) {
	for b in all_bufs() do if is_under(b.path, path) do remove_from_other_panes(b)
	for i := len(app.bufs) - 1; i >= 0; i -= 1 {
		b := app.bufs[i]
		if !is_under(b.path, path) do continue
		b.dirty = false // the file is in the trash now; nothing to keep
		close_tab(i)
	}
}

// freedesktop.org trash: ~/.local/share/Trash/{files,info}. Never deletes outright.
move_to_trash :: proc(path: string) -> bool {
	data := os.get_env("XDG_DATA_HOME", context.temp_allocator)
	if data == "" do data = pj(os.get_env("HOME", context.temp_allocator), ".local/share")
	files, info := pj(data, "Trash/files"), pj(data, "Trash/info")
	os.make_directory_all(files)
	os.make_directory_all(info)
	base := filepath.base(path)
	name := base
	for i := 2; os.exists(pj(files, name)) || os.exists(pj(info, strings.concatenate({name, ".trashinfo"}, context.temp_allocator))); i += 1 {
		name = fmt.tprintf("%s.%d", base, i)
	}
	now := time.now()
	y, mo, d := time.date(now)
	h, mi, s := time.clock(now)
	ti := fmt.tprintf("[Trash Info]\nPath=%s\nDeletionDate=%04d-%02d-%02dT%02d:%02d:%02d\n", uri(path)[len("file://"):], y, int(mo), d, h, mi, s)
	ip := pj(info, strings.concatenate({name, ".trashinfo"}, context.temp_allocator))
	if os.write_entire_file(ip, transmute([]u8)ti) != nil do return false
	if os.rename(path, pj(files, name)) != nil { // shortcut: no cross-filesystem trash ($topdir/.Trash), the file just stays
		os.remove(ip)
		return false
	}
	return true
}

// ---------------------------------------------------------------------------
// Terminal: an external app opened in the project folder (kuraokami by default)

TERMINALS :: []string{"kuraokami", "ghostty", "foot", "kitty", "alacritty", "wezterm", "konsole", "gnome-terminal", "xterm"}

terminal_pref_path :: proc() -> string {
	return pj(state_dir(), "terminal")
}

// The saved choice if it is still installed, else the first installed one.
terminal_app :: proc() -> string {
	if data, err := os.read_entire_file(terminal_pref_path(), context.temp_allocator); err == nil {
		if p := find_app(strings.trim_space(string(data))); p != "" do return p
	}
	for t in TERMINALS do if p := find_app(t); p != "" do return p
	return ""
}

open_terminal :: proc(dir := "") {
	term := terminal_app()
	if term == "" {
		toast("ターミナルアプリが見つかりません")
		return
	}
	cwd := dir if dir != "" else project_root
	// kuraokami starts in the home folder or brings a closed window back unless it is told where
	if filepath.base(term) == "kuraokami" && cwd != "" do spawn_detached({term, "--working-directory", cwd}, cwd)
	else do spawn_detached({term}, cwd)
}

choose_terminal :: proc() {
	items := make([dynamic]Pick)
	cur := filepath.base(terminal_app())
	for t in TERMINALS {
		if find_app(t) == "" do continue
		append(&items, Pick{label = strings.clone(t), detail = strings.clone("使用中" if t == cur else ""), path = strings.clone(t)})
	}
	picker_open(.Terminal, "ターミナルアプリを選ぶ…", items)
}

set_terminal :: proc(name: string) {
	os.make_directory_all(filepath.dir(terminal_pref_path()))
	_ = os.write_entire_file(terminal_pref_path(), transmute([]u8)name)
	toast(fmt.tprintf("ターミナル: %s", name))
}
