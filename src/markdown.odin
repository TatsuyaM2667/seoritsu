package main

// Markdown preview: follows the open file while it is edited. Headings, lists, quotes, code, tables, links;
// raw HTML and pictures are shown as text (a preview must not load anything by itself).

import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"

Markdown :: struct {
	path:  string,
	links: [dynamic]string, // of the last drawing, for clicks
}

md_clear :: proc(m: ^Markdown) {
	delete(m.path)
	for l in m.links do delete(l)
	delete(m.links)
	m^ = {}
}

is_markdown :: proc(path: string) -> bool {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".md", ".markdown", ".mdx": return true
	}
	return false
}

// Ctrl+Shift+V: a preview of whatever has one.
preview_open :: proc(b: ^Buffer) {
	switch {
	case is_markdown(b.path):
		v, fresh := view_open(.Markdown, fmt.tprintf("%s (プレビュー)", b.path))
		if fresh do v.md.path = strings.clone(b.path)
	case strings.to_lower(filepath.ext(b.path), context.temp_allocator) == ".svg":
		picture_open(b.path)
	case: toast("プレビューできるのは Markdown と SVG です")
	}
}

Md_Style :: enum u8 {Bold, Italic, Code, Strike, Link}
Md_Styles :: bit_set[Md_Style; u8]
Md_Char :: struct {
	r:    rune,
	st:   Md_Styles,
	link: int, // index in Markdown.links
}

// **bold**, *italic*, `code`, ~~old~~, [text](url), ![alt](url), <https://…>, https://…
md_inline :: proc(s: string, links: ^[dynamic]string) -> []Md_Char {
	out := make([dynamic]Md_Char, context.temp_allocator)
	put :: proc(out: ^[dynamic]Md_Char, s: string, st: Md_Styles, link := 0) {for r in s do append(out, Md_Char{r, st, link})}
	st: Md_Styles
	for i := 0; i < len(s); {
		rest := s[i:]
		c := s[i]
		word := i > 0 && is_word_byte(s[i - 1])
		switch {
		case c == '\\' && len(rest) > 1 && strings.index_byte("\\`*_{}[]()#+-.!|~<>", rest[1]) >= 0:
			put(&out, rest[1:2], st)
			i += 2
			continue
		case c == '`':
			n := 1
			for n < len(rest) && rest[n] == '`' do n += 1
			if e := strings.index(rest[n:], rest[:n]); e >= 0 {
				put(&out, strings.trim(rest[n:][:e], " ") if e > 2 else rest[n:][:e], st + {.Code})
				i += e + 2 * n
				continue
			}
		case strings.has_prefix(rest, "**") || (strings.has_prefix(rest, "__") && !word):
			if .Bold in st || strings.contains(rest[2:], rest[:2]) {
				st ~= {.Bold}
				i += 2
				continue
			}
		case strings.has_prefix(rest, "~~"):
			if .Strike in st || strings.contains(rest[2:], "~~") {
				st ~= {.Strike}
				i += 2
				continue
			}
		case c == '*' || (c == '_' && (!word || .Italic in st)):
			if .Italic in st || (len(rest) > 1 && rest[1] != ' ' && strings.index_byte(rest[1:], c) > 0) {
				st ~= {.Italic}
				i += 1
				continue
			}
		case c == '[' || strings.has_prefix(rest, "!["):
			from := 2 if c == '!' else 1
			depth, m := 1, from // the matching ]
			for m < len(rest) && depth > 0 {
				if rest[m] == '[' do depth += 1
				if rest[m] == ']' do depth -= 1
				m += 1
			}
			if depth == 0 && m < len(rest) && rest[m] == '(' do if e := strings.index_byte(rest[m:], ')'); e > 0 {
				url := strings.trim_space(rest[m + 1:][:e - 1])
				if k := strings.index_byte(url, ' '); k >= 0 do url = url[:k] // a title follows
				label := rest[from:m - 1]
				append(links, strings.clone(url))
				if c == '!' do put(&out, fmt.tprintf("[画像: %s]", label if label != "" else url), st + {.Link}, len(links) - 1)
				else {
					inner := make([dynamic]string, context.temp_allocator) // links inside links (badges) lead to the outer one
					for ch in md_inline(label, &inner) do append(&out, Md_Char{ch.r, ch.st + st + {.Link}, len(links) - 1})
					for l in inner do delete(l)
				}
				i += m + e + 1
				continue
			}
		case (strings.has_prefix(rest, "https://") || strings.has_prefix(rest, "http://")) && !word:
			e := strings.index_any(rest, " \t<>\"`")
			url := strings.trim_right(rest[:e] if e >= 0 else rest, ".,;:!?)")
			append(links, strings.clone(url))
			put(&out, url, st + {.Link}, len(links) - 1)
			i += len(url)
			continue
		}
		n := 1
		for i + n < len(s) && s[i + n] & 0xC0 == 0x80 do n += 1
		put(&out, s[i:i + n], st)
		i += n
	}
	return out[:]
}

// Draws text wrapped to w with its first line at y; returns the height. Nothing outside `vis` is drawn.
@(private = "file")
md_flow :: proc(chars: []Md_Char, x, y, w: f32, size: i32, c: Color, vis: Rect) -> f32 {
	S := app.S
	lh := math.round(f32(size) * 1.6)
	y := y
	adv :: proc(ch: Md_Char, size: i32) -> f32 {return f32(get_glyph(ch.r, size, .Code not_in ch.st).adv)}
	line :: proc(chars: []Md_Char, x, y, lh: f32, size: i32, c: Color, vis: Rect) {
		if y + lh < vis.y || y > vis.y + vis.h do return
		S := app.S
		x := x
		by := baseline({0, y, 0, lh}, size)
		for ch, i in chars {
			a := adv(ch, size)
			ink := c
			if .Italic in ch.st do ink = mix(c, col("text.accent"), 0.35) // no slanted font: a tint
			if .Code in ch.st {
				fill({x, y + 2 * S, a, lh - 4 * S}, col("element.hover"))
				ink = syntax[.String]
			}
			if .Link in ch.st {
				ink = col("text.accent")
				fill({x, by + 2 * S, a, max(S, 1)}, with_alpha(ink, 110))
				click_area({x, y, a, lh}, vis, md_follow, ch.link)
			}
			if .Strike in ch.st do fill({x, y + lh / 2, a, max(S, 1)}, ink)
			glyph(i32(x), i32(by), ch.r, size, ink, .Code not_in ch.st)
			if .Bold in ch.st do glyph(i32(x) + max(i32(S), 1), i32(by), ch.r, size, ink, .Code not_in ch.st)
			x += a
		}
	}
	start, space := 0, -1
	run: f32
	for ch, i in chars {
		a := adv(ch, size)
		if run + a > w && i > start && !strings.contains_rune("。、，．・）」』】〉》！？ー", ch.r) { // those hang over the edge instead of starting a line
			cut := space + 1 if space >= start && ch.r < 0x2E80 else i
			line(chars[start:cut], x, y, lh, size, c, vis)
			y += lh
			start, space, run = cut, -1, 0
			for k in cut ..< i do run += adv(chars[k], size)
		}
		if ch.r == ' ' do space = i
		run += a
	}
	line(chars[start:], x, y, lh, size, c, vis)
	return y + lh
}

md_follow :: proc() {
	v := cur_view()
	if v == nil || v.kind != .Markdown || ui_arg >= len(v.md.links) do return
	l := v.md.links[ui_arg]
	if strings.contains(l, "://") {
		if strings.has_prefix(l, "https://") do open_url(l)
		else do toast(l)
		return
	}
	if i := strings.index_byte(l, '#'); i >= 0 do l = l[:i]
	if l == "" do return
	p := pj(project_root, l) if l[0] == '/' else pj(filepath.dir(v.md.path), l)
	if !os.exists(p) || os.is_dir(p) do toast(fmt.tprintf("見つかりません: %s", l))
	else do open_file(p)
}

// "- ", "* ", "1. ": the marker and what follows it.
@(private = "file")
list_item :: proc(s: string) -> (mark, rest: string, ok: bool) {
	if len(s) > 1 && strings.index_byte("-*+", s[0]) >= 0 && s[1] == ' ' do return "•", strings.trim_left(s[2:], " "), true
	n := 0
	for n < len(s) && s[n] >= '0' && s[n] <= '9' do n += 1
	if n > 0 && n < 5 && n + 1 < len(s) && (s[n] == '.' || s[n] == ')') && s[n + 1] == ' ' do return s[:n + 1], strings.trim_left(s[n + 2:], " "), true
	return
}

@(private = "file")
is_rule :: proc(s: string) -> bool {
	if len(s) < 3 || strings.index_byte("-*_", s[0]) < 0 do return false
	n := 0
	for i in 0 ..< len(s) {
		if s[i] == s[0] do n += 1
		else if s[i] != ' ' do return false
	}
	return n >= 3
}

@(private = "file")
heading :: proc(s: string) -> int {
	n := 0
	for n < len(s) && s[n] == '#' do n += 1
	return n if n >= 1 && n <= 6 && (n == len(s) || s[n] == ' ') else 0
}

table_cells :: proc(s: string) -> []string {
	t := strings.trim_space(s)
	t = strings.trim_prefix(t, "|")
	t = strings.trim_suffix(t, "|")
	out := make([dynamic]string, context.temp_allocator)
	from, code := 0, false
	for i in 0 ..< len(t) {
		if t[i] == '`' do code = !code
		if t[i] == '|' && !code && (i == 0 || t[i - 1] != '\\') {
			append(&out, strings.trim_space(t[from:i]))
			from = i + 1
		}
	}
	append(&out, strings.trim_space(t[from:]))
	return out[:]
}

is_table_rule :: proc(s: string) -> bool {
	return strings.contains(s, "-") && strings.contains(s, "|") && strings.trim(s, "|-: \t") == ""
}

draw_markdown :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	m := &v.md
	text_ := ""
	if b := find_buffer(m.path); b != nil do text_ = buffer_text(b)
	else if data, err := os.read_entire_file(m.path, context.temp_allocator); err == nil do text_ = string(data)
	else {
		text(r.x + 24 * S, r.y + 40 * S, "読み込めません", app.ui, col("text.muted"))
		return
	}
	for l in m.links do delete(l)
	clear(&m.links)
	// shortcut: parsed again on every redraw, cache the blocks if long documents get slow
	lines := strings.split_lines(text_, context.temp_allocator)
	w := min(r.w - 48 * S, 860 * S)
	x := r.x + (r.w - w) / 2
	size := app.ui + i32(S)
	y := r.y + 20 * S - v.scroll
	body := col("text")
	i := 0
	if len(lines) > 0 && lines[0] == "---" do for k in 1 ..< len(lines) do if lines[k] == "---" { // front matter
		i = k + 1
		break
	}
	for i < len(lines) {
		raw := lines[i]
		s := strings.trim_space(raw)
		ind := len(raw) - len(strings.trim_left(raw, " \t"))
		switch {
		case s == "":
			i += 1
		case strings.has_prefix(s, "```") || strings.has_prefix(s, "~~~"):
			fence := s[:3]
			lang := strings.trim_space(strings.trim_left(s, "`~"))
			from := i + 1
			i = from
			for i < len(lines) && !strings.has_prefix(strings.trim_space(lines[i]), fence) do i += 1
			code := lines[min(from, len(lines)):min(i, len(lines))]
			i += 1
			h := f32(max(len(code), 1)) * app.line_h + 16 * S
			if y + h > r.y && y < r.y + r.h && len(code) > 0 {
				box := Rect{x, y, w, h}
				rrect(box, 6 * S, col("element.hover"))
				cb := code_buffer(strings.join(code, "\n", context.temp_allocator), md_language(lang))
				defer code_free(cb)
				y0, y1 := max(box.y, r.y), min(box.y + box.h, r.y + r.h)
				set_clip({box.x + 6 * S, y0, box.w - 12 * S, y1 - y0})
				for k in 0 ..< len(cb.lines) {
					ly := y + 8 * S + f32(k) * app.line_h
					if ly + app.line_h < r.y do continue
					if ly > r.y + r.h do break
					draw_code_line(cb, k, x + 12 * S, baseline({0, ly, 0, app.line_h}, app.fs, false))
				}
				set_clip(r)
			}
			y += h + 12 * S
		case heading(s) > 0:
			n := heading(s)
			scale := [7]f32{1, 2, 1.55, 1.3, 1.15, 1.05, 1}
			big := i32(f32(size) * scale[n])
			y += 10 * S
			chars := md_inline(strings.trim_right(strings.trim_space(s[n:]), "# "), &m.links)
			for &c in chars do c.st += {.Bold}
			y = md_flow(chars, x, y, w, big, body, r)
			if n <= 2 do fill({x, y + 2 * S, w, max(S, 1)}, col("border"))
			y += 12 * S
			i += 1
		case is_rule(s):
			fill({x, y + 8 * S, w, max(S, 1)}, col("border"))
			y += 20 * S
			i += 1
		case s[0] == '>':
			top := y
			for i < len(lines) && strings.has_prefix(strings.trim_space(lines[i]), ">") {
				q := strings.trim_space(strings.trim_left(strings.trim_space(lines[i]), "> "))
				y = md_flow(md_inline(q, &m.links), x + 18 * S, y, w - 18 * S, size, col("text.muted"), r) if q != "" else y + 8 * S
				i += 1
			}
			fill({x + 2 * S, top, 3 * S, y - top}, col("accent"))
			y += 10 * S
		case strings.contains(s, "|") && i + 1 < len(lines) && is_table_rule(lines[i + 1]):
			head := table_cells(s)
			rows := make([dynamic][]string, context.temp_allocator)
			append(&rows, head)
			i += 2
			for i < len(lines) && strings.contains(lines[i], "|") {
				append(&rows, table_cells(lines[i]))
				i += 1
			}
			widths := make([]f32, len(head), context.temp_allocator)
			total: f32
			for &cw, k in widths {
				for row in rows do if k < len(row) do cw = max(cw, f32(text_width(row[k], size, true)))
				cw = min(cw, 420 * S) + 24 * S
				total += cw
			}
			if total > w do for &cw in widths do cw *= w / total
			for row, n in rows {
				bottom := y + 8 * S
				cx := x
				for k in 0 ..< len(head) {
					cell := row[k] if k < len(row) else ""
					chars := md_inline(cell, &m.links)
					if n == 0 do for &c in chars do c.st += {.Bold}
					bottom = max(bottom, md_flow(chars, cx + 10 * S, y + 4 * S, widths[k] - 18 * S, size, body, r) + 4 * S)
					cx += widths[k]
				}
				fill({x, bottom, min(total, w), max(S, 1)}, col("border"))
				y = bottom + S
			}
			y += 14 * S
		case:
			if mark, rest, ok := list_item(s); ok {
				lx := x + f32(min(ind, 12)) * 10 * S + 6 * S
				if strings.has_prefix(rest, "[ ] ") do mark, rest = "\uf096", rest[4:]
				else if strings.has_prefix(rest, "[x] ") || strings.has_prefix(rest, "[X] ") do mark, rest = "\uf046", rest[4:]
				lh := math.round(f32(size) * 1.6)
				if y + lh > r.y && y < r.y + r.h do text(lx, baseline({0, y, 0, lh}, size), mark, size, col("text.accent"))
				tx := lx + max(f32(text_width(mark, size, true)) + 8 * S, 18 * S)
				i += 1
				sb := strings.builder_make(context.temp_allocator)
				strings.write_string(&sb, rest)
				for i < len(lines) && md_continues(lines[i]) { // the item goes on in the next line
					md_join(&sb, strings.trim_space(lines[i]))
					i += 1
				}
				y = md_flow(md_inline(strings.to_string(sb), &m.links), tx, y, x + w - tx, size, body, r) + 2 * S
				if i >= len(lines) || strings.trim_space(lines[i]) == "" do y += 6 * S
				continue
			}
			sb := strings.builder_make(context.temp_allocator)
			strings.write_string(&sb, s)
			hard := strings.has_suffix(raw, "  ") || strings.has_suffix(raw, "\\")
			i += 1
			for !hard && i < len(lines) && md_continues(lines[i]) {
				if i + 1 < len(lines) && is_table_rule(lines[i + 1]) do break
				md_join(&sb, strings.trim_space(lines[i]))
				hard = strings.has_suffix(lines[i], "  ") || strings.has_suffix(lines[i], "\\")
				i += 1
			}
			y = md_flow(md_inline(strings.trim_suffix(strings.to_string(sb), "\\"), &m.links), x, y, w, size, body, r) + (0 if hard else 10 * S)
		}
	}
	v.height = y + v.scroll - r.y + 40 * S
}

// Plain text that belongs to the paragraph above it.
@(private = "file")
md_continues :: proc(l: string) -> bool {
	s := strings.trim_space(l)
	if s == "" || s[0] == '>' || heading(s) > 0 || is_rule(s) || strings.has_prefix(s, "```") || strings.has_prefix(s, "~~~") do return false
	_, _, item := list_item(s)
	return !item
}

// Lines of one paragraph: a space between words, none between Japanese characters.
@(private = "file")
md_join :: proc(sb: ^strings.Builder, s: string) {
	have := strings.to_string(sb^)
	if len(have) > 0 && len(s) > 0 && (have[len(have) - 1] < 0x80 || s[0] < 0x80) do strings.write_byte(sb, ' ')
	strings.write_string(sb, s)
}

// The language of a ``` block: a file name ending ("py", "rs") or a language name ("python").
md_language :: proc(tag: string) -> ^Language {
	t := strings.to_lower(tag, context.temp_allocator)
	if i := strings.index_any(t, " ,{"); i >= 0 do t = t[:i]
	if t == "" do return nil
	for &l in zed.langs do if strings.equal_fold(l.name, t) do return &l
	return language_for(strings.concatenate({"x.", t}, context.temp_allocator))
}
