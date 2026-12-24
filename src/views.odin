package main

// Tabs that are not files being edited: diffs, git history, pictures, Markdown preview, settings.
// Such a tab is a Buffer without text whose `view` is set. cur_buf() and all_bufs() leave it out, so
// saving, language servers, sessions and Copilot never see one.

import "core:fmt"
import "core:image"
import _ "core:image/bmp"
import _ "core:image/jpeg"
import _ "core:image/netpbm"
import _ "core:image/png"
import _ "core:image/qoi"
import _ "core:image/tga"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

View_Kind :: enum {Diff, History, Picture, Markdown, Settings, GitHub}

Tab_View :: struct {
	kind:             View_Kind,
	scroll, scroll_x: f32, // px
	height:           f32, // of everything, set while drawing
	diff:             Diff,
	hist:             History,
	pic:              Picture,
	md:               Markdown,
	gh:               GH_View,
}

VIEW_ICONS := [View_Kind]rune{.Diff = 0xf0ec, .History = 0xf1da, .Picture = 0xf03e, .Markdown = 0xf02d, .Settings = 0xf013, .GitHub = 0xf09b}

cur_tab :: proc() -> ^Buffer {return app.bufs[app.active] if app.active < len(app.bufs) else nil}

cur_view :: proc() -> ^Tab_View {
	b := cur_tab()
	return b.view if b != nil else nil
}

// A new view tab, or the one with this name.
view_open :: proc(kind: View_Kind, title: string) -> (v: ^Tab_View, fresh: bool) {
	app.comp_on, app.hover, app.sig = false, "", ""
	for b, i in app.bufs do if b.view != nil && b.view.kind == kind && b.path == title {
		app.active = i
		return b.view, false
	}
	b := new(Buffer)
	b.path = strings.clone(title)
	append(&b.lines, make([dynamic]u8))
	b.view = new(Tab_View)
	b.view.kind = kind
	at := min(app.active + 1, len(app.bufs))
	inject_at(&app.bufs, at, b)
	app.active = at
	return b.view, true
}

view_free :: proc(b: ^Buffer) {
	v := b.view
	diff_clear(&v.diff)
	hist_clear(&v.hist)
	delete(v.pic.px)
	delete(v.pic.fit)
	delete(v.pic.note)
	md_clear(&v.md)
	gh_view_clear(&v.gh)
	delete(b.lines)
	delete(b.path)
	free(v)
	free(b)
}

all_views :: proc() -> []^Tab_View {
	out := make([dynamic]^Tab_View, context.temp_allocator)
	for b in app.bufs do if b.view != nil do append(&out, b.view)
	for p, i in panes do if i != pane_i do for b in p.bufs do if b.view != nil && !slice.contains(out[:], b.view) do append(&out, b.view)
	return out[:]
}

// Files or git changed: diffs of the working tree and the history are read again.
views_refresh :: proc() {
	for v in all_views() do #partial switch v.kind {
	case .Diff: if v.diff.new_rev == "" || v.diff.new_rev == ":0" do diff_load(&v.diff)
	case .History: hist_load(v)
	}
}

view_wheel :: proc(v: ^Tab_View, ev: Ev) {
	if .Ctrl in ev.mods && v.kind == .Picture {
		picture_zoom(1 if ev.wheel > 0 else -1)
		return
	}
	if .Shift in ev.mods do v.scroll_x = max(v.scroll_x - ev.wheel * 60 * app.S, 0)
	else do v.scroll = max(v.scroll - ev.wheel * 3 * app.line_h, 0) // the end is checked while drawing
}

// Keys a view uses itself; everything else goes on to the commands.
view_key :: proc(v: ^Tab_View, ev: Ev) -> bool {
	if v.kind == .Diff && ev.mods == {.Ctrl} && len(v.diff.rows) > 0 {
		d := &v.diff
		switch ev.key {
		case 'c':
			if t := diff_copy_text(d); t != "" do plat_set_clipboard_text(t)
			return true
		case 'a':
			d.sel = {{0, 0}, {len(d.rows) - 1, max(int)}}
			return true
		}
	}
	if .Ctrl in ev.mods || .Alt in ev.mods do return false
	page := app.editor.h - app.line_h
	switch ev.key {
	case K_UP: v.scroll -= app.line_h
	case K_DOWN: v.scroll += app.line_h
	case K_PAGEUP: v.scroll -= page
	case K_PAGEDOWN, ' ': v.scroll += page
	case K_HOME: v.scroll = 0
	case K_END: v.scroll = v.height
	case K_LEFT: v.scroll_x = max(v.scroll_x - 6 * app.cell_w, 0)
	case K_RIGHT: v.scroll_x += 6 * app.cell_w
	case K_F7:
		if v.kind != .Diff do return false
		diff_jump(v, -1 if .Shift in ev.mods else 1)
	case '+', '=':
		if v.kind != .Picture do return false
		picture_zoom(1)
	case '-':
		if v.kind != .Picture do return false
		picture_zoom(-1)
	case: return false
	}
	v.scroll = max(v.scroll, 0)
	return true
}

draw_view :: proc(v: ^Tab_View) {
	r := app.editor
	fill(r, col("editor.background"))
	set_clip(r)
	v.scroll = clamp(v.scroll, 0, max(v.height - r.h, 0))
	switch v.kind {
	case .Diff: draw_diff(v, r)
	case .History: draw_history(v, r)
	case .Picture: draw_picture(v, r)
	case .Markdown: draw_markdown(v, r)
	case .Settings: draw_settings(v, r)
	case .GitHub: draw_github(v, r)
	}
	set_clip(r)
	if v.height > r.h {
		S := app.S
		th := max(r.h * r.h / v.height, 24 * S)
		rrect({r.x + r.w - 10 * S, r.y + (r.h - th) * v.scroll / (v.height - r.h), 7 * S, th}, 3.5 * S, col("scrollbar.thumb.background"))
	}
	reset_clip()
}

// The strip that holds the breadcrumbs of a file: what a view is about, and its buttons.
draw_view_bar :: proc(v: ^Tab_View) {
	S := app.S
	r := app.crumbs
	small := app.ui - i32(S)
	x := r.x + r.w - 6 * S
	button :: proc(x: ^f32, label: string, run: proc(), icon: rune = 0) {
		x^ -= bar_button(x^, label, run, icon) + 4 * app.S
	}
	title := ""
	switch v.kind {
	case .Diff:
		d := &v.diff
		title = fmt.tprintf("%s   %s → %s", rel_path(d.path), rev_name(d.old_rev), rev_name(d.new_rev))
		button(&x, "次", proc() {diff_jump(cur_view(), 1)}, 0xf078)
		button(&x, "前", proc() {diff_jump(cur_view(), -1)}, 0xf077)
		button(&x, "変更だけ" if d.full else "全体", proc() {d := &cur_view().diff; d.full = !d.full; diff_rows(d)})
		if strings.has_prefix(d.old_rev, "/") do button(&x, "この版に戻す", saves_restore, 0xf0e2)
		if os.exists(d.path) do button(&x, "ファイルを開く", proc() {open_file(cur_view().diff.path)})
	case .History:
		title = "コミットの履歴" if v.hist.path == "" else fmt.tprintf("%s の履歴", rel_path(v.hist.path))
		button(&x, "更新", proc() {hist_load(cur_view())}, 0xf021)
	case .Picture:
		if v.pic.w > 0 {
			title = fmt.tprintf("%s   %d × %d   %d%%", filepath.base(v.pic.path), v.pic.w, v.pic.h, int(picture_scale(&v.pic) * 100 / app.S + 0.5))
			button(&x, "合わせる", proc() {cur_view().pic.zoom = 0})
			button(&x, "等倍", proc() {cur_view().pic.zoom = 1})
			button(&x, "＋", proc() {picture_zoom(1)})
			button(&x, "−", proc() {picture_zoom(-1)})
		}
		button(&x, "ほかのアプリで開く", picture_external)
	case .Markdown:
		title = fmt.tprintf("%s のプレビュー", rel_path(v.md.path))
		button(&x, "編集", proc() {open_file(cur_view().md.path)}, 0xf040)
	case .GitHub:
		title = strings.trim_prefix(github_url(git_remote), "https://github.com/")
		button(&x, "更新", proc() {gh_view_load(cur_view())}, 0xf021)
		button(&x, "新しい Issue", gh_new_issue, 0xf067)
		button(&x, "プルリクエストを作る", gh_pull_request, 0xf126)
	case .Settings:
		title = "設定"
		button(&x, "Zed の設定ファイルを開く", proc() {open_file(pj(zed.config, "settings.json"))})
	}
	set_clip({r.x, r.y, max(x - r.x, 0), r.h})
	text(r.x + 14 * S, baseline(r, small), title, small, col("text.muted"))
	reset_clip()
}

// Right-aligned at x; returns its width.
@(private = "file")
bar_button :: proc(x: f32, label: string, run: proc(), icon: rune = 0) -> f32 {
	S := app.S
	r := app.crumbs
	small := app.ui - i32(S)
	w := f32(text_width(label, small, true)) + 14 * S + (16 * S if icon != 0 else 0)
	br := Rect{x - w, r.y + 3 * S, w, r.h - 6 * S}
	if br.x < r.x do return 0
	if contains(br, app.mx, app.my) do rrect(br, 5 * S, col("element.hover"))
	tx := br.x + 7 * S
	if icon != 0 {
		draw_glyph_c(tx, baseline(br, small), icon, small - 2 * i32(S), col("text.accent"))
		tx += 16 * S
	}
	text(tx, baseline(br, small), label, small, col("text"))
	append(&status_buttons, Ui_Button{br, run, 0})
	return w
}

// A place to click inside a scrolled area; `run` finds `arg` in ui_arg.
click_area :: proc(r, area: Rect, run: proc(), arg := 0) {
	x0, y0 := max(r.x, area.x), max(r.y, area.y)
	x1, y1 := min(r.x + r.w, area.x + area.w), min(r.y + r.h, area.y + area.h)
	if x1 > x0 && y1 > y0 do append(&status_buttons, Ui_Button{{x0, y0, x1 - x0, y1 - y0}, run, arg})
}

// One line of code in the editor's colors, inside the current clip; returns its width.
draw_code_line :: proc(b: ^Buffer, l: int, x, by: f32) -> f32 {
	in_block := block_state(b, l)
	styles := lex_line(b, l, &in_block)
	tabw := f32(b.tab_size) * app.cell_w
	w: f32
	for r, i in line_str(b, l) {
		if r == '\t' {
			w = (math.floor(w / tabw) + 1) * tabw
			continue
		}
		if x + w > f32(cv.clip[2]) do break
		adv := f32(get_glyph(r, app.fs).adv)
		if r != ' ' && x + w + adv >= f32(cv.clip[0]) do glyph(i32(x + w), i32(by), r, app.fs, syntax[styles[i]])
		w += adv
	}
	return w
}

// x of a byte column, with tabs.
code_x :: proc(b: ^Buffer, s: string, col: int) -> f32 {
	tabw := f32(b.tab_size) * app.cell_w
	w: f32
	for r, i in s {
		if i >= col do break
		w = (math.floor(w / tabw) + 1) * tabw if r == '\t' else w + f32(get_glyph(r, app.fs).adv)
	}
	return w
}

// Text to look at, not to edit, with a language for its colors.
code_buffer :: proc(text: string, lang: ^Language) -> ^Buffer {
	b := new(Buffer)
	b.lang = lang
	b.tab_size = lang.tab_size if lang != nil else 4
	t, _ := strings.remove_all(text, "\r", context.temp_allocator)
	set_text(b, t)
	return b
}

code_free :: proc(b: ^Buffer) {
	if b == nil do return
	for l in b.lines do delete(l)
	delete(b.lines)
	delete(b.bstate)
	free(b)
}

// ---------------------------------------------------------------------------
// Pictures

Picture :: struct {
	path:         string,
	w, h:         int,
	px:           []Color,
	zoom:         f32, // 0: fit the window
	fit:          []Color, // scaled down to fit_w x fit_h
	fit_w, fit_h: int,
	note:         string, // why there is nothing to see
}

PICTURE_EXTS := []string{".png", ".jpg", ".jpeg", ".bmp", ".tga", ".qoi", ".ppm", ".pgm", ".pbm", ".gif", ".webp", ".avif", ".ico", ".heic", ".tif", ".tiff"}

is_picture :: proc(path: string) -> bool {
	return slice.contains(PICTURE_EXTS, strings.to_lower(filepath.ext(path), context.temp_allocator))
}

picture_open :: proc(path: string) {
	v, fresh := view_open(.Picture, path)
	if !fresh do return
	p := &v.pic
	p.path = strings.clone(path)
	file := path
	svg := strings.to_lower(filepath.ext(path), context.temp_allocator) == ".svg"
	if svg {
		file = pj(state_dir(), "preview.png")
		if exe := find_app("rsvg-convert"); exe != "" do _, _, _, _ = os.process_exec({command = {exe, "--keep-aspect-ratio", "-w", "1600", "-h", "1600", "-o", file, path}}, context.temp_allocator)
	}
	defer if svg do os.remove(file)
	data, err := os.read_entire_file(file, context.allocator)
	defer delete(data)
	if err != nil {
		p.note = strings.clone("SVG の表示には rsvg-convert (librsvg) が必要です" if svg else "読み込めません")
		return
	}
	img, ierr := image.load_from_bytes(data, {.alpha_add_if_missing})
	if ierr != nil || img == nil {
		p.note = strings.clone("この形式の画像は表示できません")
		return
	}
	defer image.destroy(img)
	bytes := img.pixels[:]
	size := img.depth / 8
	n := img.width * img.height
	if n == 0 || size < 1 || size > 2 || len(bytes) < n * img.channels * size {
		p.note = strings.clone("この形式の画像は表示できません")
		return
	}
	p.w, p.h, p.px = img.width, img.height, make([]Color, n)
	at :: proc(bytes: []u8, i, size: int) -> u8 {
		return bytes[i] if size == 1 else u8((^u16)(&bytes[i * 2])^ >> 8)
	}
	for i in 0 ..< n {
		k := i * img.channels
		switch img.channels {
		case 1, 2:
			g := at(bytes, k, size)
			p.px[i] = {g, g, g, 255 if img.channels == 1 else at(bytes, k + 1, size)}
		case:
			p.px[i] = {at(bytes, k, size), at(bytes, k + 1, size), at(bytes, k + 2, size), 255 if img.channels == 3 else at(bytes, k + 3, size)}
		}
	}
}

picture_external :: proc() {
	if find_in_path("xdg-open") == "" do toast("xdg-open が見つかりません")
	else do spawn_detached({"xdg-open", cur_view().pic.path}, "/")
}

// Screen pixels per picture pixel.
picture_scale :: proc(p: ^Picture) -> f32 {
	if p.zoom > 0 do return p.zoom * app.S
	return min(app.S, (app.editor.w - 32 * app.S) / f32(p.w), (app.editor.h - 32 * app.S) / f32(p.h))
}

picture_zoom :: proc(dir: int) {
	v := cur_view()
	if v == nil || v.pic.w == 0 do return
	z := picture_scale(&v.pic) / app.S
	v.pic.zoom = clamp(z * 1.25 if dir > 0 else z / 1.25, 0.02, 32)
}

draw_picture :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	p := &v.pic
	if p.w == 0 {
		v.height = 0
		text(r.x + 24 * S, r.y + 40 * S, p.note, app.ui, col("text.muted"))
		return
	}
	k := picture_scale(p)
	w, h := max(int(f32(p.w) * k), 1), max(int(f32(p.h) * k), 1)
	v.height = f32(h) + 32 * S
	v.scroll_x = clamp(v.scroll_x, 0, max(f32(w) + 32 * S - r.w, 0))
	x0 := i32(r.x + max((r.w - f32(w)) / 2, 16 * S) - v.scroll_x)
	y0 := i32(r.y + max((r.h - f32(h)) / 2, 16 * S) - v.scroll)
	if k < 1 && (p.fit_w != w || p.fit_h != h) { // smaller: every source pixel counts, once per size
		delete(p.fit)
		p.fit, p.fit_w, p.fit_h = make([]Color, w * h), w, h
		for y in 0 ..< h do for x in 0 ..< w {
			sum: [4]int
			cnt := 0
			for sy in y * p.h / h ..< max((y + 1) * p.h / h, y * p.h / h + 1) do for sx in x * p.w / w ..< max((x + 1) * p.w / w, x * p.w / w + 1) {
				c := p.px[sy * p.w + sx]
				a := int(c.a)
				sum += {int(c.r) * a, int(c.g) * a, int(c.b) * a, a}
				cnt += 1
			}
			if sum[3] > 0 do p.fit[y * w + x] = {u8(sum[0] / sum[3]), u8(sum[1] / sum[3]), u8(sum[2] / sum[3]), u8(sum[3] / cnt)}
		}
	}
	light, dark := Color{200, 200, 200, 60}, Color{120, 120, 120, 60}
	cell := max(i32(8 * S), 1)
	for y in max(y0, cv.clip[1]) ..< min(y0 + i32(h), cv.clip[3]) do for x in max(x0, cv.clip[0]) ..< min(x0 + i32(w), cv.clip[2]) {
		ix, iy := int(x - x0), int(y - y0)
		c := p.fit[iy * w + ix] if k < 1 else p.px[min(int(f32(iy) / k), p.h - 1) * p.w + min(int(f32(ix) / k), p.w - 1)]
		d := &cv.px[y * cv.stride + x]
		if c.a < 255 do blend(d, light if (i32(ix) / cell + i32(iy) / cell) % 2 == 0 else dark, 255)
		blend(d, c, 255)
	}
}
