package main

// Side-by-side diff of one file between two versions, with staging of single changes.
// A version is "" (the file on disk), ":0" (git's index), "HEAD" or a commit.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:math"
import "core:strings"

Diff_Hunk :: struct {
	o, on, n, nn: int, // first line (0-based) and count, old and new
}

Diff_Row :: struct {
	l, r: int, // line of the old / new text, -1: nothing on that side
	hunk: int, // -1: unchanged
	gap:  int, // > 0: this many unchanged lines are left out here
}

Diff :: struct {
	path, old_path:   string, // absolute; old_path differs after a rename
	old_rev, new_rev: string,
	old, new:         ^Buffer,
	hunks:            [dynamic]Diff_Hunk,
	rows:             [dynamic]Diff_Row,
	split:            bool, // two columns (enough room)
	full:             bool, // unchanged parts, too
	whole:            bool, // one side has no such file
	note:             string,
	sel:              [2]Diff_At, // selected text, from where the mouse went down
	sel_old:          bool, // two columns: on the left side
	selecting:        bool,
}

Diff_At :: struct {
	row, col: int,
}

DIFF_CONTEXT :: 4

rev_name :: proc(rev: string) -> string {
	switch rev {
	case "": return "今のファイル"
	case ":0": return "ステージ済み"
	case "HEAD": return "最後のコミット"
	}
	if strings.has_prefix(rev, "/") { // a version of the local history: its name is the time
		at, _ := strconv.parse_i64(filepath.base(rev))
		return fmt.tprintf("%sの保存", ago(at))
	}
	return rev[:min(len(rev), 7)] if !strings.has_suffix(rev, "^") else "その前"
}

diff_open :: proc(path, old_rev, new_rev: string, old_path := "") {
	kind := "差分"
	if new_rev == ":0" do kind = "ステージ済み"
	else if new_rev != "" do kind = new_rev[:min(len(new_rev), 7)]
	v, fresh := view_open(.Diff, fmt.tprintf("%s (%s)", filepath.base(path), kind))
	if !fresh && v.diff.path == path && v.diff.old_rev == old_rev {
		diff_load(&v.diff)
		return
	}
	diff_clear(&v.diff)
	v.diff = {
		path = strings.clone(path), old_path = strings.clone(old_path if old_path != "" else path),
		old_rev = strings.clone(old_rev), new_rev = strings.clone(new_rev), split = true,
	}
	v.scroll, v.scroll_x = 0, 0
	diff_load(&v.diff)
}

// What changed in this file since the last commit.
diff_file :: proc(path: string) {
	if git_branch == "" {
		toast("git リポジトリではありません")
		return
	}
	diff_open(git_abs(path), "HEAD", "")
}

diff_clear :: proc(d: ^Diff) {
	code_free(d.old)
	code_free(d.new)
	for s in ([?]string{d.path, d.old_path, d.old_rev, d.new_rev, d.note}) do delete(s)
	delete(d.hunks)
	delete(d.rows)
	d^ = {}
}

// The path as git knows it: git_root has its links followed.
git_abs :: proc(path: string) -> string {
	if is_under(path, git_root) do return path
	r := real_path(path)
	return r if r != "" else path
}

git_rel :: proc(path: string) -> string {
	return strings.trim_prefix(strings.trim_prefix(git_abs(path), git_root), "/")
}

// Output of a git command as it is (git_run gives only the last line).
git_out :: proc(args: ..string) -> (out: string, ok: bool) {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "git", "-C", git_root)
	append(&cmd, ..args)
	st, o, _, err := os.process_exec({command = cmd[:]}, context.temp_allocator)
	return string(o), err == nil && st.exit_code == 0
}

@(private = "file")
diff_side :: proc(rev, path: string) -> (text: string, ok: bool) {
	if rev == "" {
		data, err := os.read_entire_file(path, context.temp_allocator)
		return string(data), err == nil
	}
	if strings.has_prefix(rev, "/") {
		data, err := os.read_entire_file(rev, context.temp_allocator)
		return string(data), err == nil
	}
	return git_out("show", "--no-textconv", fmt.tprintf("%s:%s", rev, git_rel(path)))
}

// git's own diff: the same text shows the changes and stages one of them.
@(private = "file")
diff_patch :: proc(d: ^Diff) -> (string, bool) {
	if strings.has_prefix(d.old_rev, "/") { // two files, no repository needed; git ends with 1 when they differ
		st, out, _, err := os.process_exec({command = {"git", "diff", "--no-index", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", "--", d.old_rev, d.path}}, context.temp_allocator)
		return string(out), err == nil && st.exit_code <= 1
	}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "-c", "core.quotePath=false", "--literal-pathspecs", "diff", "-U0", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/")
	switch {
	case d.new_rev == "" && d.old_rev == ":0": append(&args, "--", git_rel(d.path))
	case d.new_rev == "": append(&args, d.old_rev, "--", git_rel(d.path))
	case d.new_rev == ":0" && d.old_path == d.path: append(&args, "--cached", d.old_rev, "--", git_rel(d.path))
	case: append(&args, fmt.tprintf("%s:%s", d.old_rev, git_rel(d.old_path)), fmt.tprintf("%s:%s", d.new_rev, git_rel(d.path)))
	}
	return git_out(..args[:])
}

// "@@ -12,3 +12 @@": without a count it is 1; a count of 0 names the line before.
parse_hunks :: proc(patch: string, out: ^[dynamic]Diff_Hunk) {
	part :: proc(s: string) -> (at, n: int) {
		s := s[1:]
		n = 1
		if i := strings.index_byte(s, ','); i >= 0 {
			n, _ = strconv.parse_int(s[i + 1:])
			s = s[:i]
		}
		at, _ = strconv.parse_int(s)
		return at if n == 0 else at - 1, n
	}
	for l in strings.split_lines(patch, context.temp_allocator) do if strings.has_prefix(l, "@@ -") {
		f := strings.fields(l, context.temp_allocator)
		if len(f) < 3 || f[2][0] != '+' do continue
		h: Diff_Hunk
		h.o, h.on = part(f[1])
		h.n, h.nn = part(f[2])
		append(out, h)
	}
}

diff_load :: proc(d: ^Diff) {
	old, had := diff_side(d.old_rev, d.old_path)
	new, has := diff_side(d.new_rev, d.path)
	code_free(d.old)
	code_free(d.new)
	delete(d.note)
	d.old, d.new, d.note, d.whole = nil, nil, "", had != has
	clear(&d.hunks)
	clear(&d.rows)
	binary :: proc(s: string) -> bool {return strings.index_byte(s[:min(len(s), 8000)], 0) >= 0}
	switch {
	case !had && !has: d.note = strings.clone("どちらの版にもファイルがありません")
	case binary(old) || binary(new): d.note = strings.clone("バイナリファイルが変わっています")
	case had && has:
		patch, ok := diff_patch(d)
		if ok do parse_hunks(patch, &d.hunks)
		if len(d.hunks) == 0 do d.note = strings.clone("違いはありません" if ok else "差分を読み込めません")
	}
	if d.note != "" do return
	lang := language_for(d.path)
	d.old, d.new = code_buffer(old, lang), code_buffer(new, lang)
	if !had || !has do append(&d.hunks, Diff_Hunk{0, len(d.old.lines) if had else 0, 0, len(d.new.lines) if has else 0})
	for h in d.hunks do if h.o + h.on > len(d.old.lines) || h.n + h.nn > len(d.new.lines) { // the file changed in between
		clear(&d.hunks)
		d.note = strings.clone("ファイルが変わっている途中です。もう一度開いてください")
		return
	}
	diff_rows(d)
}

// Pairs up the lines of both sides.
diff_rows :: proc(d: ^Diff) {
	d.sel, d.selecting = {}, false
	clear(&d.rows)
	if d.old == nil do return
	same :: proc(d: ^Diff, l, r: ^int, n: int, first, last: bool) {
		head, tail := 0 if first else DIFF_CONTEXT, 0 if last else DIFF_CONTEXT
		for i := 0; i < n; i += 1 {
			if hidden := n - head - tail; !d.full && i == head && hidden > 1 {
				append(&d.rows, Diff_Row{l^, r^, -1, hidden})
				l^ += hidden
				r^ += hidden
				i += hidden
				if i >= n do break
			}
			append(&d.rows, Diff_Row{l^, r^, -1, 0})
			l^ += 1
			r^ += 1
		}
	}
	l, r := 0, 0
	for h, k in d.hunks {
		same(d, &l, &r, min(h.o - l, h.n - r), k == 0, false)
		l, r = h.o, h.n
		if d.split {
			for i in 0 ..< max(h.on, h.nn) do append(&d.rows, Diff_Row{h.o + i if i < h.on else -1, h.n + i if i < h.nn else -1, k, 0})
		} else {
			for i in 0 ..< h.on do append(&d.rows, Diff_Row{h.o + i, -1, k, 0})
			for i in 0 ..< h.nn do append(&d.rows, Diff_Row{-1, h.n + i, k, 0})
		}
		l += h.on
		r += h.nn
	}
	same(d, &l, &r, min(len(d.old.lines) - l, len(d.new.lines) - r), len(d.hunks) == 0, true)
}

// The part of a changed line that differs from its partner.
diff_words :: proc(a, b: string) -> (from, a_to, b_to: int) {
	n := min(len(a), len(b))
	for from < n && a[from] == b[from] do from += 1
	t := 0
	for t < n - from && a[len(a) - 1 - t] == b[len(b) - 1 - t] do t += 1
	// whole characters
	for from > 0 && ((from < len(a) && a[from] & 0xC0 == 0x80) || (from < len(b) && b[from] & 0xC0 == 0x80)) do from -= 1
	for t > 0 && a[len(a) - t] & 0xC0 == 0x80 do t -= 1
	return from, len(a) - t, len(b) - t
}

diff_jump :: proc(v: ^Tab_View, dir: int) {
	d := &v.diff
	top := int(v.scroll / app.line_h + 0.5) + 3
	best := -1
	for row, i in d.rows do if row.hunk >= 0 && (i == 0 || d.rows[i - 1].hunk != row.hunk) {
		if dir > 0 && i > top {
			best = i
			break
		}
		if dir < 0 && i < top do best = i
	}
	if best >= 0 do v.scroll = max(f32(best - 3), 0) * app.line_h
}

// Changes can go to / leave the index one by one when the index is on one side.
@(private = "file")
diff_stageable :: proc(d: ^Diff) -> bool {
	return d.note == "" && !d.whole && len(d.hunks) > 0 && ((d.old_rev == ":0" && d.new_rev == "") || d.new_rev == ":0") && d.old_path == d.path
}

// One change of `git diff -U0` output as a patch of its own.
hunk_patch :: proc(patch: string, k: int) -> string {
	n, from, to := -1, -1, len(patch)
	head := -1
	for i := 0; i < len(patch); {
		e := strings.index_byte(patch[i:], '\n')
		next := i + e + 1 if e >= 0 else len(patch)
		if strings.has_prefix(patch[i:], "@@ -") {
			n += 1
			if head < 0 do head = i
			if n == k do from = i
			if n == k + 1 {
				to = i
				break
			}
		}
		i = next
	}
	if from < 0 do return ""
	return strings.concatenate({patch[:head], patch[from:to]}, context.temp_allocator)
}

diff_stage_hunk :: proc() {
	v := cur_view()
	if v == nil || v.kind != .Diff || git_busy do return
	d := &v.diff
	patch, ok := diff_patch(d)
	now := make([dynamic]Diff_Hunk, context.temp_allocator)
	parse_hunks(patch, &now)
	if !ok || len(now) != len(d.hunks) || ui_arg >= len(now) || now[ui_arg] != d.hunks[ui_arg] {
		toast("ファイルが変わったので読み直しました")
		diff_load(d)
		return
	}
	file := pj(state_dir(), "hunk.patch")
	defer os.remove(file)
	if os.write_entire_file(file, transmute([]u8)hunk_patch(patch, ui_arg)) != nil do return
	msg: string
	if d.new_rev == ":0" do ok, msg = git_run("-C", git_root, "apply", "--cached", "--unidiff-zero", "--whitespace=nowarn", "-R", file)
	else do ok, msg = git_run("-C", git_root, "apply", "--cached", "--unidiff-zero", "--whitespace=nowarn", file)
	if !ok do toast(msg)
	git_status_refresh()
}

// Bytes a..z of this row are selected.
@(private = "file")
diff_selected :: proc(d: ^Diff, row: int, old: bool, n: int) -> (a, z: int, on: bool) {
	lo, hi := d.sel[0], d.sel[1]
	if hi.row < lo.row || (hi.row == lo.row && hi.col < lo.col) do lo, hi = hi, lo
	if lo == hi || row < lo.row || row > hi.row || (d.split && old != d.sel_old) do return
	return min(lo.col, n) if row == lo.row else 0, min(hi.col, n) if row == hi.row else n, true
}

// The text of a row: of the chosen side with two columns, else what is shown.
@(private = "file")
diff_row_text :: proc(d: ^Diff, i: int) -> (b: ^Buffer, l: int) {
	row := d.rows[i]
	old := d.sel_old if d.split else row.r < 0
	return d.old if old else d.new, row.l if old else row.r
}

@(private = "file")
diff_num_w :: proc(d: ^Diff) -> f32 {return f32(len(fmt.tprint(max(len(d.old.lines), len(d.new.lines)))) + 2) * app.cell_w}

@(private = "file")
diff_at :: proc(v: ^Tab_View, x, y: f32) -> Diff_At {
	d, r := &v.diff, app.editor
	i := clamp(int(math.floor((y - r.y + v.scroll) / app.line_h)), 0, len(d.rows) - 1)
	b, l := diff_row_text(d, i)
	if l < 0 || d.rows[i].gap > 0 do return {i, 0}
	left := r.x + (r.w / 2 if d.split && !d.sel_old else 0) + diff_num_w(d) + 6 * app.S - v.scroll_x
	return {i, col_at_x(b, l, x - left)}
}

diff_mouse :: proc(v: ^Tab_View, ev: Ev, x, y: f32) {
	d := &v.diff
	if len(d.rows) == 0 do return
	#partial switch ev.kind {
	case .Down:
		d.sel_old = d.split && x < app.editor.x + app.editor.w / 2
		at := diff_at(v, x, y)
		d.sel, d.selecting = {at, at}, true
		if ev.clicks < 2 do return
		b, l := diff_row_text(d, at.row)
		if l < 0 do return
		a, z := word_at(b, {l, at.col})
		d.sel, d.selecting = {{at.row, a.col}, {at.row, z.col}}, false
		if ev.clicks > 2 do d.sel = {{at.row, 0}, {at.row, len(b.lines[l])}}
	case .Motion: if d.selecting do d.sel[1] = diff_at(v, x, y)
	case .Up: d.selecting = false
	}
}

// The selected lines; unchanged ones that are folded away are copied, too.
diff_copy_text :: proc(d: ^Diff) -> string {
	lo, hi := d.sel[0], d.sel[1]
	if hi.row < lo.row || (hi.row == lo.row && hi.col < lo.col) do lo, hi = hi, lo
	if lo == hi || hi.row >= len(d.rows) do return ""
	parts := make([dynamic]string, context.temp_allocator)
	for i in lo.row ..= hi.row {
		b, l := diff_row_text(d, i)
		if l < 0 do continue // nothing on this side
		if gap := d.rows[i].gap; gap > 0 {
			for k in l ..< l + gap do append(&parts, line_str(b, k))
			continue
		}
		s := line_str(b, l)
		a, z := min(lo.col, len(s)) if i == lo.row else 0, min(hi.col, len(s)) if i == hi.row else len(s)
		append(&parts, s[a:z])
	}
	return strings.join(parts[:], "\n", context.temp_allocator)
}

draw_diff :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	d := &v.diff
	if d.note != "" || len(d.rows) == 0 {
		v.height = 0
		text(r.x + 24 * S, r.y + 40 * S, d.note, app.ui, col("text.muted"))
		return
	}
	if split := r.w > 620 * S && len(d.old.lines) * len(d.new.lines) > 1; split != d.split {
		d.split = split
		diff_rows(d)
	}
	lh := app.line_h
	v.height = f32(len(d.rows)) * lh + 40 * S
	num_w := diff_num_w(d)
	add, del := with_alpha(col("created"), 38), with_alpha(col("deleted"), 38)
	add2, del2 := with_alpha(col("created"), 80), with_alpha(col("deleted"), 80)
	stage := diff_stageable(d)
	half := r.w / 2
	first := int(v.scroll / lh)
	for i in first ..< min(first + int(r.h / lh) + 2, len(d.rows)) {
		row := d.rows[i]
		y := r.y + f32(i) * lh - v.scroll
		by := baseline({0, y, 0, lh}, app.fs, false)
		set_clip(r)
		if row.gap > 0 {
			g := Rect{r.x, y, r.w, lh}
			fill(g, col("element.hover"))
			text(r.x + num_w + 8 * S, baseline(g, app.ui - i32(S)), fmt.tprintf("⋯ 同じ %d 行 (クリックで表示)", row.gap), app.ui - i32(S), col("text.muted"))
			click_area(g, r, proc() {d := &cur_view().diff; d.full = true; diff_rows(d)})
			continue
		}
		// the partner line, for the words that changed
		pl, pr := row.l, row.r
		if row.hunk >= 0 && !d.split {
			h := d.hunks[row.hunk]
			if row.l >= 0 do pr = h.n + row.l - h.o if row.l - h.o < h.nn else -1
			else do pl = h.o + row.r - h.n if row.r - h.n < h.on else -1
		}
		from, l_to, r_to := 0, 0, 0
		if row.hunk >= 0 && pl >= 0 && pr >= 0 do from, l_to, r_to = diff_words(line_str(d.old, pl), line_str(d.new, pr))
		side :: proc(d: ^Diff, row: int, old: bool, b: ^Buffer, l: int, area: Rect, num_w, scroll_x, by: f32, bg, strong: Color, changed: bool, from, to: int) {
			S := app.S
			set_clip(area)
			if changed do fill(area, bg)
			num := fmt.tprint(l + 1)
			text(area.x + num_w - app.cell_w - f32(text_width(num, app.fs, false)), by, num, app.fs, col("editor.line_number"), false)
			code := Rect{area.x + num_w, area.y, area.w - num_w, area.h}
			set_clip({max(code.x, app.editor.x), max(code.y, app.editor.y), code.w, min(code.y + code.h, app.editor.y + app.editor.h) - max(code.y, app.editor.y)})
			x := code.x + 6 * S - scroll_x
			if changed && to > from {
				s := line_str(b, l)
				x0, x1 := code_x(b, s, from), code_x(b, s, to)
				fill({x + x0, area.y, x1 - x0, area.h}, strong)
			}
			if a, z, on := diff_selected(d, row, old, len(b.lines[l])); on {
				s := line_str(b, l)
				x0 := code_x(b, s, a)
				fill({x + x0, area.y, max(code_x(b, s, z) - x0, app.cell_w / 2), area.h}, col("selection"))
			}
			draw_code_line(b, l, x, by)
		}
		clipped :: proc(a, r: Rect) -> Rect { // rows at the edges are cut
			y0, y1 := max(a.y, r.y), min(a.y + a.h, r.y + r.h)
			return {a.x, y0, a.w, max(y1 - y0, 0)}
		}
		changed := row.hunk >= 0
		if d.split {
			la, ra := clipped({r.x, y, half, lh}, r), clipped({r.x + half, y, half, lh}, r)
			if row.l >= 0 do side(d, i, true, d.old, row.l, la, num_w, v.scroll_x, by, del, del2, changed, from, l_to)
			else do fill(la, col("element.hover"))
			if row.r >= 0 do side(d, i, false, d.new, row.r, ra, num_w, v.scroll_x, by, add, add2, changed, from, r_to)
			else {
				set_clip(r)
				fill(ra, col("element.hover"))
			}
			set_clip(r)
			fill({r.x + half, la.y, max(S, 1), la.h}, col("border"))
		} else {
			a := clipped({r.x, y, r.w, lh}, r)
			if row.r < 0 do side(d, i, true, d.old, row.l, a, num_w, v.scroll_x, by, del, del2, changed, from, l_to)
			else do side(d, i, false, d.new, row.r, a, num_w, v.scroll_x, by, add, add2, changed, from, r_to)
		}
		if stage && changed && (i == 0 || d.rows[i - 1].hunk != row.hunk) {
			set_clip(r)
			small := app.ui - 2 * i32(S)
			label := "− 外す" if d.new_rev == ":0" else "＋ ステージ"
			w := f32(text_width(label, small, true)) + 14 * S
			br := Rect{r.x + r.w - w - 18 * S, y + 1, w, lh - 2}
			rrect(br, 5 * S, col("elevated_surface.background"))
			rrect(br, 5 * S, col("text.accent") if contains(br, app.mx, app.my) else col("border"), max(S, 1))
			text(br.x + 7 * S, baseline(br, small), label, small, col("text"))
			click_area(br, r, diff_stage_hunk, row.hunk)
		}
	}
}
