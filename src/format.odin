package main

// Formatting, on save or by hand. The formatter is what Zed's settings name, else Prettier for the
// languages it knows, else the language server, else the language's usual tool. Tools get the text
// on stdin and print the result, so nothing on disk changes until the buffer is saved.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Formatter :: struct {
	name:    string,
	argv:    []string,
	lsp:     bool,
	problem: string, // there is one, but it can't run
}

PRETTIER_EXTS := []string{".js", ".mjs", ".cjs", ".jsx", ".ts", ".mts", ".cts", ".tsx", ".css", ".scss", ".less", ".html", ".vue", ".json", ".jsonc", ".json5", ".md", ".yaml", ".yml", ".graphql"}

// By extension; "{}" is the file's path. All read stdin and write stdout.
FORMAT_TOOLS := []struct {
	exts: string,
	argv: []string,
} {
	{".py .pyi", {"ruff", "format", "--stdin-filename", "{}", "-"}},
	{".rs", {"rustfmt", "--edition", "2021", "--emit", "stdout"}},
	{".go", {"gofmt"}},
	{".c .h .cpp .cc .cxx .hpp .hh .hxx", {"clang-format", "--assume-filename={}"}},
	{".zig .zon", {"zig", "fmt", "--stdin"}},
	{".odin", {"odinfmt", "-stdin"}},
	{".sh .bash", {"shfmt", "-filename", "{}"}},
	{".lua", {"stylua", "--stdin-filepath", "{}", "-"}},
	{".toml", {"taplo", "fmt", "-"}},
	{".nix", {"nixfmt"}},
}

lang_setting :: proc(b: ^Buffer, key: string) -> json.Value {
	if b.lang != nil do if v := obj(obj(obj(zed.settings, "languages"), b.lang.name), key); v != nil do return v
	return obj(zed.settings, key)
}

format_enabled :: proc() -> bool {
	switch pref_get("format") {
	case "on": return true
	case "off": return false
	}
	return zed.format_save
}

format_on_save :: proc(b: ^Buffer) -> bool {
	if !format_enabled() do return false
	if b.lang == nil do return true
	if s := str(obj(obj(obj(zed.settings, "languages"), b.lang.name), "format_on_save")); s != "" do return s != "off"
	switch b.lang.name { // Zed's defaults: saving must not restyle a whole old file
	case "C", "C++", "Markdown": return false
	}
	return true
}

format_toggle :: proc() {
	pref_set("format", "off" if format_enabled() else "on")
	toast("保存時の自動整形: オン" if format_enabled() else "保存時の自動整形: オフ")
}

prettier_js :: proc() -> string {
	for root in ([?]string{npm_dir(), pj(zed.data, "prettier")}) do if p := pj(root, "node_modules/prettier/bin/prettier.cjs"); os.exists(p) do return p
	return ""
}

formatter_for :: proc(b: ^Buffer) -> (f: Formatter, ok: bool) {
	ext := strings.to_lower(filepath.ext(b.path), context.temp_allocator)
	setting := lang_setting(b, "formatter")
	if list, is_list := setting.(json.Array); is_list { // several: the first one that formats
		setting = nil
		for v in list do if _, is_str := v.(json.String); is_str || obj(v, "external") != nil || obj(v, "language_server") != nil {
			setting = v
			break
		}
	}
	name := str(setting)
	if name == "none" do return
	if e := obj(setting, "external"); e != nil {
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, str(obj(e, "command")))
		args, _ := obj(e, "arguments").(json.Array)
		for a in args {
			s, _ := strings.replace_all(str(a), "{buffer_path}", b.path, context.temp_allocator)
			append(&argv, s)
		}
		return {name = argv[0], argv = argv[:]}, argv[0] != ""
	}
	only_lsp := name == "language_server" || obj(setting, "language_server") != nil
	if !only_lsp && slice.contains(PRETTIER_EXTS, ext) {
		if js, node := prettier_js(), node_exe(); js != "" && node != "" {
			f = {name = "Prettier", argv = slice.clone([]string{node, js, "--stdin-filepath", b.path}, context.temp_allocator)}
		} else if exe := find_app("prettier"); exe != "" {
			f = {name = "Prettier", argv = slice.clone([]string{exe, "--stdin-filepath", b.path}, context.temp_allocator)}
		}
		if f.name != "" {
			if cfg := prettier_code_config(b.path); cfg != "" && !project_trusted() {
				f.problem = fmt.tprintf("%s はプログラムを実行する設定なので整形しません (信頼できるなら「整形: このプロジェクトを信頼する」)", filepath.base(cfg))
			}
			return f, true
		}
	}
	if s := lsp_for(b); s != nil && s.ready && s.can_format do return {name = s.name, lsp = true}, true
	if only_lsp do return
	for t in FORMAT_TOOLS do if slice.contains(strings.fields(t.exts, context.temp_allocator), ext) {
		exe := tool_exe(t.argv[0])
		if exe == "" do return
		argv := make([]string, len(t.argv), context.temp_allocator)
		for a, i in t.argv do argv[i], _ = strings.replace_all(a, "{}", b.path, context.temp_allocator)
		argv[0] = exe
		return {name = t.argv[0], argv = argv}, true
	}
	return
}

// Prettier loads JavaScript that its configuration names: config files that are programs, shared
// configs and plugins. Returns such a config, looking where Prettier does (nearest folder first).
prettier_code_config :: proc(path: string) -> string {
	for dir := filepath.dir(path); ; dir = filepath.dir(dir) {
		for name in ([?]string{"package.json", "", "package.yaml", ".prettierrc", ".prettierrc.json", ".prettierrc.yaml", ".prettierrc.yml", ".prettierrc.json5", ".prettierrc.toml"}) {
			if name == "" { // the programs come before the static files, so none is missed
				for pre in ([?]string{".prettierrc.", "prettier.config."}) do for e in ([?]string{"js", "mjs", "cjs", "ts", "mts", "cts"}) {
					if p := pj(dir, strings.concatenate({pre, e}, context.temp_allocator)); os.exists(p) do return p
				}
				continue
			}
			p := pj(dir, name)
			data, err := os.read_entire_file(p, context.temp_allocator)
			if err != nil do continue
			s := strings.trim_space(string(data))
			if name == "package.json" {
				v, perr := json.parse(data, allocator = context.temp_allocator)
				if perr != .None do return p
				v = obj(v, "prettier")
				if v == nil do continue
				if _, shared := v.(json.String); shared || obj(v, "plugins") != nil || (obj(v, "overrides") != nil && strings.contains_any(s, "\\")) || (obj(v, "overrides") != nil && strings.contains(s, "plugins")) do return p
				return ""
			}
			if name == "package.yaml" {
				if strings.contains(s, "prettier") do return p
				continue
			}
			// a bare word names a shared config; "\" could spell "plugins" with escapes
			bare := !strings.contains_any(s, "{=") && !strings.contains(s, ": ") && !strings.contains(s, ":\n")
			if strings.contains(s, "plugins") || strings.contains(s, "\\") || (s != "" && bare) do return p
			return ""
		}
		if len(dir) <= 1 do return ""
	}
}

project_trusted :: proc() -> bool {
	return project_root != "" && slice.contains(strings.split_lines(pref_get("trusted"), context.temp_allocator), project_root)
}

project_trust :: proc() {
	if project_root == "" || project_trusted() do return
	pref_set("trusted", strings.trim_space(fmt.tprintf("%s\n%s", pref_get("trusted"), project_root)))
	toast("このプロジェクトの整形設定 (プログラムを含む) を使います")
}

@(private = "file") format_n: int

// Starts formatting; false = there is no formatter. With app.format_only the file isn't saved after it.
format_start :: proc(b: ^Buffer) -> bool {
	f, ok := formatter_for(b)
	if !ok do return false
	if f.problem != "" {
		toast(f.problem)
		return false
	}
	if f.lsp do return lsp_format(b)
	format_n += 1
	base := pj(state_dir(), fmt.tprintf("format-%d-%d", os.get_pid(), format_n))
	if os.write_entire_file(fmt.tprintf("%s.in", base), transmute([]u8)buffer_text(b), os.Permissions{.Read_User, .Write_User}) != nil do return false
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "/bin/sh", "-c", `exec "$@" <"$0.in" 2>"$0.err"`, base)
	append(&argv, ..f.argv)
	j := job_start("", argv[:], project_root if project_root != "" else filepath.dir(b.path), format_done)
	if j == nil {
		os.remove(fmt.tprintf("%s.in", base))
		return false
	}
	j.buf, j.version, j.tag = b, b.version, strings.clone(base)
	return true
}

@(private = "file")
format_done :: proc(ok: bool, out: string) {
	b, base := job_now.buf, job_now.tag
	err, _ := os.read_entire_file(fmt.tprintf("%s.err", base), context.temp_allocator)
	os.remove(fmt.tprintf("%s.in", base))
	os.remove(fmt.tprintf("%s.err", base))
	if !buffer_alive(b) do return
	only, saving := app.format_only[b], b in app.saving
	if !only && !saving do return // took too long: saved without it
	if ok && out != "" && job_now.version == b.version do apply_formatted(b, out)
	else if !ok do toast(fmt.tprintf("整形できませんでした: %s", job_error(string(err))))
	if only {
		delete_key(&app.format_only, b)
		if ok do toast("整形しました")
	}
	if saving do finish_save(b)
}

format_now :: proc(b: ^Buffer) {
	app.format_only[b] = true
	if format_start(b) do return
	delete_key(&app.format_only, b)
	if f, ok := formatter_for(b); ok && f.problem != "" do return
	if slice.contains(PRETTIER_EXTS, strings.to_lower(filepath.ext(b.path), context.temp_allocator)) {
		npm_install("Prettier をインストール中…", {"prettier"}, proc(ok: bool, out: string) {
			toast("Prettier を入れました。もう一度整形してください" if ok else job_error(out))
		})
	} else do toast("このファイルの整形ツールが見つかりません")
}

// Replaces only the lines that differ, as one undo step, so the caret and the view stay put.
apply_formatted :: proc(b: ^Buffer, out: string) {
	text, _ := strings.remove_all(out, "\r", context.temp_allocator)
	new := strings.split(text, "\n", context.temp_allocator)
	n, m := len(b.lines), len(new)
	head := 0
	for head < min(n, m) && line_str(b, head) == new[head] do head += 1
	if head == n && head == m do return
	tail := 0
	for tail < min(n, m) - head && line_str(b, n - 1 - tail) == new[m - 1 - tail] do tail += 1
	cur := b.cur
	// whole lines [head, n - tail) become new[head : m - tail]
	a, z := Pos{head, 0}, Pos{n - tail, 0}
	mid := strings.join(new[head:m - tail], "\n", context.temp_allocator)
	if tail > 0 {
		if m - tail > head do mid = strings.concatenate({mid, "\n"}, context.temp_allocator)
	} else {
		z = {n - 1, len(b.lines[n - 1])}
		if head > 0 { // take the line break before, there is none after
			a = {head - 1, len(b.lines[head - 1])}
			if m - tail > head do mid = strings.concatenate({"\n", mid}, context.temp_allocator)
		}
	}
	replace(b, a, z, mid)
	if cur.line >= n - tail do cur.line += m - n
	clear(&b.extra)
	b.cur = clamp_pos(b, cur)
	b.anchor = b.cur
}

format_menu :: proc() {
	b := cur_buf()
	how := "このファイルの整形ツールはありません"
	if b != nil do if f, ok := formatter_for(b); ok do how = strings.clone(fmt.tprintf("今すぐ整形 (%s)", filepath.base(f.name)), context.temp_allocator)
	@(static) label: string // the menu is drawn later
	delete(label)
	label = strings.clone(how)
	menu_open(app.mx, app.my, {
		{label = label, key = "Ctrl+Shift+I", run = proc() {if b := cur_buf(); b != nil do format_now(b)}},
		{label = "保存時の自動整形をオフにする" if format_enabled() else "保存時に自動で整形する", run = format_toggle, sep = true},
	})
}
