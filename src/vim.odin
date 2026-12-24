package main

// Vim mode (Zed's `vim_mode`, or the switch in the settings). Keys are collected in vim.keys until they make a
// whole command ("d", "2", "i", "w"); vim_exec parses and runs it, and "." runs the kept one again.
// Outside of commands there is no state of its own: a visual selection is the editor's (anchor, cur), which
// always covers the character under the cursor, so mouse selections and the other commands just work.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Vim_Mode :: enum {Normal, Insert, Visual, Visual_Line}
Vim_Status :: enum {Done, More, Bad}

vim: struct {
	on:          bool,
	mode:        Vim_Mode,
	buf:         ^Buffer, // the mode belongs to this one; another file starts in Normal
	keys:        [dynamic]rune,
	// the last change, for "."
	dot:         [dynamic]rune,
	dot_text:    string, // typed after it
	dot_lines:   int, // it was made in visual mode: how much was selected (0: not)
	dot_chars:   int,
	dot_line:    bool,
	replaying:   bool,
	// from entering insert mode to Esc
	ins_at:      Pos,
	ins_count:   int,
	ins_undo:    int,
	ins_dot:     bool,
	ins_lines:   bool, // o, O: a count makes more lines
	regs:        map[rune]string, // "a … "z, "0; the unnamed one is the clipboard
	find, find_kind: rune, // f t F T, for ; and ,
	search:      string, // / * #, for n and N
	search_opt:  Find_Opt,
	search_back: bool,
	searching:   bool, // the find bar was opened with / or ?
}

vim_normal :: proc() -> bool {return vim.on && vim.mode != .Insert}

@(private = "file")
visual :: proc() -> bool {return vim.mode == .Visual || vim.mode == .Visual_Line}

// The character the block cursor is on (a selection covers it).
vim_cursor :: proc(b: ^Buffer) -> Pos {
	return back(b, b.cur) if visual() && lt(b.anchor, b.cur) else b.cur
}

@(private = "file")
vim_anchor :: proc(b: ^Buffer) -> Pos {return back(b, b.anchor) if lt(b.cur, b.anchor) else b.anchor}

// One character back; the start of a line follows the line break before it.
@(private = "file")
back :: proc(b: ^Buffer, p: Pos) -> Pos {return prev_col(b, p)}

@(private = "file")
set_visual :: proc(b: ^Buffer, an, cu: Pos) {
	if lt(cu, an) do b.anchor, b.cur = next_col(b, an), cu
	else do b.anchor, b.cur = an, next_col(b, cu)
	b.want_x = -1
	ensure_visible(b)
}

// Before keys and before drawing: the mode follows what the mouse and other commands did.
vim_sync :: proc(b: ^Buffer) {
	if !vim.on || b == nil || app.mode != .Edit do return
	if vim.buf != b {
		vim.buf, vim.mode = b, .Normal
		clear(&vim.keys)
	}
	if vim.mode == .Insert do return
	if has_sel(b) && vim.mode == .Normal do vim.mode = .Visual
	if !has_sel(b) && vim.mode == .Visual && app.selecting do vim.mode = .Normal
	if vim.mode == .Normal && !app.selecting do b.cur = on_char(b, b.cur)
	if vim.mode == .Normal do b.anchor = b.cur
}

// A mouse click ends a visual selection.
vim_click :: proc() {
	if visual() do vim.mode = .Normal
	clear(&vim.keys)
}

// In Normal mode the cursor is on a character, not behind the last one.
@(private = "file")
on_char :: proc(b: ^Buffer, p: Pos) -> Pos {
	p := clamp_pos(b, p)
	return prev_col(b, p) if p.col > 0 && p.col >= len(b.lines[p.line]) else p
}

// The selection as drawn and as commands take it: whole lines in Visual_Line.
vim_range :: proc(b: ^Buffer) -> (a, z: Pos) {
	a, z = order(b.anchor, b.cur)
	if vim.on && vim.mode == .Visual_Line && vim.buf == b {
		last := back(b, z).line if z.line > a.line && z.col == 0 else z.line
		return {a.line, 0}, {last, len(b.lines[last])}
	}
	return
}

vim_label :: proc() -> string {
	if !vim.on do return ""
	names := [Vim_Mode]string{.Normal = "NORMAL", .Insert = "INSERT", .Visual = "VISUAL", .Visual_Line = "VISUAL LINE"}
	name := names[vim.mode]
	if len(vim.keys) == 0 do return name
	sb := strings.builder_make(context.temp_allocator)
	for r in vim.keys do if r < ' ' do fmt.sbprintf(&sb, "^%c", r + 64)
	else do strings.write_rune(&sb, r)
	return fmt.tprintf("%s  %s", name, strings.to_string(sb))
}

// true: the key is dealt with.
vim_key :: proc(b: ^Buffer, ev: Ev) -> bool {
	if !vim.on || b == nil do return false
	vim_sync(b)
	ctrl := .Ctrl in ev.mods
	esc := ev.key == K_ESCAPE || (ctrl && ev.key == '[')
	if vim.mode == .Insert {
		if esc do vim_insert_end(b)
		else if ctrl && ev.key == 'w' && .Shift not_in ev.mods do each_caret(b, proc(b: ^Buffer) {backspace(b, true)})
		else do return false
		return true
	}
	app.comp_on = false
	if esc {
		if len(vim.keys) == 0 {
			p := vim_cursor(b)
			vim.mode = .Normal
			clear(&b.extra)
			go(b, on_char(b, p), false)
		}
		clear(&vim.keys)
		app.hover, app.sig = "", ""
		return true
	}
	if .Alt in ev.mods do return false
	r: rune
	if ctrl {
		if .Shift not_in ev.mods && ev.key < 0x80 && strings.index_byte("bdeforuwy", u8(ev.key)) >= 0 do r = rune(ev.key) & 0x1f
		else {
			if vim.mode == .Visual_Line && (ev.key == 'c' || ev.key == 'x') { // the lines that are shown as selected
				vim_feed(b, 'y' if ev.key == 'c' else 'd')
				return true
			}
			return false
		}
	} else {
		if .Shift in ev.mods && ev.key >= K_HOME && ev.key <= K_END do return false // Shift+arrows select
		switch ev.key {
		case K_LEFT, K_BACKSPACE: r = 'h'
		case K_RIGHT: r = 'l'
		case K_UP: r = 'k'
		case K_DOWN: r = 'j'
		case K_HOME: r = '0'
		case K_END: r = '$'
		case K_PAGEUP: r = 'b' & 0x1f
		case K_PAGEDOWN: r = 'f' & 0x1f
		case K_DELETE: r = 'x'
		case K_RETURN, K_KP_ENTER: r = '+'
		case K_TAB, K_ISO_LEFT_TAB: return true
		}
	}
	if r != 0 {
		vim_feed(b, r)
		return true
	}
	if ev.text == "" do return false
	for c in ev.text do vim_feed(b, c)
	return true
}

vim_feed :: proc(b: ^Buffer, r: rune) {
	append(&vim.keys, r)
	app.hover = ""
	n := len(b.undo)
	if vim_exec(b, vim.keys[:]) == .More do return
	clear(&vim.keys)
	if !buffer_alive(b) do return // ":q"
	if vim.mode != .Insert do vim_group(b, n) // while inserting, Esc does it
	if vim.mode == .Normal && app.mode == .Edit {
		x := b.want_x
		b.cur = on_char(b, b.cur)
		b.anchor = b.cur
		b.want_x = x
	}
}

// Everything since undo entry n becomes one step.
@(private = "file")
vim_group :: proc(b: ^Buffer, n: int) {
	if len(b.undo) > n + 1 && len(b.redo) == 0 do for &e in b.undo[n:] do e.group = b.group
	b.last_edit_ms = 0 // the next change starts a step of its own
}

@(private = "file")
insert_start :: proc(b: ^Buffer, at: Pos, count: int, undo_from: int) {
	b.cur, b.anchor = clamp_pos(b, at), clamp_pos(b, at)
	b.want_x = -1
	vim.mode, vim.ins_at, vim.ins_count, vim.ins_undo, vim.ins_lines = .Insert, b.cur, count, undo_from, false
	b.last_edit_ms = 0
	ensure_visible(b)
}

vim_insert_end :: proc(b: ^Buffer) {
	app.comp_on, app.sig, app.hover = false, "", ""
	clear(&b.snip)
	copilot_clear()
	typed := ""
	if at := clamp_pos(b, vim.ins_at); lt(at, b.cur) do typed = text_range(b, at, b.cur)
	if len(b.extra) == 0 {
		for _ in 1 ..< vim.ins_count {
			if vim.ins_lines do newline_below(b)
			if typed != "" do b.cur = replace(b, b.cur, b.cur, typed)
		}
	}
	if vim.ins_dot && !vim.replaying {
		delete(vim.dot_text)
		vim.dot_text = strings.clone(typed)
	}
	vim_group(b, min(vim.ins_undo, len(b.undo)))
	vim.mode = .Normal
	p := b.cur
	go(b, prev_col(b, p) if p.col > 0 else p, false)
}

// ---------------------------------------------------------------------------
// Motions

@(private = "file")
class :: proc(b: ^Buffer, p: Pos, big: bool) -> int {
	l := b.lines[p.line][:]
	if p.col >= len(l) || l[p.col] == ' ' || l[p.col] == '\t' do return 0
	return 1 if big || is_word_byte(l[p.col]) else 2
}

// Next / previous character, without stopping at line breaks (but on empty lines).
@(private = "file")
fwd :: proc(b: ^Buffer, p: Pos) -> Pos {
	q := next_col(b, p)
	if q.line == p.line && q.col >= len(b.lines[q.line]) && q.line + 1 < len(b.lines) do return {q.line + 1, 0}
	return q
}

@(private = "file")
bwd :: proc(b: ^Buffer, p: Pos) -> Pos {
	if p.col > 0 do return prev_col(b, p)
	return on_char(b, {p.line - 1, len(b.lines[p.line - 1])}) if p.line > 0 else p
}

@(private = "file")
word_next :: proc(b: ^Buffer, from: Pos, big: bool) -> Pos {
	p := from
	if c := class(b, p, big); c != 0 do for p.col < len(b.lines[p.line]) && class(b, p, big) == c do p = next_col(b, p)
	for {
		if p.col >= len(b.lines[p.line]) {
			if p.line + 1 >= len(b.lines) do return p
			p = {p.line + 1, 0}
			if len(b.lines[p.line]) == 0 do return p
			continue
		}
		if class(b, p, big) != 0 do return p
		p = next_col(b, p)
	}
}

@(private = "file")
word_end :: proc(b: ^Buffer, from: Pos, big: bool) -> Pos {
	p := fwd(b, from)
	for class(b, p, big) == 0 {
		q := fwd(b, p)
		if q == p do return p
		p = q
	}
	for {
		q := next_col(b, p)
		if q.line != p.line || q.col >= len(b.lines[p.line]) || class(b, q, big) != class(b, p, big) do return p
		p = q
	}
}

@(private = "file")
word_prev :: proc(b: ^Buffer, from: Pos, big: bool) -> Pos {
	p := bwd(b, from)
	for class(b, p, big) == 0 && p != {} && len(b.lines[p.line]) > 0 do p = bwd(b, p)
	for p.col > 0 {
		q := prev_col(b, p)
		if class(b, q, big) != class(b, p, big) do break
		p = q
	}
	return p
}

@(private = "file")
word_end_prev :: proc(b: ^Buffer, from: Pos, big: bool) -> Pos {
	p := bwd(b, from)
	if c := class(b, from, big); c != 0 do for p.line == from.line && p.col > 0 && class(b, p, big) == c do p = bwd(b, p)
	for class(b, p, big) == 0 && p != {} && len(b.lines[p.line]) > 0 do p = bwd(b, p)
	return p
}

// f t F T: the count-th c on the line. ok = false: there is none.
@(private = "file")
find_char :: proc(b: ^Buffer, from: Pos, kind, c: rune, count: int, again := false) -> (Pos, bool) {
	p := from
	line := line_str(b, p.line)
	forward := kind == 'f' || kind == 't'
	left := count
	// ";" after "t" must not find the same character again
	if again && kind == 't' do p = next_col(b, p)
	if again && kind == 'T' && p.col > 0 do p = prev_col(b, p)
	for left > 0 {
		if forward {
			if p.col >= len(line) do return from, false
			p = next_col(b, p)
			if p.line != from.line || p.col >= len(line) do return from, false
		} else {
			if p.col == 0 do return from, false
			p = prev_col(b, p)
		}
		if r, _ := utf8.decode_rune(line[p.col:]); r == c do left -= 1
	}
	if kind == 't' do p = prev_col(b, p)
	if kind == 'T' do p = next_col(b, p)
	return p, true
}

@(private = "file")
Motion :: struct {
	to:        Pos,
	inclusive: bool,
	lines:     bool, // j, G, …: an operator takes whole lines
	jump:      bool, // Ctrl+O comes back from it
	vertical:  bool, // keeps the wanted x
	to_end:    bool, // $: j and k stay at the ends of the lines
	word:      bool, // w: an operator stops at the end of the line
}

@(private = "file")
Parse :: struct {
	k:       []rune,
	i:       int,
	n:       int, // count, 1 without one
	counted: bool,
}

@(private = "file")
take :: proc(p: ^Parse) -> (r: rune, ok: bool) {
	if p.i >= len(p.k) do return
	p.i += 1
	return p.k[p.i - 1], true
}

@(private = "file")
take_count :: proc(p: ^Parse) {
	n := 0
	for p.i < len(p.k) && p.k[p.i] >= '0' && p.k[p.i] <= '9' && (n > 0 || p.k[p.i] != '0') {
		n = min(n * 10 + int(p.k[p.i] - '0'), 99999)
		p.i += 1
	}
	if n > 0 do p.n, p.counted = p.n * n, true
}

@(private = "file")
first_text :: proc(b: ^Buffer, l: int) -> Pos {
	l := clamp(l, 0, len(b.lines) - 1)
	return {l, len(indent_of(b, l))}
}

@(private = "file")
blank_line :: proc(b: ^Buffer, l: int) -> bool {return len(indent_of(b, l)) == len(b.lines[l])}

// The motion that starts with key r. Bad: r is not a motion, or it goes nowhere.
@(private = "file")
motion :: proc(b: ^Buffer, p: ^Parse, r: rune, from: Pos, op: bool) -> (m: Motion, st: Vim_Status) {
	m.to = from
	last := len(b.lines) - 1
	page := max(int(rows()) - 2, 1)
	vertical :: proc(b: ^Buffer, m: ^Motion, from: Pos, n: int, op: bool) -> Vim_Status {
		m.lines, m.vertical = true, true
		if op { // whole lines of the file, however they are wrapped
			if from.line + n < 0 || from.line + n >= len(b.lines) do return .Bad
			m.to = {from.line + n, 0}
			return .Done
		}
		want := b.want_x if b.want_x >= 0 else row_x(b, from)
		m.to = col_on_row(b, row_of(b, from) + n, want)
		b.want_x = want
		return .Done
	}
	switch r {
	case 'h': m.to.col = from.col; for _ in 0 ..< p.n do if m.to.col > 0 do m.to = prev_col(b, m.to)
	case 'l', ' ': for _ in 0 ..< p.n do if m.to.col < len(b.lines[from.line]) do m.to = next_col(b, m.to)
	case 'j': st = vertical(b, &m, from, p.n, op); return
	case 'k': st = vertical(b, &m, from, -p.n, op); return
	case 'd' & 0x1f: st = vertical(b, &m, from, page / 2, false); return
	case 'u' & 0x1f: st = vertical(b, &m, from, -page / 2, false); return
	case 'f' & 0x1f: st = vertical(b, &m, from, page * p.n, false); return
	case 'b' & 0x1f: st = vertical(b, &m, from, -page * p.n, false); return
	case '+': m.to, m.lines = first_text(b, from.line + p.n), true
	case '-': m.to, m.lines = first_text(b, from.line - p.n), true
	case '_': m.to, m.lines = first_text(b, from.line + p.n - 1), true
	case '0': m.to.col = 0
	case '^': m.to = first_text(b, from.line)
	case '|': m.to = col_on_row(b, row_of(b, {from.line, 0}), f32(p.n - 1) * app.cell_w)
	case '$':
		l := min(from.line + p.n - 1, last)
		m.to, m.to_end = {l, len(b.lines[l])}, true
		if !op && len(b.lines[l]) > 0 do m.to = prev_col(b, m.to)
	case 'w', 'W':
		m.word = true
		for _ in 0 ..< p.n do m.to = word_next(b, m.to, r == 'W')
	case 'b', 'B': for _ in 0 ..< p.n do m.to = word_prev(b, m.to, r == 'B')
	case 'e', 'E':
		m.inclusive = true
		for _ in 0 ..< p.n do m.to = word_end(b, m.to, r == 'E')
	case 'f', 't', 'F', 'T':
		c, ok := take(p)
		if !ok do return m, .More
		vim.find, vim.find_kind = c, r
		m.to, ok = find_char(b, from, r, c, p.n)
		m.inclusive = r == 'f' || r == 't'
		if !ok do return m, .Bad
	case ';', ',':
		kind := vim.find_kind
		if kind == 0 do return m, .Bad
		if r == ',' do kind = kind ~ 0x20 // the other direction
		ok: bool
		m.to, ok = find_char(b, from, kind, vim.find, p.n, again = true)
		m.inclusive = kind == 'f' || kind == 't'
		if !ok do return m, .Bad
	case '{', '}':
		m.jump = true
		l := from.line
		d := 1 if r == '}' else -1
		for _ in 0 ..< p.n {
			for l + d >= 0 && l + d <= last && blank_line(b, l) do l += d
			for l + d >= 0 && l + d <= last && !blank_line(b, l) do l += d
		}
		m.to = {l, 0}
		if !blank_line(b, l) && d > 0 do m.to.col = len(b.lines[l])
	case '%':
		line := line_str(b, from.line)
		m.jump, m.inclusive = true, true
		for c := from.col; c < len(line); c += 1 do if strings.index_byte("([{)]}", line[c]) >= 0 {
			ok: bool
			m.to, ok = bracket_partner(b, {from.line, c})
			return m, .Done if ok else .Bad
		}
		return m, .Bad
	case 'G': m.to, m.lines, m.jump = first_text(b, p.n - 1 if p.counted else last), true, true
	case 'H': m.to, m.lines = first_text(b, screen_line(b, 0)), true
	case 'M': m.to, m.lines = first_text(b, screen_line(b, rows() / 2)), true
	case 'L': m.to, m.lines = first_text(b, screen_line(b, rows() - 2)), true
	case 'n', 'N':
		m.jump = true
		back := vim.search_back != (r == 'N')
		for _ in 0 ..< p.n do if to, ok := search_next(b, m.to, back); ok do m.to = to
		else do return m, .Bad
	case '*', '#':
		a, z := word_at(b, from)
		if a == z do return m, .Bad
		delete(vim.search)
		vim.search, vim.search_opt, vim.search_back = strings.clone(text_range(b, a, z)), {match_case = true, whole_word = true}, r == '#'
		m.jump, m.to = true, a
		for _ in 0 ..< p.n do m.to = search_next(b, m.to, r == '#') or_else m.to
	case 'g':
		c, ok := take(p)
		if !ok do return m, .More
		switch c {
		case 'g': m.to, m.lines, m.jump = first_text(b, p.n - 1), true, true
		case 'e', 'E':
			m.inclusive = true
			for _ in 0 ..< p.n do m.to = word_end_prev(b, m.to, c == 'E')
		case '_':
			m.to = {from.line, len(strings.trim_right_space(line_str(b, from.line)))}
			m.to, m.inclusive = on_char(b, m.to), true
		case 'j': st = vertical(b, &m, from, p.n, false); m.lines = false; return
		case 'k': st = vertical(b, &m, from, -p.n, false); m.lines = false; return
		case: return m, .Bad
		}
	case: return m, .Bad
	}
	return m, .Done
}

@(private = "file")
screen_line :: proc(b: ^Buffer, row: f32) -> int {
	l, _, _ := row_info(b, int(b.scroll_y + max(row, 0) + 0.99))
	return l
}

@(private = "file")
bracket_partner :: proc(b: ^Buffer, p: Pos) -> (Pos, bool) {
	c := b.lines[p.line][p.col]
	i := strings.index_byte("([{)]}", c)
	OTHER := ")]}([{"
	return scan_bracket(b, p, c, OTHER[i], 1 if i < 3 else -1)
}

@(private = "file")
search_next :: proc(b: ^Buffer, from: Pos, back: bool) -> (to: Pos, ok: bool) {
	if vim.search == "" do return from, false
	keep := find_opt
	find_opt = vim.search_opt
	defer find_opt = keep
	list := find_all(b, vim.search)
	if len(list) == 0 {
		toast("見つかりません")
		return from, false
	}
	if back {
		#reverse for m in list do if lt(m[0], from) do return m[0], true
		return list[len(list) - 1][0], true
	}
	for m in list do if lt(from, m[0]) do return m[0], true
	return list[0][0], true
}

// Enter in a find bar that / or ? opened.
vim_search_done :: proc(b: ^Buffer) -> bool {
	if !vim.on || !vim.searching || app.mode != .Find do return false
	vim.searching = false
	app.mode = .Edit
	if b == nil || len(app.input) == 0 do return true
	delete(vim.search)
	vim.search, vim.search_opt = strings.clone(string(app.input[:])), find_opt
	from := app.find_origin
	b.cur, b.anchor = from, from
	push_nav()
	if to, ok := search_next(b, from, vim.search_back); ok do go(b, to, false)
	scroll_center(b, b.cur)
	return true
}

// ---------------------------------------------------------------------------
// Text objects: iw a" i( ap …

@(private = "file")
object :: proc(b: ^Buffer, p: ^Parse, around: bool, at: Pos) -> (a, z: Pos, lines: bool, st: Vim_Status) {
	r, ok := take(p)
	if !ok do return {}, {}, false, .More
	line := line_str(b, at.line)
	switch r {
	case 'w', 'W':
		if len(line) == 0 do return at, at, false, .Bad
		a, z = at, at
		big := r == 'W'
		run :: proc(b: ^Buffer, z: Pos, big: bool) -> Pos {
			z, c := z, class(b, z, big)
			for z.col < len(b.lines[z.line]) && class(b, z, big) == c do z = next_col(b, z)
			return z
		}
		for a.col > 0 && class(b, prev_col(b, a), big) == class(b, at, big) do a = prev_col(b, a)
		for _ in 0 ..< p.n {
			z = run(b, z, big)
			if around && z.col < len(line) && (class(b, z, big) == 0) != (class(b, at, big) == 0) do z = run(b, z, big)
		}
		// "aw" on the last word takes the blanks before it
		if around && class(b, at, big) != 0 && class(b, prev_col(b, z), big) != 0 do for a.col > 0 && class(b, prev_col(b, a), big) == 0 do a = prev_col(b, a)
		return a, z, false, .Done
	case '"', '\'', '`':
		open := -1
		for i := 0; i < len(line); i += 1 {
			if line[i] == '\\' {
				i += 1
				continue
			}
			if rune(line[i]) != r do continue
			if open < 0 {
				open = i
				continue
			}
			if i >= at.col { // around the cursor, or the first one behind it
				a, z = {at.line, open + 1}, {at.line, i}
				if around {
					a.col, z.col = open, i + 1
					for z.col < len(line) && line[z.col] == ' ' do z.col += 1
				}
				return a, z, false, .Done
			}
			open = -1
		}
		return at, at, false, .Bad
	case '(', ')', 'b', '{', '}', 'B', '[', ']', '<', '>':
		pair := "()"
		switch r {
		case '{', '}', 'B': pair = "{}"
		case '[', ']': pair = "[]"
		case '<', '>': pair = "<>"
		}
		open := at
		if at.col >= len(line) || line[at.col] != pair[0] {
			if at.col < len(line) && line[at.col] == pair[1] do open, ok = scan_bracket(b, at, pair[1], pair[0], -1)
			else do open, ok = enclosing(b, at, pair)
			if !ok do return at, at, false, .Bad
		}
		for _ in 1 ..< p.n do if o, found := enclosing(b, open, pair); found do open = o
		close: Pos
		close, ok = scan_bracket(b, open, pair[0], pair[1], 1)
		if !ok do return at, at, false, .Bad
		if around do return open, {close.line, close.col + 1}, false, .Done
		a, z = {open.line, open.col + 1}, close
		// a block over several lines: the lines between the brackets
		if a.line < z.line && a.col == len(b.lines[a.line]) && z.col == len(indent_of(b, z.line)) {
			if a.line + 1 == z.line do return z, z, false, .Bad
			return {a.line + 1, 0}, {z.line - 1, len(b.lines[z.line - 1])}, true, .Done
		}
		return a, z, false, .Done
	case 'p':
		l0, l1 := at.line, at.line
		blank := blank_line(b, at.line)
		for l0 > 0 && blank_line(b, l0 - 1) == blank do l0 -= 1
		for l1 + 1 < len(b.lines) && blank_line(b, l1 + 1) == blank do l1 += 1
		if around do for l1 + 1 < len(b.lines) && blank_line(b, l1 + 1) != blank do l1 += 1
		return {l0, 0}, {l1, len(b.lines[l1])}, true, .Done
	}
	return at, at, false, .Bad
}

// The opening bracket around p.
@(private = "file")
enclosing :: proc(b: ^Buffer, p: Pos, pair: string) -> (Pos, bool) {
	depth := 0
	for l := p.line; l >= 0; l -= 1 {
		s := line_str(b, l)
		for c := (p.col if l == p.line else len(s)) - 1; c >= 0; c -= 1 {
			if s[c] == pair[1] do depth += 1
			if s[c] == pair[0] {
				if depth == 0 do return {l, c}, true
				depth -= 1
			}
		}
	}
	return p, false
}

// ---------------------------------------------------------------------------
// Registers and operators

@(private = "file")
reg_put :: proc(reg: rune, text: string, yanked: bool) {
	keep :: proc(reg: rune, text: string) {
		if old, ok := vim.regs[reg]; ok do delete(old)
		vim.regs[reg] = strings.clone(text)
	}
	if yanked && reg == 0 do keep('0', text)
	switch reg {
	case '_':
	case 0, '"', '+', '*':
		plat_set_clipboard_text(text)
		keep(0, text) // for when the clipboard is not ours to read
	case: keep(reg, text)
	}
}

@(private = "file")
reg_get :: proc(reg: rune) -> string {
	t := ""
	switch reg {
	case 0, '"', '+', '*':
		t = plat_get_clipboard_text()
		if t == "" do t = vim.regs[0] or_else ""
	case: t = vim.regs[reg] or_else ""
	}
	t, _ = strings.remove_all(t, "\r", context.temp_allocator)
	return strings.clone(t, context.temp_allocator)
}

@(private = "file")
cased :: proc(s: string, how: rune) -> string {
	switch how {
	case 'u': return strings.to_lower(s, context.temp_allocator)
	case 'U': return strings.to_upper(s, context.temp_allocator)
	}
	sb := strings.builder_make(context.temp_allocator)
	for r in s do strings.write_rune(&sb, unicode.to_lower(r) if unicode.is_upper(r) else unicode.to_upper(r))
	return strings.to_string(sb)
}

// op on a..z (z not included; whole lines a.line..z.line with `lines`). Operators: d c y > < u U ~ and '/' (comment).
@(private = "file")
operate :: proc(b: ^Buffer, op: rune, a, z: Pos, lines: bool, reg: rune, count, undo_from: int) {
	a, z := a, z
	cur := b.cur
	if lines do a, z = {a.line, 0}, {z.line, len(b.lines[z.line])}
	switch op {
	case 'y', 'd', 'c':
		t := text_range(b, a, z)
		if lines do t = strings.concatenate({t, "\n"}, context.temp_allocator)
		if t != "" do reg_put(reg, t, op == 'y')
		switch {
		case op == 'y':
			if lines do go(b, {a.line, min(cur.col, len(b.lines[a.line]))} if a.line < cur.line else cur, false)
			else do go(b, a, false)
		case op == 'c':
			if lines do a.col = len(indent_of(b, a.line))
			insert_start(b, replace(b, a, z, ""), 1, undo_from)
		case lines:
			b.anchor, b.cur = a, z
			delete_line(b)
			go(b, first_text(b, b.cur.line), false)
		case: go(b, replace(b, a, z, ""), false)
		}
	case '>', '<':
		for _ in 0 ..< count {
			b.anchor, b.cur = {a.line, 0}, {z.line, len(b.lines[z.line])}
			shift_lines(b, op == '<')
		}
		go(b, first_text(b, a.line), false)
	case 'u', 'U', '~':
		replace(b, a, z, cased(text_range(b, a, z), op))
		go(b, cur if lines else a, false)
	case '/':
		b.anchor, b.cur = {a.line, 0}, {z.line, len(b.lines[z.line])}
		toggle_comment(b)
		go(b, first_text(b, a.line), false)
	}
}

@(private = "file")
put :: proc(b: ^Buffer, text: string, before: bool, count: int) {
	if text == "" do return
	t := strings.repeat(text, count, context.temp_allocator)
	l := b.cur.line
	if strings.has_suffix(text, "\n") {
		if before {
			replace(b, {l, 0}, {l, 0}, t)
			go(b, first_text(b, l), false)
		} else {
			replace(b, {l, len(b.lines[l])}, {l, len(b.lines[l])}, strings.concatenate({"\n", t[:len(t) - 1]}, context.temp_allocator))
			go(b, first_text(b, l + 1), false)
		}
		return
	}
	at := b.cur
	if !before && len(b.lines[l]) > 0 do at = next_col(b, at)
	end := replace(b, at, at, t)
	go(b, prev_col(b, end) if end.line == at.line else at, false)
}

// ---------------------------------------------------------------------------
// Commands

// Runs k if it is a whole command. More: keys are missing. Bad: there is no such command.
vim_exec :: proc(b: ^Buffer, k: []rune) -> Vim_Status {
	p := Parse{k = k, n = 1}
	undo_from := len(b.undo)
	reg: rune
	if len(k) > 0 && k[0] == '"' {
		if len(k) < 2 do return .More
		reg = unicode.to_lower(k[1])
		p.i = 2
	}
	take_count(&p)
	r, ok := take(&p)
	if !ok do return .More
	at := vim_cursor(b)
	vis := visual()
	change := false // "." can run it again
	if !vim.replaying do vim.ins_dot = false
	defer if change && !vim.replaying do vim_keep(b, k)
	sel_a, sel_z := vim_range(b)
	sel_lines := vim.mode == .Visual_Line

	// operators
	op: rune
	switch r {
	case 'd', 'c', 'y', '>', '<': op = r
	case 'g':
		if p.i >= len(k) do return .More
		switch k[p.i] {
		case 'u', 'U', '~': op = k[p.i]
		case 'c': op = '/'
		}
		if op != 0 do p.i += 1
	case 'x', 'X', 's', 'S', 'D', 'C', 'Y', 'u', 'U', '~', 'R':
		if vis do switch r { // the short forms of visual mode
		case 'x': op = 'd'
		case 's': op = 'c'
		case 'u', 'U', '~': op = r
		case 'X', 'D': op, sel_lines = 'd', true
		case 'S', 'C', 'R': op, sel_lines = 'c', true
		case 'Y': op, sel_lines = 'y', true
		}
	}
	if op != 0 && vis {
		if op == '>' || op == '<' || op == '/' do sel_lines = true
		if sel_lines && vim.mode != .Visual_Line && sel_z.col == 0 && sel_z.line > sel_a.line do sel_z.line -= 1
		if op != 'y' && !vim.replaying {
			vim.dot_lines, vim.dot_line = sel_z.line - sel_a.line + 1, sel_lines
			vim.dot_chars = utf8.rune_count(text_range(b, {sel_z.line, sel_a.col if sel_a.line == sel_z.line else 0}, sel_z))
			vim_keep(b, k, visual = true)
		}
		vim.mode = .Normal
		b.cur, b.anchor = at, at
		operate(b, op, sel_a, sel_z, sel_lines, reg, p.n, undo_from)
		return .Done
	}
	if op != 0 {
		took := p.i
		take_count(&p)
		next, more := take(&p)
		if !more do return .More
		change = op != 'y'
		same := next == r || (r == 'g' && next == rune(k[took - 1])) // dd, >>, guu, gcc
		if op == '/' do same = next == 'c'
		if same {
			last := at.line + p.n - 1
			if last >= len(b.lines) do last = len(b.lines) - 1
			operate(b, op, {at.line, 0}, {last, 0}, true, reg, 1, undo_from)
			return .Done
		}
		if next == 'i' || next == 'a' {
			a, z, lines, st := object(b, &p, next == 'a', at)
			if st == .Done do operate(b, op, a, z, lines, reg, 1, undo_from)
			else do change = false
			return st
		}
		// "cw" changes to the end of the word, not up to the next one
		if op == 'c' && (next == 'w' || next == 'W') && class(b, at, next == 'W') != 0 {
			z := at
			for i in 0 ..< p.n do z = run_end(b, z, next == 'W', i > 0)
			operate(b, op, at, next_col(b, z), false, reg, 1, undo_from)
			return .Done
		}
		m, st := motion(b, &p, next, at, true)
		if st != .Done {
			change = false
			return st
		}
		a, z := order(at, m.to)
		if m.word && z.line > a.line && blank_before(b, z) do z = {z.line - 1, len(b.lines[z.line - 1])}
		else if m.inclusive && z.col < len(b.lines[z.line]) do z = next_col(b, z)
		else if !m.lines && !m.inclusive && z.col == 0 && z.line > a.line { // "d}": not the start of the next line
			z = {z.line - 1, len(b.lines[z.line - 1])}
			if a.col <= len(indent_of(b, a.line)) do m.lines = true
		}
		operate(b, op, a, z, m.lines, reg, 1, undo_from)
		return .Done
	}

	// text objects select
	if vis && (r == 'i' || r == 'a') {
		a, z, lines, st := object(b, &p, r == 'a', at)
		if st != .Done do return st
		if lines do vim.mode, z = .Visual_Line, {z.line, 0}
		else do z = prev_col(b, z)
		if !lt(z, a) do set_visual(b, a, z)
		return .Done
	}

	line := b.cur.line
	switch r {
	case 'v', 'V':
		want := Vim_Mode.Visual if r == 'v' else .Visual_Line
		if vim.mode == want {
			vim.mode = .Normal
			go(b, on_char(b, at), false)
			return .Done
		}
		if !vis do set_visual(b, at, at)
		vim.mode = want
	case 'o', 'O':
		if vis {
			an := vim_anchor(b)
			set_visual(b, at, an)
			return .Done
		}
		change = true
		if r == 'o' do newline_below(b)
		else do newline_above(b)
		insert_start(b, b.cur, p.n, undo_from)
		vim.ins_lines = true
	case 'i', 'I', 'a', 'A':
		if vis { // I and A: before and behind the selection
			vim.mode = .Normal
			insert_start(b, sel_a if r == 'I' else sel_z, p.n, undo_from)
			return .Done
		}
		change = true
		to := at
		switch r {
		case 'I': to = first_text(b, line)
		case 'a': if at.col < len(b.lines[line]) do to = next_col(b, at)
		case 'A': to.col = len(b.lines[line])
		}
		insert_start(b, to, p.n, undo_from)
	case 'x', 'X', 's':
		change = true
		a, z := at, at
		if r == 'X' do for _ in 0 ..< p.n do if a.col > 0 do a = prev_col(b, a)
		if r != 'X' do for _ in 0 ..< p.n do if z.col < len(b.lines[line]) do z = next_col(b, z)
		operate(b, 'c' if r == 's' else 'd', a, z, false, reg, 1, undo_from)
	case 'D', 'C':
		change = true
		l := min(line + p.n - 1, len(b.lines) - 1)
		operate(b, unicode.to_lower(r), at, {l, len(b.lines[l])}, false, reg, 1, undo_from)
	case 'S', 'Y':
		change = r == 'S'
		operate(b, 'c' if r == 'S' else 'y', at, {min(line + p.n - 1, len(b.lines) - 1), 0}, true, reg, 1, undo_from)
	case 'r':
		c, more := take(&p)
		if !more do return .More
		change = !vis
		if c == '+' && kev.key == K_RETURN do c = '\n'
		a, z := at, at
		if vis do a, z = sel_a, sel_z
		else do for _ in 0 ..< p.n {
			if z.col >= len(b.lines[line]) do return .Bad
			z = next_col(b, z)
		}
		sb := strings.builder_make(context.temp_allocator)
		for x in text_range(b, a, z) do strings.write_rune(&sb, '\n' if x == '\n' else c)
		end := replace(b, a, z, "\n" if c == '\n' && !vis else strings.to_string(sb))
		vim.mode = .Normal
		go(b, a if vis else (end if c == '\n' else prev_col(b, end)), false)
	case '~':
		change = true
		z := at
		for _ in 0 ..< p.n do if z.col < len(b.lines[line]) do z = next_col(b, z)
		go(b, replace(b, at, z, cased(text_range(b, at, z), '~')), false)
	case 'J':
		change = !vis
		vim.mode = .Normal
		if vis do b.anchor, b.cur = sel_a, sel_z
		if !vis do for _ in 0 ..< max(p.n - 1, 1) {
			b.anchor = b.cur
			join_lines(b)
		}
		else {
			join_lines(b)
			go(b, sel_a, false)
		}
	case 'p', 'P':
		t := reg_get(reg)
		if !vis {
			change = true
			put(b, t, r == 'P', p.n)
			return .Done
		}
		if t == "" do return .Bad
		old := text_range(b, sel_a, sel_z)
		if sel_lines do old, t = strings.concatenate({old, "\n"}, context.temp_allocator), strings.trim_suffix(t, "\n")
		else if strings.has_suffix(t, "\n") do t = strings.concatenate({"\n", t}, context.temp_allocator)
		vim.mode = .Normal
		replace(b, sel_a, sel_z, t)
		go(b, sel_a, false)
		if r == 'p' do reg_put(0, old, false) // P keeps what was copied
	case 'u', 'r' & 0x1f:
		for _ in 0 ..< p.n do undo(b, redo = r != 'u')
		ensure_visible(b)
	case '.':
		if len(vim.dot) == 0 do return .Bad
		vim_repeat(b, p.n if p.counted else 0)
	case '/', '?':
		vim.mode = .Normal
		b.cur, b.anchor = at, at
		start_input(b, .Find)
		vim.searching, vim.search_back = true, r == '?'
	case ':':
		range := ""
		if vis do range = fmt.tprintf("%d,%d", sel_a.line + 1, (sel_z.line if sel_z.col > 0 || sel_z.line == sel_a.line || sel_lines else sel_z.line - 1) + 1)
		vim.mode = .Normal
		b.cur, b.anchor = at, at
		prompt_open(":w  :q  :e ファイル  :%s/前/後/g  :行番号", 0xe7c5, range, vim_ex)
	case 'e' & 0x1f: b.scroll_y = min(b.scroll_y + f32(p.n), f32(max(row_count(b) - 1, 0)))
	case 'y' & 0x1f: b.scroll_y = max(b.scroll_y - f32(p.n), 0)
	case 'o' & 0x1f: nav_back()
	case 'z':
		c, more := take(&p)
		if !more do return .More
		row := f32(row_of(b, b.cur))
		switch c {
		case 'z', '.': b.scroll_y = max(row - rows() / 2 + 1, 0)
		case 't': b.scroll_y = row
		case 'b': b.scroll_y = max(row - rows() + 2, 0)
		case 'a': toggle_fold_line(b, line)
		case 'c': fold_here(b)
		case 'o': unfold_here(b)
		case 'M': fold_all(b); ensure_visible(b)
		case 'R': unfold_all(b)
		case: return .Bad
		}
	case 'Z':
		c, more := take(&p)
		if !more do return .More
		if c == 'Z' do vim_ex("wq")
		else if c == 'Q' do vim_ex("q!")
		else do return .Bad
	case '[', ']':
		c, more := take(&p)
		if !more do return .More
		d := 1 if r == ']' else -1
		switch c {
		case 'd': goto_diag(b, d)
		case 'c': goto_change(b, d)
		case: return .Bad
		}
		vim_sync(b)
	case 'w' & 0x1f:
		c, more := take(&p)
		if !more do return .More
		switch c {
		case 'v': split_right()
		case 's': split_down()
		case 'h', 'h' & 0x1f: focus_dir(-1, 0)
		case 'l', 'l' & 0x1f: focus_dir(1, 0)
		case 'k', 'k' & 0x1f: focus_dir(0, -1)
		case 'j', 'j' & 0x1f: focus_dir(0, 1)
		case 'w', 'w' & 0x1f: focus_pane((pane_i + 1) % pane_count())
		case 'q', 'c': vim_ex("q")
		case: return .Bad
		}
	case 'g':
		// what the language server knows; the rest of "g" are motions
		c, more := take(&p)
		if !more do return .More
		switch c {
		case 'd': if !lsp_definition(b, at) do no_server()
		case 'A': if !lsp_references(b, at) do no_server()
		case 'h': app.hover_pos = at; lsp_hover(b, at)
		case '.': if !lsp_code_actions(b) do no_server()
		case 't': cycle_tab(1)
		case 'T': cycle_tab(-1)
		case 'r':
			n, last := take(&p)
			if !last do return .More
			if n != 'n' do return .Bad
			start_input(b, .Rename)
		case:
			p.i -= 1
			return vim_move(b, &p, r, at)
		}
	case 'K': app.hover_pos = at; lsp_hover(b, at)
	case: return vim_move(b, &p, r, at)
	}
	return .Done
}

// End of the word z is in, or of the next one.
@(private = "file")
run_end :: proc(b: ^Buffer, z: Pos, big, further: bool) -> Pos {
	if further do return word_end(b, z, big)
	z := z
	for {
		q := next_col(b, z)
		if q.line != z.line || q.col >= len(b.lines[z.line]) || class(b, q, big) != class(b, z, big) do return z
		z = q
	}
}

@(private = "file")
blank_before :: proc(b: ^Buffer, p: Pos) -> bool {return p.col <= len(indent_of(b, p.line))}

@(private = "file")
vim_move :: proc(b: ^Buffer, p: ^Parse, r: rune, at: Pos) -> Vim_Status {
	m, st := motion(b, p, r, at, false)
	if st != .Done do return st
	if m.jump do push_nav()
	want := b.want_x
	if visual() do set_visual(b, vim_anchor(b), m.to)
	else {
		clear(&b.extra)
		go(b, m.to, false)
	}
	b.want_x = want if m.vertical else (1e9 if m.to_end else -1)
	return .Done
}

// Keeps a change for ".".
@(private = "file")
vim_keep :: proc(b: ^Buffer, k: []rune, visual := false) {
	keep := slice.clone(k, context.temp_allocator)
	clear(&vim.dot)
	append(&vim.dot, ..keep)
	if !visual do vim.dot_lines = 0
	delete(vim.dot_text)
	vim.dot_text = ""
	vim.ins_dot = true
}

@(private = "file")
vim_repeat :: proc(b: ^Buffer, count: int) {
	vim.replaying = true
	defer vim.replaying = false
	if vim.dot_lines > 0 { // the same amount of text from the cursor on
		z := Pos{min(b.cur.line + vim.dot_lines - 1, len(b.lines) - 1), 0}
		if vim.dot_lines == 1 do z.col = b.cur.col
		for _ in 0 ..< vim.dot_chars do if z.col < len(b.lines[z.line]) do z = next_col(b, z)
		vim.mode = .Visual_Line if vim.dot_line else .Visual
		b.anchor, b.cur = b.cur, z
	}
	// a count given to "." replaces the one of the command
	k := vim.dot[:]
	if count > 0 {
		i := 2 if k[0] == '"' else 0
		j := i
		for j < len(k) && k[j] >= '1' && k[j] <= '9' do for j < len(k) && k[j] >= '0' && k[j] <= '9' do j += 1
		n := make([dynamic]rune, context.temp_allocator)
		append(&n, ..k[:i])
		for c in fmt.tprint(count) do append(&n, c)
		append(&n, ..k[j:])
		k = n[:]
	}
	vim_exec(b, k)
	if vim.mode == .Insert {
		b.cur = replace(b, b.cur, b.cur, vim.dot_text)
		vim_insert_end(b)
	}
}

// ---------------------------------------------------------------------------
// ":" commands

vim_ex :: proc(q: string) {
	b := cur_buf()
	s := strings.trim_space(q)
	if s == "" do return
	// a range: %  12  3,8  .  $
	l0, l1, ranged := 0, 0, false
	if b != nil {
		l0, l1 = b.cur.line, b.cur.line
		addr :: proc(b: ^Buffer, s: string) -> (l, n: int) {
			if strings.has_prefix(s, ".") do return b.cur.line, 1
			if strings.has_prefix(s, "$") do return len(b.lines) - 1, 1
			for n < len(s) && s[n] >= '0' && s[n] <= '9' do n += 1
			v, _ := strconv.parse_int(s[:n])
			return clamp(v - 1, 0, len(b.lines) - 1), n
		}
		if s[0] == '%' do l0, l1, ranged, s = 0, len(b.lines) - 1, true, s[1:]
		else if l, n := addr(b, s); n > 0 {
			l0, l1, ranged, s = l, l, true, s[n:]
			if strings.has_prefix(s, ",") {
				l1, n = addr(b, s[1:])
				s = s[1 + n:]
			}
			if l1 < l0 do l0, l1 = l1, l0
		}
	}
	s = strings.trim_space(s)
	if s == "" {
		if ranged {
			push_nav()
			go(b, first_text(b, l1), false)
			scroll_center(b, b.cur)
		}
		return
	}
	if len(s) > 1 && s[0] == 's' && !is_word_byte(s[1]) && s[1] != ' ' {
		if b != nil do vim_substitute(b, s[1:], l0, l1)
		return
	}
	name, rest := s, ""
	if i := strings.index_byte(s, ' '); i > 0 do name, rest = s[:i], strings.trim_space(s[i:])
	if rest == "" && ex_plain(name) do return
	switch name {
	case "e", "edit", "tabe", "tabedit", "vs", "vsp", "vsplit", "sp", "split":
		if strings.has_prefix(name, "vs") do split_right()
		if strings.has_prefix(name, "sp") do split_down()
		if rest == "" do return
		p := rest
		if strings.has_prefix(p, "~/") do p = pj(os.get_env("HOME", context.temp_allocator), p[2:])
		if !strings.has_prefix(p, "/") do p = pj(project_root, p)
		open_file(p)
	case "w", "write": toast("別の名前で保存するには Ctrl+Shift+S を使ってください")
	case "d", "delete":
		if b == nil do return
		n := len(b.undo)
		operate(b, 'd', {l0, 0}, {l1, 0}, true, 0, 1, n)
		vim_group(b, n)
	case: toast(fmt.tprintf("このコマンドはありません: %s", name))
	}
}

@(private = "file")
ex_plain :: proc(name: string) -> bool {
	switch name {
	case "w": if b := cur_buf(); b != nil do save(b)
	case "wa": for b in all_bufs() do if b.dirty do save(b)
	case "q":
		if len(app.bufs) == 0 do app.running = false
		else do close_tab(app.active)
	case "q!":
		if len(app.bufs) == 0 do app.running = false
		else {
			app.close_armed = cur_tab()
			close_tab(app.active)
		}
	case "wq", "x": ex_write_quit()
	case "qa": app.running = false
	case "wqa":
		for b in all_bufs() do if b.dirty do finish_save(b)
		app.running = false
	case "bn": cycle_tab(1)
	case "bp": cycle_tab(-1)
	case "noh": // matches are only shown while the find bar is open
	case: return false
	}
	return true
}

@(private = "file")
ex_write_quit :: proc() {
	if b := cur_buf(); b != nil && b.dirty {
		finish_save(b)
		if b.dirty do return // it could not be written
	}
	ex_plain("q")
}

// "/old/new/gi": old is a regular expression as in the find bar, $1 or \1 its parts.
@(private = "file")
vim_substitute :: proc(b: ^Buffer, s: string, l0, l1: int) {
	parts := make([dynamic]string, context.temp_allocator)
	cur := strings.builder_make(context.temp_allocator)
	sep := s[0]
	for i := 1; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			i += 1
			c := s[i]
			if c == sep do strings.write_byte(&cur, sep)
			else if len(parts) == 1 && c >= '0' && c <= '9' do fmt.sbprintf(&cur, "$%c", c)
			else if len(parts) == 1 && c == 'n' do strings.write_byte(&cur, '\n')
			else {
				strings.write_byte(&cur, '\\')
				strings.write_byte(&cur, c)
			}
		} else if s[i] == sep && len(parts) < 2 {
			append(&parts, strings.clone(strings.to_string(cur), context.temp_allocator))
			strings.builder_reset(&cur)
		} else do strings.write_byte(&cur, s[i])
	}
	append(&parts, strings.to_string(cur))
	flags := parts[2] if len(parts) > 2 else ""
	with := parts[1] if len(parts) > 1 else ""
	keep := find_opt
	find_opt = {match_case = !strings.contains(flags, "i"), regex = true}
	defer find_opt = keep
	if _, ok := find_regex(parts[0]); !ok || parts[0] == "" {
		toast("検索する形が正しくありません")
		return
	}
	n, from := 0, len(b.undo)
	at := b.cur.line
	for l := l1; l >= l0; l -= 1 { // from the end: a replacement may add lines
		list := line_matches(line_str(b, l), parts[0])
		if !strings.contains(flags, "g") && len(list) > 1 do list = list[:1]
		#reverse for m in list {
			replace(b, {l, m.a}, {l, m.z}, strings.clone(expand_replacement(with, m), context.temp_allocator))
			if n == 0 do at = l
			n += 1
		}
	}
	vim_group(b, from)
	go(b, first_text(b, at), false)
	toast(fmt.tprintf("%d 件置換しました", n) if n > 0 else "見つかりません")
}
