package main

// Changes made by the AI. The AI commands stay read-only: they describe a change in their answer
// (AI_EDIT_RULES) and the editor makes it in its buffers, unsaved and undoable. So one mechanism
// serves every AI, and what may be touched is decided here: files of the project, never .git.

import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"

AI_EDIT_RULES :: `[You answer inside a narrow side panel of a code editor. Be brief, write plain text, put code in fenced blocks. You can read the project; you have no editing tools and cannot run commands. When the user asks you to change code, the editor makes the change for you: write each change in exactly this form, outside of code fences:
<<<<<<< path/from/the/project/root
the exact current lines to replace (whole lines, enough of them to occur only once in the file)
=======
the new lines
>>>>>>>
Leave the first part empty to create a new file. Use this form only for changes the user asked for, never for examples or suggestions.]
`

AI_Edit :: struct {
	path:     string,
	old, new: []string, // lines
}

// What the last answer changed, for "undo all of it".
@(private = "file")
ai_undo: [dynamic]struct {
	path:  string,
	group: int,
}

// Complete blocks only; the strings point into s.
ai_parse_edits :: proc(s: string) -> []AI_Edit {
	out := make([dynamic]AI_Edit, context.temp_allocator)
	lines := strings.split_lines(s, context.temp_allocator)
	start, mid := -1, -1
	for l, i in lines {
		switch {
		case strings.has_prefix(l, "<<<<<<< "): start, mid = i, -1
		case start >= 0 && mid < 0 && l == "=======": mid = i
		case mid >= 0 && strings.has_prefix(l, ">>>>>>>"):
			append(&out, AI_Edit{strings.trim(l_path(lines[start]), " `"), lines[start + 1:mid], lines[mid + 1:i]})
			start, mid = -1, -1
		}
	}
	return out[:]
	l_path :: proc(l: string) -> string {return l[len("<<<<<<< "):]}
}

@(private = "file")
real_path :: proc(p: string) -> string {
	r := posix.realpath(strings.clone_to_cstring(p, context.temp_allocator))
	if r == nil do return ""
	defer libc.free(rawptr(r))
	return strings.clone(string(r), context.temp_allocator)
}

// The absolute path of a file the AI may change: inside the project, also after following links,
// and not in .git (its hooks and config run programs).
ai_target :: proc(path: string) -> (abs: string, ok: bool) {
	if path == "" || project_root == "" do return
	root := filepath.clean(project_root, context.temp_allocator) or_else project_root
	abs = filepath.clean(path if path[0] == '/' else pj(root, path), context.temp_allocator) or_else ""
	if !os.exists(abs) && path[0] != '/' {
		// with a subfolder of a repository open, some answer with paths from the repository's root
		for up := filepath.dir(root); len(up) > 1; up = filepath.dir(up) {
			p := filepath.clean(pj(up, path), context.temp_allocator) or_else ""
			if is_under(p, root) && (os.exists(p) || (!os.exists(filepath.dir(abs)) && os.exists(filepath.dir(p)))) {
				abs = p
				break
			}
		}
	}
	if abs == root || !is_under(abs, root) do return
	near := abs // the part that exists
	for !os.exists(near) && real_path(near) == "" {
		if fi, err := os.lstat(near, context.temp_allocator); err == nil && fi.type == .Symlink do return // dangling link: writing would follow it
		near = filepath.dir(near)
	}
	real, real_root := real_path(near), real_path(root)
	if real == "" || real_root == "" || !is_under(real, real_root) do return
	for p in ([2]string{abs[len(root):], real[len(real_root):]}) {
		for part in strings.split(p, "/", context.temp_allocator) do if strings.equal_fold(part, ".git") do return
	}
	return abs, true
}

// Where the lines occur (trailing blanks don't matter) and how often.
@(private = "file")
find_lines :: proc(b: ^Buffer, want: []string) -> (at, count: int) {
	outer: for i in 0 ..= len(b.lines) - len(want) {
		for w, k in want do if strings.trim_right(line_str(b, i + k), " \t") != strings.trim_right(w, " \t\r") do continue outer
		if count == 0 do at = i
		count += 1
	}
	return
}

// Makes one change; returns why not, or "".
@(private = "file")
ai_edit :: proc(e: AI_Edit) -> (abs, problem: string) {
	ok: bool
	abs, ok = ai_target(e.path)
	if !ok do return "", "プロジェクトの外か .git の中なので変更しません"
	create := strings.trim_space(strings.join(e.old, "", context.temp_allocator)) == ""
	b := find_buffer(abs)
	if b == nil {
		if os.is_dir(abs) do return "", "フォルダです"
		if !os.exists(abs) {
			if !create do return "", "ファイルがありません"
			os.make_directory_all(filepath.dir(abs))
			if os.write_entire_file(abs, []u8{}) != nil do return "", "ファイルを作れませんでした"
		}
		if b = open_file(abs); b == nil do return "", "開けません"
	}
	text := strings.join(e.new, "\n", context.temp_allocator)
	a, z: Pos
	if create {
		if len(b.lines) > 1 || len(b.lines[0]) > 0 do return "", "すでに中身があります"
		text = strings.concatenate({text, "\n"}, context.temp_allocator)
	} else {
		at, n := find_lines(b, e.old)
		if n == 0 do return "", "元のコードが見つかりません"
		if n > 1 do return "", fmt.tprintf("元のコードが %d か所にあり、決められません", n)
		last := at + len(e.old) - 1
		a, z = Pos{at, 0}, Pos{last, len(b.lines[last])}
		if len(e.new) == 0 { // the lines go away with their line break
			if last + 1 < len(b.lines) do z = {last + 1, 0}
			else if at > 0 do a = {at - 1, len(b.lines[at - 1])}
		}
	}
	// all changes of one answer to a file are one undo step
	group := -1
	for u in ai_undo do if u.path == abs do group = u.group
	if group < 0 {
		b.next_group += 1
		group = b.next_group
		append(&ai_undo, type_of(ai_undo[0]){strings.clone(abs), group})
	}
	b.group, b.in_multi = group, true
	end := replace(b, a, z, text)
	b.in_multi, b.last_edit_ms = false, 0
	b.cur, b.anchor = shift_pos(b.cur, a, z, end), shift_pos(b.anchor, a, z, end)
	for &c in b.extra do c = {shift_pos(c[0], a, z, end), shift_pos(c[1], a, z, end)}
	return abs, ""
}

// Makes the changes of a finished answer. "" = there were none, else what happened (also told to the AI next time).
ai_apply :: proc(answer: string) -> string {
	edits := ai_parse_edits(answer)
	if len(edits) == 0 do return ""
	for u in ai_undo do delete(u.path)
	clear(&ai_undo)
	keep, panel := cur_buf(), app.panel_on
	app.panel_on = false // don't expand the tree for every file
	done := 0
	sb := strings.builder_make(context.temp_allocator)
	for e in edits {
		if _, problem := ai_edit(e); problem != "" do fmt.sbprintf(&sb, "\n✗ %s: %s", e.path, problem)
		else do done += 1
	}
	app.panel_on = panel
	if keep != nil do for b, i in app.bufs do if b == keep do app.active = i // whoever is typing keeps their file
	refresh_tree()
	if done == 0 do return strings.trim_left_space(strings.to_string(sb))
	names := make([dynamic]string, context.temp_allocator)
	for u in ai_undo do append(&names, rel_path(u.path))
	return fmt.tprintf("✓ %d か所を変更しました (未保存): %s%s", done, strings.join(names[:], ", ", context.temp_allocator), strings.to_string(sb))
}

// Takes back everything the last answer changed, except files edited since.
ai_undo_edits :: proc() {
	n, skipped := 0, 0
	for u in ai_undo {
		if b := find_buffer(u.path); b != nil && b.group == u.group {
			undo(b)
			n += 1
		} else do skipped += 1
		delete(u.path)
	}
	clear(&ai_undo)
	switch {
	case n == 0 && skipped == 0: toast("元に戻す AI の変更はありません")
	case skipped > 0: toast(fmt.tprintf("%d ファイルを元に戻しました。%d ファイルはその後に編集されたか閉じられたので、そのままです", n, skipped))
	case: toast(fmt.tprintf("AI の変更を元に戻しました (%d ファイル)", n))
	}
}

ai_edit_reset :: proc() {ai_undo = nil} // tests
