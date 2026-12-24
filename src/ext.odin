package main

// Extensions panel: Zed's registry (languages, grammars, themes). They are installed in our own
// folder, never in Zed's; the ones Zed installed are used too. An extension's own code (extension.wasm)
// needs Zed itself and is not run: it mostly downloads language servers, see NODE_SERVERS for ours.
// Plus the color themes that extensions bring.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

Ext :: struct {
	id, name, version, desc: string,
	usable:                  bool, // brings something this editor can use
	downloads:               int,
}

ext: struct {
	list:   [dynamic]Ext,
	query:  string,
	note:   string, // instead of the list
	loaded: bool,
}
@(private = "file") ext_top: f32
EXT_ROW :: 58
EXT_LOADING :: "拡張機能を検索中…"

ext_root :: proc() -> string {return pj(data_dir(), "extensions")}

// "ours" / "zed" / "" and the installed version
ext_installed :: proc(id: string) -> (owner, version: string) {
	for d, i in ([2]string{ext_root(), pj(zed.data, "extensions/installed")}) {
		data, err := os.read_entire_file(pj(d, id, "extension.toml"), context.temp_allocator)
		if err != nil do continue
		for l in strings.split_lines(string(data), context.temp_allocator) {
			if strings.has_prefix(strings.trim_space(l), "[") do break
			if k, v := toml_kv(strings.trim_space(l)); k == "version" do version = strings.trim(v, "\"' ")
		}
		return "ours" if i == 0 else "zed", version
	}
	return "", ""
}

ext_valid_id :: proc(id: string) -> bool {
	for c in id do if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_') do return false
	return id != "" && id[0] != '-'
}

ext_toggle :: proc() {
	if app.panel_on && app.panel_mode == .Extensions {
		app.panel_mode = .Files
		return
	}
	app.panel_on, app.panel_mode, app.panel_scroll, app.panel_sel = true, .Extensions, 0, 0
	if !ext.loaded do ext_search("")
}

ext_search_prompt :: proc() {
	prompt_open("拡張機能を検索 (空なら人気順)", 0xf002, ext.query, proc(q: string) {ext_search(strings.trim_space(q))})
}

ext_search :: proc(query: string) {
	if job_running(EXT_LOADING) do return
	old := ext.query
	ext.query = strings.clone(query)
	delete(old)
	ext.loaded = true
	app.panel_scroll = 0
	enc := uri(ext.query)[len("file://"):]
	enc, _ = strings.replace_all(enc, "/", "%2F", context.temp_allocator)
	url := fmt.tprintf("https://api.zed.dev/extensions?max_schema_version=1&filter=%s", enc)
	job_start(EXT_LOADING, {"curl", "-fsSL", "--proto", "=https", "--max-time", "30", url}, "", proc(ok: bool, out: string) {
		if ok do ext_parse(out)
		else {
			ext_clear()
			ext.note = strings.clone("拡張機能の一覧を取得できませんでした")
			ext.loaded = false
		}
	})
}

@(private = "file")
ext_clear :: proc() {
	for e in ext.list {delete(e.id); delete(e.name); delete(e.version); delete(e.desc)}
	clear(&ext.list)
	delete(ext.note)
	ext.note = ""
}

ext_parse :: proc(body: string) {
	ext_clear()
	v, _ := json.parse(transmute([]u8)body, parse_integers = true, allocator = context.temp_allocator)
	data, _ := obj(v, "data").(json.Array)
	for e in data {
		id, version := str(obj(e, "id")), str(obj(e, "version"))
		if !ext_valid_id(id) || !ext_valid_version(version) do continue
		provides, _ := obj(e, "provides").(json.Array)
		usable := len(provides) == 0 // old entries don't say
		for p in provides do switch str(p) {
		case "languages", "grammars", "themes", "language-servers": usable = true
		}
		desc, _ := strings.replace_all(str(obj(e, "description")), "\n", " ", context.temp_allocator)
		append(&ext.list, Ext{strings.clone(id), strings.clone(str(obj(e, "name"))), strings.clone(version), strings.clone(desc), usable, num(obj(e, "download_count"))})
	}
	slice.stable_sort_by(ext.list[:], proc(a, b: Ext) -> bool {return a.downloads > b.downloads})
	if len(ext.list) == 0 do ext.note = strings.clone("見つかりません")
}

@(private = "file")
ext_valid_version :: proc(v: string) -> bool {
	s, _ := strings.replace_all(v, ".", "", context.temp_allocator)
	s, _ = strings.replace_all(s, "+", "", context.temp_allocator)
	return ext_valid_id(s)
}

// Downloaded and unpacked beside its final place, then moved there: never half an extension.
EXT_FETCH :: `set -e
rm -rf "$1.new"; mkdir -p "$1.new/x"
curl -fsSL --proto =https --proto-redir =https --max-time 180 --max-filesize 200000000 -o "$1.new/a.tar.gz" "$2"
tar -xzf "$1.new/a.tar.gz" -C "$1.new/x"
[ -f "$1.new/x/extension.toml" ]
rm -rf "$1.old"; if [ -e "$1" ]; then mv "$1" "$1.old"; fi
mv "$1.new/x" "$1"; rm -rf "$1.new" "$1.old"`

ext_install :: proc(e: Ext) {
	dir := pj(ext_root(), e.id)
	os.make_directory_all(ext_root())
	url := fmt.tprintf("https://api.zed.dev/extensions/%s/%s/download", e.id, e.version)
	j := job_start(fmt.tprintf("%s を追加中…", e.name), {"/bin/sh", "-c", EXT_FETCH, "sh", dir, url}, "", proc(ok: bool, out: string) {
		if !ok {
			toast(fmt.tprintf("追加できませんでした: %s", job_error(out)))
			return
		}
		langs_reload()
		ext_added(job_now.tag)
	})
	if j != nil do j.tag = strings.clone(e.id)
}

// What the user can do with it now.
@(private = "file")
ext_added :: proc(id: string) {
	for t in theme_list() do if t.ext == id {
		theme_picker()
		return
	}
	for name, owner in zed.server_ext do if owner == id && !server_found(name) {
		if server_package(name) != "" do server_install(name)
		else do toast(fmt.tprintf("追加しました。言語サーバー %s は PATH に入れると使えます", name))
		return
	}
	toast("追加しました")
}

ext_remove :: proc(id: string) {
	if owner, _ := ext_installed(id); owner != "ours" do return
	if move_to_trash(pj(ext_root(), id)) do toast("外しました (ゴミ箱から戻せます)")
	langs_reload()
}

ext_click :: proc(x, y: f32) {
	if y < ext_top do return
	app.panel_sel = int((y - ext_top + app.panel_scroll) / (EXT_ROW * app.S))
}

// The button of a row; which row is under the mouse.
@(private = "file")
ext_action :: proc() {
	i := int((app.my - ext_top + app.panel_scroll) / (EXT_ROW * app.S))
	if i < 0 || i >= len(ext.list) do return
	e := ext.list[i]
	owner, version := ext_installed(e.id)
	if owner == "ours" && version == e.version do ext_remove(e.id)
	else do ext_install(e)
}

draw_extensions :: proc() {
	S := app.S
	r := app.panel
	small := app.ui - i32(S)
	x, w := r.x + 8 * S, r.w - 16 * S
	y := r.y + PANEL_TOP * S + 2 * S
	field := Rect{x, y, w, 30 * S}
	rrect(field, 6 * S, col("element.hover") if contains(field, app.mx, app.my) else col("editor.background"))
	rrect(field, 6 * S, col("border"), max(S, 1))
	draw_glyph_c(x + 10 * S, baseline(field, small), 0xf002, small, col("text.muted"))
	text(x + 30 * S, baseline(field, small), ext.query if ext.query != "" else "拡張機能を検索…", small, col("text") if ext.query != "" else col("text.placeholder"))
	append(&status_buttons, Ui_Button{field, ext_search_prompt, 0})
	y += 36 * S
	ui_button(x, y, "テーマを選ぶ…", theme_picker, w = w, icon = 0xf1fc)
	y += 36 * S
	ext_top = y
	if len(ext.list) == 0 {
		panel_note(y, EXT_LOADING if job_running(EXT_LOADING) else ext.note, col("text.muted"))
		return
	}
	area := Rect{r.x, y, r.w - 1, r.y + r.h - y}
	rh := EXT_ROW * S
	app.panel_scroll = clamp(app.panel_scroll, 0, max(f32(len(ext.list)) * rh - area.h, 0))
	set_clip(area)
	for e, i in ext.list {
		ry := y + f32(i) * rh - app.panel_scroll
		if ry + rh < y do continue
		if ry > r.y + r.h do break
		row := Rect{r.x + 4 * S, ry + 1, r.w - 8 * S, rh - 2}
		over := contains(area, app.mx, app.my) && contains(row, app.mx, app.my)
		if over do rrect(row, 5 * S, col("element.hover"))
		owner, version := ext_installed(e.id)
		label := "追加"
		switch {
		case owner == "ours": label = "外す" if version == e.version else "更新"
		case owner == "zed": label = "Zed で導入済み"
		case !e.usable: label = "未対応"
		}
		plain := owner == "zed" || !e.usable && owner == "" // no button
		bw := f32(text_width(label, small, true)) + 16 * S
		br := Rect{row.x + row.w - bw - 6 * S, ry + 6 * S, bw, 22 * S}
		if !plain {
			rrect(br, 5 * S, col("element.selected") if contains(br, app.mx, app.my) else col("element.hover"))
			vis := Rect{br.x, max(br.y, area.y), br.w, br.y + br.h - max(br.y, area.y)}
			if vis.h > 0 do append(&status_buttons, Ui_Button{vis, ext_action, 0})
		}
		text(br.x + 8 * S, baseline(br, small), label, small, col("text.muted") if plain else col("text"))
		set_clip({area.x, area.y, br.x - area.x - 6 * S, area.h})
		text(row.x + 8 * S, ry + 22 * S, e.name, app.ui, col("text"))
		set_clip({area.x, area.y, area.w - 10 * S, area.h})
		text(row.x + 8 * S, ry + 43 * S, e.desc, small, col("text.muted"))
		set_clip(area)
	}
	reset_clip()
}

// ---------------------------------------------------------------------------
// Themes

Theme_Ref :: struct {
	name, file, ext: string,
	dark:            bool,
}

theme_list :: proc() -> []Theme_Ref {
	out := make([dynamic]Theme_Ref, context.temp_allocator)
	add :: proc(out: ^[dynamic]Theme_Ref, dir, id: string) {
		files, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
		for f in files do if strings.has_suffix(f.name, ".json") {
			data, err := os.read_entire_file(f.fullpath, context.temp_allocator)
			if err != nil do continue
			v, _ := json.parse(data, .JSON5, parse_integers = false, allocator = context.temp_allocator)
			themes, _ := obj(v, "themes").(json.Array)
			for t in themes do if n := str(obj(t, "name")); n != "" do append(out, Theme_Ref{n, f.fullpath, id, str(obj(t, "appearance")) != "light"})
		}
	}
	for root in ([2]string{ext_root(), pj(zed.data, "extensions/installed")}) {
		exts, _ := os.read_all_directory_by_path(root, context.temp_allocator)
		for e in exts do add(&out, pj(e.fullpath, "themes"), strings.clone(e.name, context.temp_allocator))
	}
	add(&out, pj(zed.config, "themes"), "")
	return out[:]
}

theme_picker :: proc() {
	items := make([dynamic]Pick)
	cur := pref_get("theme")
	append(&items, Pick{label = strings.clone("Seoritsu (標準)"), detail = strings.clone("使用中" if cur == "" else ""), path = strings.clone("")})
	for t in theme_list() {
		append(&items, Pick{label = strings.clone(t.name), detail = strings.clone("使用中" if t.name == cur else "ダーク" if t.dark else "ライト"), path = strings.clone(t.name)})
	}
	picker_open(.Theme, "テーマを選ぶ…", items)
}

theme_set :: proc(name: string) {
	pref_set("theme", name)
	theme_load()
}

// The surfaces that let the desktop through: a theme's color, but never more solid than our own look.
SURFACES := []string {
	"background", "title_bar.background", "tab_bar.background", "status_bar.background", "toolbar.background",
	"tab.inactive_background", "tab.active_background", "panel.background", "editor.background", "editor.gutter.background",
}

// Our look with Zed's overrides, or the chosen theme alone (the overrides belong to Zed's theme).
theme_load :: proc() {
	theme_defaults()
	name := pref_get("theme")
	for t in theme_list() do if name != "" && t.name == name {
		data, err := os.read_entire_file(t.file, context.temp_allocator)
		if err != nil do break
		v, _ := json.parse(data, .JSON5, parse_integers = false, allocator = context.temp_allocator)
		themes, _ := obj(v, "themes").(json.Array)
		for th in themes do if str(obj(th, "name")) == name {
			style, _ := obj(th, "style").(json.Object)
			alpha: [32]u8
			for k, i in SURFACES do alpha[i] = theme[k].a
			if c, ok := parse_color(str(style["editor.foreground"])); ok {
				for s in ([?]Style{.Text, .Variable, .Punct}) do syntax[s] = c
			}
			apply_style(style)
			for k, i in SURFACES {
				c := theme[k]
				c.a = min(c.a, alpha[i])
				theme[k] = c
			}
			theme["accent"] = theme["text.accent"]
			return
		}
	}
	if ov, ok := obj(zed.settings, "experimental.theme_overrides").(json.Object); ok do apply_style(ov)
}
