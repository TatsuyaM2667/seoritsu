package main

// .editorconfig (editorconfig.org): how a project wants its files indented and saved.

import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"

// Does name match the pattern? * ** ? [ab] [!ab] {a,b} {1..9}
ec_match :: proc(pat, name: string) -> bool {
	left := 20000 // a pattern full of stars must not hang the editor
	return ec_try(pat, name, &left)
}

@(private = "file")
ec_try :: proc(pat, name: string, left: ^int) -> bool {
	left^ -= 1
	if left^ < 0 do return false
	p, n := pat, name
	for len(p) > 0 {
		switch p[0] {
		case '*':
			deep := strings.has_prefix(p, "**")
			rest := p[2 if deep else 1:]
			for i in 0 ..= len(n) {
				if ec_try(rest, n[i:], left) do return true
				if i < len(n) && n[i] == '/' && !deep do return false
			}
			return false
		case '?':
			if len(n) == 0 || n[0] == '/' do return false
		case '[':
			end := strings.index_byte(p, ']')
			if end < 2 do break // not a set: the character itself
			if len(n) == 0 || n[0] == '/' do return false
			set := p[1:end]
			not := set[0] == '!'
			if not do set = set[1:]
			hit := false
			for i := 0; i < len(set); i += 1 {
				if i + 2 < len(set) && set[i + 1] == '-' {
					if n[0] >= set[i] && n[0] <= set[i + 2] do hit = true
					i += 2
				} else if set[i] == n[0] do hit = true
			}
			if hit == not do return false
			p, n = p[end + 1:], n[1:]
			continue
		case '{':
			depth, end := 0, -1
			for c, i in p {
				if c == '{' do depth += 1
				if c == '}' {
					depth -= 1
					if depth == 0 {
						end = i
						break
					}
				}
			}
			if end < 0 do break
			body, rest := p[1:end], p[end + 1:]
			if dots := strings.index(body, ".."); dots > 0 {
				lo, ok0 := strconv.parse_int(body[:dots])
				hi, ok1 := strconv.parse_int(body[dots + 2:])
				if ok0 && ok1 {
					for i := len(n); i > 0; i -= 1 do if v, ok := strconv.parse_int(n[:i]); ok && v >= min(lo, hi) && v <= max(lo, hi) && ec_try(rest, n[i:], left) do return true
					return false
				}
			}
			from := 0
			depth = 0
			for i in 0 ..= len(body) {
				if i < len(body) && body[i] == '{' do depth += 1
				if i < len(body) && body[i] == '}' do depth -= 1
				if i == len(body) || (body[i] == ',' && depth == 0) {
					if ec_try(strings.concatenate({body[from:i], rest}, context.temp_allocator), n, left) do return true
					from = i + 1
				}
			}
			return false
		case '\\': if len(p) > 1 do p = p[1:]
		}
		if len(n) == 0 || (p[0] != '?' && p[0] != n[0]) do return false
		p, n = p[1:], n[1:]
	}
	return len(n) == 0
}

// Everything the .editorconfig files above path say about it; the nearest file and the last section win.
ec_props :: proc(path: string) -> map[string]string {
	out := make(map[string]string, context.temp_allocator)
	files := make([dynamic][2]string, context.temp_allocator) // folder, text
	for dir := filepath.dir(path); ; dir = filepath.dir(dir) {
		if data, err := os.read_entire_file(pj(dir, ".editorconfig"), context.temp_allocator); err == nil {
			append(&files, [2]string{dir, string(data)})
			root := false
			for l in strings.split_lines(string(data), context.temp_allocator) {
				if strings.has_prefix(strings.trim_space(l), "[") do break
				if k, v := ec_kv(l); k == "root" && v == "true" do root = true
			}
			if root do break
		}
		if dir == "/" || dir == "." || dir == "" do break
	}
	#reverse for f in files {
		on := false
		rel := strings.trim_prefix(path[len(f[0]):], "/")
		for l in strings.split_lines(f[1], context.temp_allocator) {
			t := strings.trim_space(l)
			if strings.has_prefix(t, "[") && strings.has_suffix(t, "]") {
				pat := t[1:len(t) - 1]
				// without a slash it is about the name alone, in any folder
				if strings.index_byte(pat, '/') < 0 do on = ec_match(pat, filepath.base(path))
				else do on = ec_match(strings.trim_prefix(pat, "/"), rel)
			} else if on do if k, v := ec_kv(t); k != "" do out[k] = v
		}
	}
	return out
}

@(private = "file")
ec_kv :: proc(l: string) -> (k, v: string) {
	t := strings.trim_space(l)
	i := strings.index_byte(t, '=')
	if i <= 0 || t[0] == '#' || t[0] == ';' do return
	return strings.to_lower(strings.trim_space(t[:i]), context.temp_allocator), strings.to_lower(strings.trim_space(t[i + 1:]), context.temp_allocator)
}

ec_apply :: proc(b: ^Buffer) {
	p := ec_props(b.path)
	switch p["indent_style"] or_else "" {
	case "tab": b.hard_tabs = true
	case "space": b.hard_tabs = false
	}
	size := p["indent_size"] or_else ""
	if size == "" || size == "tab" do size = p["tab_width"] or_else ""
	if n, ok := strconv.parse_int(size); ok && n > 0 && n <= 16 do b.tab_size = n
	switch p["end_of_line"] or_else "" { // written with the next save
	case "lf": b.crlf = false
	case "crlf": b.crlf = true
	}
	b.trim = (p["trim_trailing_whitespace"] or_else "") == "true"
	b.final_nl = (p["insert_final_newline"] or_else "") == "true"
}

// Right before a file is written; both changes can be undone.
ec_before_save :: proc(b: ^Buffer) {
	n := len(b.undo)
	if b.trim do trim_trailing(b)
	if last := len(b.lines) - 1; b.final_nl && len(b.lines[last]) > 0 {
		at := Pos{last, len(b.lines[last])}
		replace(b, at, at, "\n")
	}
	if len(b.undo) > n + 1 do for &e in b.undo[n:] do e.group = b.group
}
