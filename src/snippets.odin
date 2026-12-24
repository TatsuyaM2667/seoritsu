package main

// Snippets: Zed's files (its config folder and extensions, VS Code's format), our own, and the ones
// language servers send. Tab goes from one place to fill in to the next; places with the same number
// are filled together (extra carets).

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Snippet :: struct {
	prefix, body, about: string,
}

Snip_Stop :: struct {
	n:    int, // $1, $2, …; 0 is the last one
	a, z: Pos,
}

Snip_Part :: struct {
	n, from, to: int, // bytes of the expanded text
}

snippet_files: map[string][]Snippet // by lower-case language name, read once

// Our own file for a language: ~/.local/share/seoritsu/snippets/python.json
@(private = "file")
snippet_path :: proc(lang: string) -> string {
	return pj(data_dir(), "snippets", strings.concatenate({strings.to_lower(lang, context.temp_allocator), ".json"}, context.temp_allocator))
}

@(private = "file")
snippets_read :: proc(path: string, out: ^[dynamic]Snippet) {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil do return
	v, perr := json.parse(data, .JSON5, allocator = context.temp_allocator)
	if perr != .None {
		toast(fmt.tprintf("読めません: %s", path))
		return
	}
	all, _ := v.(json.Object)
	names := make([dynamic]string, context.temp_allocator)
	for k in all do append(&names, k)
	slice.sort(names[:])
	joined :: proc(v: json.Value) -> string { // a string or a list of lines
		if a, ok := v.(json.Array); ok {
			ls := make([dynamic]string, context.temp_allocator)
			for x in a do append(&ls, str(x))
			return strings.join(ls[:], "\n", context.temp_allocator)
		}
		return str(v)
	}
	for k in names {
		s := all[k]
		body, about := joined(obj(s, "body")), joined(obj(s, "description"))
		if body == "" do continue
		prefixes := strings.split_lines(joined(obj(s, "prefix")), context.temp_allocator)
		for p in prefixes do if p != "" do append(out, Snippet{strings.clone(p), strings.clone(body), strings.clone(about if about != "" else k)})
	}
}

snippets_for :: proc(b: ^Buffer) -> []Snippet {
	name := strings.to_lower(b.lang.name if b.lang != nil else "plain text", context.temp_allocator)
	if s, ok := snippet_files[name]; ok do return s
	out: [dynamic]Snippet
	file := strings.concatenate({name, ".json"}, context.temp_allocator)
	snippets_read(snippet_path(name), &out)
	for f in ([?]string{file, "snippets.json"}) do snippets_read(pj(zed.config, "snippets", f), &out)
	for root in ([?]string{pj(zed.data, "extensions/installed"), ext_root()}) {
		ents, _ := os.read_all_directory_by_path(root, context.temp_allocator)
		for e in ents do snippets_read(pj(e.fullpath, "snippets", file), &out)
	}
	snippet_files[strings.clone(name)] = out[:]
	return out[:]
}

// A snippet file was saved, or an extension came or went: read again when needed.
snippets_forget :: proc() {
	for k, list in snippet_files {
		for s in list {delete(s.prefix); delete(s.body); delete(s.about)}
		delete(list)
		delete(k)
	}
	clear(&snippet_files)
}

snippets_edit :: proc() {
	b := cur_buf()
	if b == nil do for x in all_bufs() do b = x // from the settings tab: the file opened last
	if b == nil || b.lang == nil {
		toast("先に、その言語のファイルを開いてください")
		return
	}
	p := snippet_path(b.lang.name)
	if !os.exists(p) {
		os.make_directory_all(filepath.dir(p))
		_ = os.write_entire_file(p, transmute([]u8)string(`// prefix を入力して候補から選ぶと body が入ります。$1, $2 … は Tab で順に移る場所、$0 は最後の場所です。
{
  "例": {
    "prefix": "rei",
    "body": ["${1:名前} = ${2:値}", "$0"],
    "description": "書き方の例"
  }
}
`))
	}
	open_file(p)
}

// Entries of the completion list that start like the typed word.
snippet_items :: proc(b: ^Buffer, list: ^[dynamic]Completion_Item) {
	a, _ := word_at(b, b.cur)
	if a.line != b.cur.line || a.col >= b.cur.col do return
	typed := strings.to_lower(string(b.lines[b.cur.line][a.col:b.cur.col]), context.temp_allocator)
	at := 0
	for s in snippets_for(b) do if strings.has_prefix(strings.to_lower(s.prefix, context.temp_allocator), typed) {
		label := strings.clone(s.prefix)
		inject_at(list, at, Completion_Item{label = label, detail = strings.clone(s.about), insert = strings.clone(s.body), filter = label, sort = label, snippet = true})
		at += 1
	}
}

// $1  ${1:text}  ${1|a,b|}  $0  $TM_FILENAME  ${VAR:text}  \$
snippet_parse :: proc(body: string, vars: proc(name: string) -> string) -> (text: string, parts: []Snip_Part) {
	sb := strings.builder_make(context.temp_allocator)
	ps := make([dynamic]Snip_Part, context.temp_allocator)
	walk :: proc(s: string, i: int, inner: bool, sb: ^strings.Builder, ps: ^[dynamic]Snip_Part, vars: proc(name: string) -> string) -> int {
		i := i
		for i < len(s) {
			c := s[i]
			if c == '\\' && i + 1 < len(s) && strings.index_byte("$}\\", s[i + 1]) >= 0 {
				strings.write_byte(sb, s[i + 1])
				i += 2
				continue
			}
			if inner && c == '}' do return i + 1
			if c != '$' || i + 1 >= len(s) {
				strings.write_byte(sb, c)
				i += 1
				continue
			}
			brace := s[i + 1] == '{'
			from := i + (2 if brace else 1)
			j := from
			digits := j < len(s) && s[j] >= '0' && s[j] <= '9'
			for j < len(s) && ((s[j] >= '0' && s[j] <= '9') || (!digits && (s[j] == '_' || (s[j] >= 'A' && s[j] <= 'Z') || (s[j] >= 'a' && s[j] <= 'z')))) do j += 1
			if j == from { // a lone $
				strings.write_byte(sb, c)
				i += 1
				continue
			}
			n := -1
			if digits {
				n = 0
				for k in from ..< min(j, from + 4) do n = n * 10 + int(s[k] - '0')
			}
			start, slot := strings.builder_len(sb^), len(ps)
			if digits do append(ps, Snip_Part{n, start, start})
			val := vars(s[from:j]) if !digits && vars != nil else ""
			strings.write_string(sb, val)
			i = j
			if brace {
				switch {
				case i < len(s) && s[i] == ':':
					if val != "" { // the default isn't needed
						skip := strings.builder_make(context.temp_allocator)
						none := make([dynamic]Snip_Part, context.temp_allocator)
						i = walk(s, i + 1, true, &skip, &none, vars)
					} else do i = walk(s, i + 1, true, sb, ps, vars)
				case i < len(s) && s[i] == '|': // choices: the first one
					e := strings.index(s[i:], "|}")
					if e < 0 do return len(s)
					opts := s[i + 1:i + e]
					if k := strings.index_byte(opts, ','); k >= 0 do opts = opts[:k]
					strings.write_string(sb, opts)
					i += e + 2
				case: // "}" or a /regex/ transform, which is left out
					e := strings.index_byte(s[i:], '}')
					i = i + e + 1 if e >= 0 else len(s)
				}
			}
			if digits && strings.builder_len(sb^) == start do for p in ps[:slot] do if p.n == n && p.to > p.from { // again: the same text
				strings.write_string(sb, strings.clone(strings.to_string(sb^)[p.from:p.to], context.temp_allocator))
				break
			}
			if digits do ps[slot].to = strings.builder_len(sb^)
		}
		return i
	}
	walk(body, 0, false, &sb, &ps, vars)
	return strings.to_string(sb), ps[:]
}

@(private = "file")
snippet_var :: proc(name: string) -> string {
	b := cur_buf()
	if b == nil do return ""
	switch name {
	case "TM_FILENAME": return filepath.base(b.path)
	case "TM_FILENAME_BASE": return filepath.stem(b.path)
	case "TM_FILEPATH": return b.path
	case "TM_DIRECTORY": return filepath.dir(b.path)
	case "TM_LINE_NUMBER": return fmt.tprint(b.cur.line + 1)
	case "CLIPBOARD": return plat_get_clipboard_text()
	}
	return ""
}

// Puts a snippet in place of a..z and the caret(s) at its first stop.
snippet_insert :: proc(b: ^Buffer, a, z: Pos, body: string) {
	clear(&b.snip)
	// lines after the first get the indentation of this one, tabs become the file's own
	t := body
	if !b.hard_tabs do t, _ = strings.replace_all(t, "\t", indent_unit(b), context.temp_allocator)
	ind := indent_of(b, a.line)
	t, _ = strings.replace_all(t, "\n", strings.concatenate({"\n", ind[:min(len(ind), a.col)]}, context.temp_allocator), context.temp_allocator)
	text, parts := snippet_parse(t, snippet_var)
	end := replace(b, a, z, text)
	b.cur, b.anchor = end, end
	last := false
	for p in parts {
		append(&b.snip, Snip_Stop{p.n, advance(a, text[:p.from]), advance(a, text[:p.to])})
		if p.n == 0 do last = true
	}
	if len(b.snip) == 0 {
		ensure_visible(b)
		return
	}
	if !last do append(&b.snip, Snip_Stop{0, end, end})
	b.snip_n = -1
	snippet_next(b, 1)
}

// Tab / Shift+Tab. False: the caret isn't in a snippet (any more), the key means what it always does.
snippet_next :: proc(b: ^Buffer, dir: int) -> bool {
	if len(b.snip) == 0 do return false
	if b.snip_n >= 0 {
		inside := false
		for s in b.snip do if s.n == b.snip_n && !lt(b.cur, s.a) && !lt(s.z, b.cur) do inside = true
		if !inside {
			clear(&b.snip)
			return false
		}
	}
	key :: proc(n: int) -> int {return n if n > 0 else max(int)} // $0 comes last
	best := -1
	for s in b.snip {
		if dir > 0 && (b.snip_n < 0 || key(s.n) > key(b.snip_n)) && (best < 0 || key(s.n) < key(best)) do best = s.n
		if dir < 0 && key(s.n) < key(b.snip_n) && (best < 0 || key(s.n) > key(best)) do best = s.n
	}
	if best < 0 do return dir < 0 // already at the first one
	b.snip_n = best
	clear(&b.extra)
	first := true
	for s in b.snip do if s.n == best {
		if first do b.anchor, b.cur = s.a, s.z
		else do append(&b.extra, [2]Pos{s.a, s.z})
		first = false
	}
	if best == 0 do clear(&b.snip)
	b.want_x = -1
	ensure_visible(b)
	return true
}

// Called for every edit: the stops move with the text. What is typed at the edge of the current stop belongs to it.
snippet_edit :: proc(b: ^Buffer, a, z, e: Pos) {
	key :: proc(n: int) -> int {return n if n > 0 else max(int)}
	for &s in b.snip {
		here, before := s.n == b.snip_n, key(s.n) < key(b.snip_n)
		if !(s.a == a && (here || before)) do s.a = shift_pos(s.a, a, z, e)
		if !(s.z == a && before) do s.z = shift_pos(s.z, a, z, e)
	}
}
