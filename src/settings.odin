package main

// Settings as a tab with buttons. The values come from Zed's settings.json; what is changed here is kept
// in our own file (~/.local/state/seoritsu/settings, `name=value` lines) and wins. Zed's file is never written.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

Setting :: struct {
	section:     string, // a header above it
	name:        string, // in our file, "" = saved elsewhere
	label, hint: string,
	on:          ^bool,
	num:         ^i32,
	lo, hi:      i32,
	value:       proc() -> string, // shown on a button that runs `run`
	run:         proc(),
}

SETTINGS := [?]Setting {
	{section = "表示", name = "font_size", label = "文字の大きさ", hint = "コードの文字", num = &zed.font_size, lo = 8, hi = 48},
	{name = "ui_font_size", label = "画面の文字の大きさ", hint = "メニューやパネルの文字", num = &zed.ui_font_size, lo = 10, hi = 28},
	{label = "テーマ", hint = "拡張機能から増やせます", value = proc() -> string {t := pref_get("theme"); return t if t != "" else "Seoritsu (標準)"}, run = theme_picker},
	{name = "soft_wrap", label = "長い行を折り返す", hint = "Alt+Z でも切り替え", on = &app.wrap},
	{name = "minimap", label = "ミニマップ", hint = "右端にファイル全体の縮図", on = &app.minimap},
	{name = "sticky_scroll", label = "今いるブロックの見出しを上に固定", hint = "関数やクラスの始まりの行を見失わない", on = &app.sticky},
	{name = "color_swatches", label = "色コードに色の見本を付ける", hint = "#ff8800 や rgb(…) の下に線で表示", on = &app.swatches},
	{name = "inline_diagnostics", label = "エラーを行の横に表示", on = &zed.inline_diag},
	{name = "inlay_hints", label = "型や引数名のヒント", hint = "言語サーバーが対応しているとき", on = &zed.inlay_hints},
	{section = "編集", name = "autosave", label = "自動保存", hint = "ウィンドウを離れたときと終了時", on = &zed.autosave},
	{name = "vim_mode", label = "vim モード", hint = "キーボードだけで編集。i で入力、Esc で戻る", on = &vim.on},
	{label = "保存時に自動整形", value = proc() -> string {return "オン" if format_enabled() else "オフ"}, run = format_toggle},
	{label = "GitHub Copilot", hint = "灰色の文字で続きを提案", value = proc() -> string {return "オン" if copilot_on() else "オフ"}, run = proc() {if copilot_on() do copilot_disable(); else do copilot_login()}},
	{section = "git", name = "inline_blame", label = "今の行を誰がいつ変えたかを行末に表示", on = &app.blame},
	{section = "ツール", label = "AI パネルの AI", value = proc() -> string {return AI_INFO[ai.kind].title}, run = ai_choose},
	{label = "外部ターミナル", value = proc() -> string {t := filepath_base(terminal_app()); return t if t != "" else "なし"}, run = choose_terminal},
	{label = "キーの割り当て", value = proc() -> string {return "変更"}, run = keymap_picker},
	{label = "この言語のスニペット", hint = "開いているファイルの言語", value = proc() -> string {return "編集"}, run = snippets_edit},
}

@(private = "file")
settings_path :: proc() -> string {return pj(state_dir(), "settings")}

// The values without our own file: Zed's settings.json over its defaults.
settings_defaults :: proc() {
	zed.font_size, zed.ui_font_size = 15, 14
	zed.autosave, zed.inline_diag, zed.inlay_hints = false, true, false
	app.wrap, app.minimap, app.sticky, app.blame, app.swatches, vim.on = false, false, true, true, true, false
	s := zed.settings
	if f, ok := obj(s, "buffer_font_size").(json.Float); ok do zed.font_size = i32(f)
	if f, ok := obj(s, "ui_font_size").(json.Float); ok do zed.ui_font_size = i32(f)
	if a := obj(s, "autosave"); a != nil do zed.autosave = str(a) != "off"
	if b, ok := obj(obj(obj(s, "diagnostics"), "inline"), "enabled").(json.Boolean); ok do zed.inline_diag = b
	if b, ok := obj(obj(s, "inlay_hints"), "enabled").(json.Boolean); ok do zed.inlay_hints = b
	if b, ok := obj(obj(s, "sticky_scroll"), "enabled").(json.Boolean); ok do app.sticky = b
	if b, ok := obj(obj(obj(s, "git"), "inline_blame"), "enabled").(json.Boolean); ok do app.blame = b
	if b, ok := obj(s, "vim_mode").(json.Boolean); ok do vim.on = b
	switch str(obj(s, "soft_wrap")) {
	case "editor_width", "bounded", "preferred_line_length": app.wrap = true
	}
}

// Our own file: name -> value.
@(private = "file")
settings_own :: proc() -> map[string]string {
	out := make(map[string]string, context.temp_allocator)
	data, _ := os.read_entire_file(settings_path(), context.temp_allocator)
	for l in strings.split_lines(string(data), context.temp_allocator) {
		if i := strings.index_byte(l, '='); i > 0 do out[l[:i]] = l[i + 1:]
	}
	return out
}

settings_load :: proc() {
	settings_defaults()
	own := settings_own()
	for s in SETTINGS do if v, ok := own[s.name]; ok && s.name != "" {
		if s.on != nil do s.on^ = v == "on"
		if n, is_num := strconv.parse_int(v); is_num && s.num != nil do s.num^ = clamp(i32(n), s.lo, s.hi)
	}
}

// Writes the changed value next to the ones that were changed before.
settings_set :: proc(s: Setting) {
	own := settings_own()
	own[s.name] = ("on" if s.on^ else "off") if s.on != nil else fmt.tprint(s.num^)
	sb := strings.builder_make(context.temp_allocator)
	for o in SETTINGS do if v, ok := own[o.name]; ok && o.name != "" do fmt.sbprintf(&sb, "%s=%s\n", o.name, v)
	pref_set("settings", strings.to_string(sb))
	settings_applied()
}

setting_toggle :: proc(name: string) {
	for s in SETTINGS do if s.name == name && s.on != nil {
		s.on^ = !s.on^
		settings_set(s)
		toast(fmt.tprintf("%s: %s", s.label, "オン" if s.on^ else "オフ"))
	}
}

@(private = "file")
settings_applied :: proc() {
	for b in all_bufs() {
		if !zed.inlay_hints {
			for h in b.hints do delete(h.label)
			clear(&b.hints)
		}
		b.toks_due = ticks_ms() // hints are asked for together with the tokens
	}
	blame.buf = nil
}

settings_open :: proc() {view_open(.Settings, "設定")}

draw_settings :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	small := app.ui - i32(S)
	w := min(r.w - 48 * S, 720 * S)
	x := r.x + (r.w - w) / 2
	y := r.y + 12 * S - v.scroll
	button :: proc(right, y: f32, label: string, r: Rect, arg: int, run: proc(), strong := false) -> f32 {
		S := app.S
		small := app.ui - i32(S)
		w := max(f32(text_width(label, small, true)) + 20 * S, 32 * S)
		br := Rect{right - w, y, w, 28 * S}
		if strong do rrect(br, 6 * S, col("element.selected"))
		if contains(br, app.mx, app.my) do rrect(br, 6 * S, col("element.hover"))
		rrect(br, 6 * S, col("border"), max(S, 1))
		text(br.x + (w - f32(text_width(label, small, true))) / 2, baseline(br, small), label, small, col("text"))
		click_area(br, r, run, arg)
		return w
	}
	for s, i in SETTINGS {
		if s.section != "" {
			text(x, y + 30 * S, s.section, app.ui + 2 * i32(S), col("text.accent"))
			y += 42 * S
		}
		row := Rect{x, y, w, 50 * S}
		right := x + w - 12 * S
		by := y + 11 * S
		rrect({row.x, row.y, row.w, row.h - 4 * S}, 6 * S, col("panel.background"))
		switch {
		case s.on != nil: // a switch
			sw := Rect{right - 40 * S, y + 13 * S, 40 * S, 20 * S}
			rrect(sw, 10 * S, col("accent") if s.on^ else col("element.selected"))
			rrect({sw.x + (22 * S if s.on^ else 2 * S), sw.y + 2 * S, 16 * S, 16 * S}, 8 * S, col("text"))
			click_area({row.x, row.y, row.w, row.h - 4 * S}, r, proc() {s := SETTINGS[ui_arg]; s.on^ = !s.on^; settings_set(s)}, i)
			right = sw.x
		case s.num != nil:
			right -= button(right, by, "＋", r, i, proc() {s := SETTINGS[ui_arg]; s.num^ = min(s.num^ + 1, s.hi); settings_set(s)})
			n := fmt.tprint(s.num^)
			text(right - 20 * S - f32(text_width(n, app.ui, true)) / 2, baseline({0, by, 0, 28 * S}, app.ui), n, app.ui, col("text"))
			right -= 40 * S
			right -= button(right, by, "−", r, i, proc() {s := SETTINGS[ui_arg]; s.num^ = max(s.num^ - 1, s.lo); settings_set(s)})
		case:
			right -= button(right, by, s.value(), r, i, proc() {SETTINGS[ui_arg].run()}, true)
		}
		set_clip({x, max(y, r.y), right - x - 8 * S, min(y + row.h, r.y + r.h) - max(y, r.y)}) // long texts stop before the button
		text(x + 14 * S, y + (20 if s.hint != "" else 28) * S, s.label, app.ui, col("text"))
		text(x + 14 * S, y + 38 * S, s.hint, small, col("text.muted"))
		set_clip(r)
		y += row.h
	}
	y += 14 * S
	for l in ai_wrap("ここでの変更は Seoritsu だけに効きます。Zed の設定ファイルは変わりません。", w, small, true) {
		text(x, y + 14 * S, l, small, col("text.muted"))
		y += 19 * S
	}
	y += 8 * S
	button(x + w, y, "Zed の設定に合わせ直す", r, 0, proc() {
		pref_set("settings", "")
		settings_defaults()
		settings_applied()
		toast("Zed の settings.json の値に戻しました")
	})
	v.height = y + 44 * S + v.scroll - r.y
}
