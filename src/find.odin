package main

// Find & replace. One matcher (line_matches) serves the find bar, the highlights, replace
// and the project-wide replace, so they always agree on what a match is.

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:text/regex"
import re_vm "core:text/regex/virtual_machine"
import "core:unicode"
import "core:unicode/utf8"

Find_Opt :: struct {
	match_case, whole_word, regex: bool,
}
find_opt: Find_Opt

Match :: struct {
	a, z:   int, // byte range in the line
	groups: [10]string, // regex captures ($0 = everything), slices of the line
}

@(private = "file")
re_cache: struct {
	set, ok, match_case: bool,
	pat:                 string,
	re:                  regex.Regular_Expression,
}

find_regex :: proc(pat: string) -> (re: regex.Regular_Expression, ok: bool) {
	if !re_cache.set || re_cache.pat != pat || re_cache.match_case != find_opt.match_case {
		context.allocator = runtime.heap_allocator() // like the glyph cache: outlives a test's allocator
		if re_cache.ok do regex.destroy(re_cache.re)
		delete(re_cache.pat)
		flags := regex.Flags{.Unicode}
		if !find_opt.match_case do flags += {.Case_Insensitive}
		new_re, err := regex.create(pat, flags)
		re_cache = {true, err == nil, find_opt.match_case, strings.clone(pat), new_re}
	}
	return re_cache.re, re_cache.ok
}

// Bytes of s that pat covers when s starts with it (case folded per rune, so offsets stay those of s).
@(private = "file")
literal_prefix :: proc(s, pat: string) -> (n: int, ok: bool) {
	for p in pat {
		if n >= len(s) do return 0, false
		r, w := rune(s[n]), 1
		if r >= 0x80 do r, w = utf8.decode_rune_in_string(s[n:])
		if r != p && (find_opt.match_case || unicode.to_lower(r) != unicode.to_lower(p)) do return 0, false
		n += w
	}
	return n, true
}

// Non-overlapping, non-empty matches of pat in one line, left to right (temp memory).
line_matches :: proc(s, pat: string) -> []Match {
	out := make([dynamic]Match, context.temp_allocator)
	if pat == "" do return nil
	whole :: proc(s: string, a, z: int) -> bool {
		return !find_opt.whole_word || ((a == 0 || !is_word_byte(s[a - 1])) && (z >= len(s) || !is_word_byte(s[z])))
	}
	if !find_opt.regex {
		low :: proc(c: u8) -> u8 {return c | 0x20 if c >= 'A' && c <= 'Z' else c}
		first := low(pat[0])
		for i := 0; i < len(s); {
			if first < 0x80 && s[i] < 0x80 && low(s[i]) != first { // most bytes stop here
				i += 1
				continue
			}
			n, ok := literal_prefix(s[i:], pat)
			if ok && whole(s, i, i + n) {
				append(&out, Match{a = i, z = i + n})
				i += n
			} else {
				i += 1
			}
		}
		return out[:]
	}
	re, ok := find_regex(pat)
	if !ok do return nil
	for from := 0; from <= len(s); {
		sv: [20]int
		{
			// the VM allocates per step: give it back after every match
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			context.allocator = context.temp_allocator
			m := re_vm.create(re.program, s)
			m.class_data = re.class_data
			m.string_pointer = from // not a sub-slice: ^ and \b must see the real line
			if from > 0 do m.last_rune, _ = utf8.decode_last_rune_in_string(s[:from])
			saved, hit := re_vm.run(&m, true)
			if !hit || saved == nil do break
			copy(sv[:], saved[:])
		}
		a, z := sv[0], sv[1]
		if a < 0 || z < a do break
		if z > a && whole(s, a, z) {
			mt := Match{a = a, z = z}
			for &g, i in mt.groups do if sv[2 * i] >= 0 && sv[2 * i + 1] >= 0 do g = s[sv[2 * i]:sv[2 * i + 1]]
			append(&out, mt)
		}
		_, w := utf8.decode_rune_in_string(s[z:])
		from = z if z > a else z + max(w, 1)
	}
	return out[:]
}

// "$1" in the replacement is a capture and "$$" a dollar sign, in regex mode only.
expand_replacement :: proc(with: string, m: Match) -> string {
	if !find_opt.regex || strings.index_byte(with, '$') < 0 do return with
	sb := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(with); i += 1 {
		if with[i] == '$' && i + 1 < len(with) {
			c := with[i + 1]
			if c >= '0' && c <= '9' {
				strings.write_string(&sb, m.groups[c - '0'])
				i += 1
				continue
			}
			if c == '$' do i += 1
		}
		strings.write_byte(&sb, with[i])
	}
	return strings.to_string(sb)
}

@(private = "file")
find_cache: struct {
	b:       ^Buffer,
	version: int,
	opt:     Find_Opt,
	pat:     string,
	list:    [dynamic][2]Pos,
}

// Every match in the buffer; rescanned only when the text, pattern or options changed.
find_all :: proc(b: ^Buffer, pat: string) -> [][2]Pos {
	c := &find_cache
	if c.b == b && c.version == b.version && c.opt == find_opt && c.pat == pat do return c.list[:]
	context.allocator = runtime.heap_allocator()
	delete(c.pat)
	c.b, c.version, c.opt, c.pat = b, b.version, find_opt, strings.clone(pat)
	if c.list == nil do c.list = make([dynamic][2]Pos)
	clear(&c.list)
	for l in 0 ..< len(b.lines) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		for m in line_matches(line_str(b, l), pat) do append(&c.list, [2]Pos{{l, m.a}, {l, m.z}})
	}
	return c.list[:]
}

@(private = "file")
find_last: [dynamic]u8 // what F3 repeats once the bar is closed (app.input is shared by every bar)

find_next :: proc(b: ^Buffer, back: bool, quiet := false) {
	if app.mode == .Find || app.mode == .Replace {
		if find_last == nil do find_last = make([dynamic]u8, runtime.heap_allocator())
		clear(&find_last)
		append(&find_last, ..app.input[:])
	}
	if len(find_last) == 0 do return
	list := find_all(b, string(find_last[:]))
	if len(list) == 0 {
		if !quiet do toast("見つかりません")
		return
	}
	a, z := order(b.anchor, b.cur)
	hit := list[len(list) - 1] if back else list[0] // wraps around
	if back {
		#reverse for m in list do if !lt(a, m[1]) {
			hit = m
			break
		}
	} else {
		for m in list do if !lt(m[0], z) {
			hit = m
			break
		}
	}
	b.anchor, b.cur = hit[0], hit[1]
	ensure_visible(b)
}

replace_one :: proc(b: ^Buffer) {
	a, z := order(b.anchor, b.cur)
	if a.line == z.line do for m in line_matches(line_str(b, a.line), string(app.input[:])) do if m.a == a.col && m.z == z.col {
		go(b, replace(b, a, z, expand_replacement(string(app.input2[:]), m)), false)
		break
	}
	find_next(b, false)
}

// Bottom-up so earlier matches keep their positions; one undo step.
replace_matches :: proc(b: ^Buffer, pat, with: string) -> int {
	n := 0
	for l := len(b.lines) - 1; l >= 0; l -= 1 {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		s := strings.clone(line_str(b, l), context.temp_allocator) // captures must survive the edits
		#reverse for m in line_matches(s, pat) {
			replace(b, {l, m.a}, {l, m.z}, expand_replacement(with, m), merge = n > 0)
			n += 1
		}
	}
	clear(&b.extra)
	b.cur = clamp_pos(b, b.cur)
	b.anchor = b.cur
	return n
}

replace_all :: proc(b: ^Buffer) {
	toast(fmt.tprintf("%d 件置換しました", replace_matches(b, string(app.input[:]), string(app.input2[:]))))
}

// ---------------------------------------------------------------------------
// Whole project

// ripgrep arguments that mean the same as find_opt.
rg_flags :: proc() -> []string {
	f := make([dynamic]string, context.temp_allocator)
	append(&f, "--case-sensitive" if find_opt.match_case else "--ignore-case")
	if find_opt.whole_word do append(&f, "--word-regexp")
	if !find_opt.regex do append(&f, "--fixed-strings")
	return f[:]
}

@(private = "file")
project_pat: string

// Ctrl+Enter in the project search: ask for the new text, then replace every match.
project_replace_prompt :: proc(pat: string) {
	if len(pat) < 2 || project_root == "" do return
	delete(project_pat)
	project_pat = strings.clone(pat)
	prompt_open("置換後の文字列 (Enter で全ファイルを置換 / Esc で中止)", 0xf044, "", proc(q: string) {
		project_replace(project_pat, q)
	})
}

MAX_REPLACE_FILES :: 100

// Like a rename: the files open as tabs with undoable edits, nothing is written behind the user's back.
project_replace :: proc(pat, with: string) {
	rg := find_in_path("rg")
	if rg == "" {
		toast("プロジェクト内の置換には ripgrep (rg) が必要です")
		return
	}
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, rg, "--files-with-matches")
	append(&cmd, ..rg_flags())
	append(&cmd, "--", pat, project_root)
	_, out, _, err := os.process_exec({command = cmd[:]}, context.temp_allocator)
	if err != nil {
		toast("ripgrep を実行できませんでした")
		return
	}
	files := make([dynamic]string, context.temp_allocator)
	for f in strings.split_lines(string(out), context.temp_allocator) do if f != "" && find_buffer(f) == nil do append(&files, f)
	// open files are matched as they are now, unsaved edits included
	for b in all_bufs() do if is_under(b.path, project_root) && len(find_all(b, pat)) > 0 do append(&files, b.path)
	// shortcut: every file becomes a tab, so there is a cap; write to disk directly if bigger replaces are needed
	if len(files) > MAX_REPLACE_FILES {
		toast(fmt.tprintf("%d ファイルに一致します。一度に置換できるのは %d ファイルまでです", len(files), MAX_REPLACE_FILES))
		return
	}
	keep, panel := cur_tab(), app.panel_on
	app.panel_on = false // don't expand the tree for every file
	total, changed := 0, 0
	for f in files {
		b := find_buffer(f)
		opened := b == nil
		if opened do b = open_file(f)
		if b == nil do continue
		n := replace_matches(b, pat, with)
		total += n
		if n > 0 do changed += 1
		else if opened do close_tab(app.active) // ripgrep and our matcher disagreed: leave it alone
	}
	app.panel_on = panel
	for b, i in app.bufs do if b == keep do app.active = i
	toast(fmt.tprintf("%d ファイルで %d 件置換しました (未保存。Ctrl+Alt+S ですべて保存)", changed, total))
}

// ---------------------------------------------------------------------------
// The Aa / ab / .* buttons in the find bar and the project search

finding :: proc() -> bool {
	return app.mode == .Find || app.mode == .Replace || (app.mode == .Picker && app.pick_kind == .Search)
}

// Alt+C / Alt+W / Alt+R while searching; true if handled.
find_toggle_key :: proc(ev: Ev) -> bool {
	if !finding() || ev.mods != {.Alt} do return false
	switch ev.key {
	case 'c': find_opt.match_case = !find_opt.match_case
	case 'w': find_opt.whole_word = !find_opt.whole_word
	case 'r': find_opt.regex = !find_opt.regex
	case: return false
	}
	input_changed(cur_buf())
	return true
}

// Drawn right-aligned at x; returns the left edge.
draw_find_toggles :: proc(x: f32, row: Rect) -> f32 {
	S := app.S
	sz := app.ui - i32(S)
	x := x
	toggle :: proc(x: f32, row: Rect, label: string, on: bool, sz: i32, run: proc()) -> f32 {
		S := app.S
		w := 26 * S
		br := Rect{x - w, row.y + 6 * S, w, row.h - 12 * S}
		if on do rrect(br, 4 * S, col("element.selected"))
		else if contains(br, app.mx, app.my) do rrect(br, 4 * S, col("element.hover"))
		text(br.x + (w - f32(text_width(label, sz, true))) / 2, baseline(row, sz), label, sz, col("text.accent") if on else col("text.muted"))
		append(&status_buttons, Ui_Button{br, run, 0})
		return br.x - 2 * S
	}
	x = toggle(x, row, ".*", find_opt.regex, sz, proc() {find_toggle_key({key = 'r', mods = {.Alt}})})
	x = toggle(x, row, "ab", find_opt.whole_word, sz, proc() {find_toggle_key({key = 'w', mods = {.Alt}})})
	x = toggle(x, row, "Aa", find_opt.match_case, sz, proc() {find_toggle_key({key = 'c', mods = {.Alt}})})
	return x
}

// "3/12" for the find bar.
find_count_label :: proc(b: ^Buffer, pat: string) -> string {
	if b == nil || pat == "" do return ""
	if find_opt.regex {
		if _, ok := find_regex(pat); !ok do return "正規表現エラー"
	}
	list := find_all(b, pat)
	a, _ := order(b.anchor, b.cur)
	for m, i in list do if m[0] == a do return fmt.tprintf("%d/%d", i + 1, len(list))
	return fmt.tprintf("%d", len(list))
}
