package main

// Merge conflicts in a file: both sides are tinted, and buttons on the first line of each keep one side or both.

import "core:strings"

Conflict :: struct {
	a, base, mid, z: int, // lines of <<<<<<<, ||||||| (-1: none), =======, >>>>>>>
}

@(private = "file")
found: struct {
	buf:  ^Buffer,
	gen:  int,
	list: [dynamic]Conflict,
}

// The conflicts of a file, read again only after an edit.
conflicts_of :: proc(b: ^Buffer) -> []Conflict {
	if found.buf == b && found.gen == b.version do return found.list[:]
	found.buf, found.gen = b, b.version
	clear(&found.list)
	mark :: proc(l: []u8, c: u8) -> bool {
		if len(l) < 7 || (len(l) > 7 && l[7] != ' ') do return false
		for x in l[:7] do if x != c do return false
		return true
	}
	c := Conflict{-1, -1, -1, -1}
	for line, i in b.lines {
		if len(line) < 7 do continue
		switch line[0] {
		case '<': if mark(line[:], '<') do c = {i, -1, -1, -1}
		case '|': if mark(line[:], '|') && c.a >= 0 && c.mid < 0 do c.base = i
		case '=': if mark(line[:], '=') && c.a >= 0 && c.mid < 0 do c.mid = i
		case '>': if mark(line[:], '>') && c.mid >= 0 {
				c.z = i
				append(&found.list, c)
				c = {-1, -1, -1, -1}
			}
		}
	}
	return found.list[:]
}

conflict_at :: proc(b: ^Buffer, l: int) -> (Conflict, bool) {
	for c in conflicts_of(b) do if l >= c.a && l <= c.z do return c, true
	return {}, false
}

Side :: enum {Ours, Theirs, Both}

// One undo step.
conflict_take :: proc(b: ^Buffer, line: int, side: Side) {
	c, ok := conflict_at(b, line)
	if !ok {
		toast("カーソルの行に競合はありません")
		return
	}
	keep := make([dynamic]string, context.temp_allocator)
	if side != .Theirs do for l in c.a + 1 ..< (c.base if c.base >= 0 else c.mid) do append(&keep, line_str(b, l))
	if side != .Ours do for l in c.mid + 1 ..< c.z do append(&keep, line_str(b, l))
	text := strings.join(keep[:], "\n", context.temp_allocator)
	a, z := Pos{c.a, 0}, Pos{c.z, len(b.lines[c.z])}
	if len(keep) == 0 { // nothing stays: the line break goes, too
		if c.z + 1 < len(b.lines) do z = {c.z + 1, 0}
		else if c.a > 0 do a = {c.a - 1, len(b.lines[c.a - 1])}
	}
	clear(&b.extra)
	replace(b, a, z, text)
	go(b, clamp_pos(b, {c.a, 0}), false)
	if n := len(conflicts_of(b)); n == 0 do toast("このファイルの競合はなくなりました。保存して、git パネルの「+」でステージしてください")
}

conflict_next :: proc(b: ^Buffer) {
	list := conflicts_of(b)
	if len(list) == 0 {
		toast("このファイルに競合はありません")
		return
	}
	to := list[0].a
	for c in list do if c.a > b.cur.line {
		to = c.a
		break
	}
	clear(&b.extra)
	go(b, {to, 0}, false)
	scroll_center(b, b.cur)
}

// Behind the text of line l; x: where its text ends.
draw_conflict_back :: proc(b: ^Buffer, l: int, y: f32) {
	c := conflict_at(b, l) or_else Conflict{a = -1}
	if c.a < 0 do return
	color := col("modified")
	switch {
	case l < (c.base if c.base >= 0 else c.mid): color = col("created")
	case l < c.mid || l == c.mid: color = col("text.muted")
	}
	strong := l == c.a || l == c.mid || l == c.z || l == c.base
	fill({app.text.x, y, app.text.w, app.line_h}, with_alpha(color, 60 if strong else 28))
}

draw_conflict_buttons :: proc(b: ^Buffer, l: int, x, y: f32) {
	S := app.S
	small := app.ui - i32(S)
	x := x + 16 * S
	button :: proc(x: ^f32, y: f32, label: string, l: int, run: proc()) {
		S := app.S
		small := app.ui - i32(S)
		r := Rect{x^, y + 2 * S, f32(text_width(label, small, true)) + 16 * S, app.line_h - 4 * S}
		rrect(r, 5 * S, col("elevated_surface.background"))
		if contains(r, app.mx, app.my) do rrect(r, 5 * S, col("element.hover"))
		rrect(r, 5 * S, col("border"), max(S, 1))
		text(r.x + 8 * S, baseline(r, small), label, small, col("text"))
		click_area(r, app.text, run, l)
		x^ += r.w + 6 * S
	}
	button(&x, y, "こちらを使う", l, proc() {if b := cur_buf(); b != nil do conflict_take(b, ui_arg, .Ours)})
	button(&x, y, "相手を使う", l, proc() {if b := cur_buf(); b != nil do conflict_take(b, ui_arg, .Theirs)})
	button(&x, y, "両方", l, proc() {if b := cur_buf(); b != nil do conflict_take(b, ui_arg, .Both)})
}
