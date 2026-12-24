package main

// Commands and key bindings. One table drives both the keyboard and the command
// palette (Ctrl+Shift+P), so every command is reachable and shows its shortcut.

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Cmd :: struct {
	name:     string,
	key:      u32, // 0 = palette only
	mods:     Mods,
	run:      proc(b: ^Buffer),
	need_buf: bool,
}

K_F12 :: 0xffc9
K_F2_ :: 0xffbf
K_F7 :: 0xffc4
K_F8 :: 0xffc5
K_F4 :: 0xffc1
K_F9 :: 0xffc6
K_F11 :: 0xffc8

// key event being handled (each_caret callbacks can't capture it)
kev: Ev

COMMANDS := [?]Cmd {
	// files / view
	{"ファイルを開く", 'p', {.Ctrl}, proc(b: ^Buffer) {
		if project_root == "" do open_file_prompt()
		else do open_files_picker()
	}, false},
	{"ファイルを開く (パスを入力)", 0, {}, proc(b: ^Buffer) {open_file_prompt()}, false},
	{"新しいウィンドウ", 'n', {.Ctrl, .Shift}, proc(b: ^Buffer) {new_window()}, false},
	{"このフォルダを新しいウィンドウで開く", 0, {}, proc(b: ^Buffer) {if project_root != "" do new_window(project_root)}, false},
	{"コマンドパレット", 'p', {.Ctrl, .Shift}, proc(b: ^Buffer) {open_palette()}, false},
	{"プロジェクト内を検索", 'f', {.Ctrl, .Shift}, proc(b: ^Buffer) {open_search()}, false},
	{"プロジェクト内を置換", 'h', {.Ctrl, .Shift}, proc(b: ^Buffer) {open_search()}, false},
	{"保存", 's', {.Ctrl}, proc(b: ^Buffer) {save(b)}, true},
	{"すべて保存", 's', {.Ctrl, .Alt}, proc(b: ^Buffer) {for x in all_bufs() do if x.dirty do save(x)}, false},
	{"右に分割", '\\', {.Ctrl}, proc(b: ^Buffer) {split_right()}, false},
	{"下に分割", '|', {.Ctrl, .Shift}, proc(b: ^Buffer) {split_down()}, false},
	{"ペインを閉じる", 0, {}, proc(b: ^Buffer) {close_pane()}, false},
	{"右のペインへ", K_RIGHT, {.Ctrl, .Alt}, proc(b: ^Buffer) {focus_dir(1, 0)}, false},
	{"左のペインへ", K_LEFT, {.Ctrl, .Alt}, proc(b: ^Buffer) {focus_dir(-1, 0)}, false},
	{"上のペインへ", K_UP, {.Ctrl, .Alt, .Shift}, proc(b: ^Buffer) {focus_dir(0, -1)}, false},
	{"下のペインへ", K_DOWN, {.Ctrl, .Alt, .Shift}, proc(b: ^Buffer) {focus_dir(0, 1)}, false},
	{"タブを閉じる", 'w', {.Ctrl}, proc(b: ^Buffer) {close_tab(app.active)}, false},
	{"次のタブ", K_TAB, {.Ctrl}, proc(b: ^Buffer) {cycle_tab(1)}, false},
	{"前のタブ", K_ISO_LEFT_TAB, {.Ctrl, .Shift}, proc(b: ^Buffer) {cycle_tab(-1)}, false},
	{"プロジェクトパネルの表示切替", 'b', {.Ctrl}, proc(b: ^Buffer) {app.panel_on = !app.panel_on; app.panel_focus = false}, false},
	{"アウトラインの表示切替", 'b', {.Ctrl, .Shift}, proc(b: ^Buffer) {outline_toggle()}, false},
	{"git パネルの表示切替", 'g', {.Ctrl, .Shift}, proc(b: ^Buffer) {git_panel_toggle()}, false},
	{"AIパネルの表示切替", 'a', {.Ctrl, .Alt}, proc(b: ^Buffer) {ai_toggle()}, false},
	{"AI: 質問する", 'i', {.Ctrl, .Alt}, proc(b: ^Buffer) {ai_show(); ai_prompt()}, false},
	{"AI: 停止", 0, {}, proc(b: ^Buffer) {ai_stop()}, false},
	{"AI: 直前の変更を元に戻す", 0, {}, proc(b: ^Buffer) {ai_undo_edits()}, false},
	{"AI: 新しい会話", 0, {}, proc(b: ^Buffer) {ai_new()}, false},
	{"AI: 使う AI を選ぶ", 0, {}, proc(b: ^Buffer) {ai_choose()}, false},
	{"プロジェクトパネルにフォーカス", 'e', {.Ctrl, .Shift}, proc(b: ^Buffer) {term.focus = false; panel_focus_toggle()}, false},
	{"ターミナルの表示切替", '`', {.Ctrl}, proc(b: ^Buffer) {term_toggle()}, false},
	{"新しいターミナル", '~', {.Ctrl, .Shift}, proc(b: ^Buffer) {term_new()}, false},
	{"次のターミナル", 0, {}, proc(b: ^Buffer) {term_cycle(1)}, false},
	{"ターミナルを終了", 0, {}, proc(b: ^Buffer) {if term.alive do term_exited()}, false},
	{"外部ターミナルを開く", 't', {.Ctrl, .Alt}, proc(b: ^Buffer) {open_terminal()}, false},
	{"ターミナルアプリを選ぶ", 0, {}, proc(b: ^Buffer) {choose_terminal()}, false},
	{"新しいファイル", 'n', {.Ctrl}, proc(b: ^Buffer) {new_file_prompt()}, false},
	{"フォルダを開く", 'o', {.Ctrl}, proc(b: ^Buffer) {open_folder_prompt()}, false},
	{"最近のプロジェクト", 'o', {.Ctrl, .Alt}, proc(b: ^Buffer) {recent_picker()}, false},
	{"名前を付けて保存", 's', {.Ctrl, .Shift}, proc(b: ^Buffer) {save_as_prompt(b)}, true},
	{"閉じたタブを開き直す", 't', {.Ctrl, .Shift}, proc(b: ^Buffer) {reopen_closed()}, false},
	{"すべてのタブを閉じる", 0, {}, proc(b: ^Buffer) {close_tabs(proc(i: int) -> bool {return true})}, false},
	{"ブランチを切り替え", 0, {}, proc(b: ^Buffer) {branch_picker()}, false},
	{"git: コミット", 0, {}, proc(b: ^Buffer) {git_commit_prompt()}, false},
	{"git: コミットしてプッシュ", 0, {}, proc(b: ^Buffer) {git_commit(push = true)}, false},
	{"git: プッシュ", 0, {}, proc(b: ^Buffer) {git_push()}, false},
	{"git: プル", 0, {}, proc(b: ^Buffer) {git_pull()}, false},
	{"git: プルして統合 (マージ)", 0, {}, proc(b: ^Buffer) {git_pull(merge = true)}, false},
	{"git: リモートを確認 (フェッチ)", 0, {}, proc(b: ^Buffer) {git_fetch()}, false},
	{"git: 最後のコミットを取り消す", 0, {}, proc(b: ^Buffer) {git_undo_commit()}, false},
	{"git: リポジトリを作る", 0, {}, proc(b: ^Buffer) {if git_branch == "" do git_init(); else do toast("もう git リポジトリです")}, false},
	{"GitHub: ログイン", 0, {}, proc(b: ^Buffer) {gh_login()}, false},
	{"GitHub: リポジトリを作って公開", 0, {}, proc(b: ^Buffer) {if git_remote == "" do gh_publish_picker(); else do toast("もうリモートがあります")}, false},
	{"GitHub: リポジトリをクローン", 0, {}, proc(b: ^Buffer) {gh_clone_picker()}, false},
	{"GitHub: プルリクエストを作る", 0, {}, proc(b: ^Buffer) {gh_pull_request()}, false},
	{"GitHub: ブラウザで開く", 0, {}, proc(b: ^Buffer) {gh_open_web()}, false},
	{"git: この変更を元に戻す", 0, {}, proc(b: ^Buffer) {git_revert_hunk(b)}, true},
	{"git: 次の変更へ", K_F7, {}, proc(b: ^Buffer) {goto_change(b, 1)}, true},
	{"git: 前の変更へ", K_F7, {.Shift}, proc(b: ^Buffer) {goto_change(b, -1)}, true},
	{"git: 変更前を表示", 0, {}, proc(b: ^Buffer) {git_show_old(b)}, true},
	{"git: このファイルの差分", 'd', {.Ctrl, .Alt}, proc(b: ^Buffer) {diff_file(b.path)}, true},
	{"git: このファイルの履歴", 0, {}, proc(b: ^Buffer) {hist_open(b.path)}, true},
	{"git: コミットの履歴", 'h', {.Ctrl, .Alt}, proc(b: ^Buffer) {hist_open()}, false},
	{"git: 最後のコミットに加える (amend)", 0, {}, proc(b: ^Buffer) {git_amend()}, false},
	{"git: 変更を退避 (stash)", 0, {}, proc(b: ^Buffer) {git_stash()}, false},
	{"git: 退避した変更を戻す", 0, {}, proc(b: ^Buffer) {git_stash_pop()}, false},
	{"実行 (前と同じもの)", K_F5, {}, proc(b: ^Buffer) {if dbg.on do dbg_continue(); else do task_again()}, false},
	{"実行するものを選ぶ", K_F5, {.Shift}, proc(b: ^Buffer) {if dbg.on do dbg_stop(); else do task_picker()}, false},
	{"カーソルの所のテストを実行", K_F5, {.Ctrl}, proc(b: ^Buffer) {run_here(b)}, true},
	{"デバッグ: 開始 / 続ける", K_F4, {}, proc(b: ^Buffer) {dbg_start()}, false},
	{"デバッグ: 次の行へ", K_F10, {}, proc(b: ^Buffer) {dbg_over()}, false},
	{"デバッグ: 関数の中へ", K_F11, {}, proc(b: ^Buffer) {dbg_into()}, false},
	{"デバッグ: 関数の外へ", K_F11, {.Shift}, proc(b: ^Buffer) {dbg_outof()}, false},
	{"デバッグ: 一時停止", 0, {}, proc(b: ^Buffer) {dbg_pause()}, false},
	{"デバッグ: 終了", 0, {}, proc(b: ^Buffer) {dbg_stop()}, false},
	{"デバッグ: 式を計算", 0, {}, proc(b: ^Buffer) {dbg_eval_prompt()}, false},
	{"デバッグ: パネル", 0, {}, proc(b: ^Buffer) {dbg_toggle()}, false},
	{"ブレークポイントの切替", K_F9, {}, proc(b: ^Buffer) {break_toggle(b, b.cur.line)}, true},
	{"ブレークポイントの条件", 0, {}, proc(b: ^Buffer) {break_condition(b)}, true},
	{"競合: 次へ", 0, {}, proc(b: ^Buffer) {conflict_next(b)}, true},
	{"競合: こちらを使う", 0, {}, proc(b: ^Buffer) {conflict_take(b, b.cur.line, .Ours)}, true},
	{"競合: 相手を使う", 0, {}, proc(b: ^Buffer) {conflict_take(b, b.cur.line, .Theirs)}, true},
	{"競合: 両方を使う", 0, {}, proc(b: ^Buffer) {conflict_take(b, b.cur.line, .Both)}, true},
	{"保存の履歴", 0, {}, proc(b: ^Buffer) {saves_picker(b)}, true},
	{"GitHub: PR・Issue・Actions の一覧", 0, {}, proc(b: ^Buffer) {gh_view_open()}, false},
	{"GitHub: 新しい Issue", 0, {}, proc(b: ^Buffer) {if github_url(git_remote) != "" do gh_new_issue(); else do toast("GitHub のリポジトリではありません")}, false},
	{"キーの割り当てを変える", 0, {}, proc(b: ^Buffer) {keymap_picker()}, false},
	{"設定", ',', {.Ctrl}, proc(b: ^Buffer) {settings_open()}, false},
	{"プレビュー (Markdown / SVG)", 'v', {.Ctrl, .Shift}, proc(b: ^Buffer) {preview_open(b)}, true},
	{"この言語のスニペットを編集", 0, {}, proc(b: ^Buffer) {snippets_edit()}, true},
	{"見出しの固定表示の切替", 0, {}, proc(b: ^Buffer) {app.sticky = !app.sticky}, false},
	{"git: この行の blame", 0, {}, proc(b: ^Buffer) {git_blame_line(b)}, true},
	{"Copilot: 有効にする / ログイン", 0, {}, proc(b: ^Buffer) {copilot_login()}, false},
	{"Copilot: 無効にする", 0, {}, proc(b: ^Buffer) {copilot_disable()}, false},
	{"拡張機能", 'x', {.Ctrl, .Shift}, proc(b: ^Buffer) {ext_toggle()}, false},
	{"テーマを選ぶ", 0, {}, proc(b: ^Buffer) {theme_picker()}, false},
	{"ミニマップの表示切替", 'm', {.Ctrl, .Alt}, proc(b: ^Buffer) {app.minimap = !app.minimap}, false},
	{"折り返しの切替", 'z', {.Alt}, proc(b: ^Buffer) {app.wrap = !app.wrap; if b != nil do ensure_visible(b)}, false},
	{"折りたたむ", '{', {.Ctrl, .Shift}, proc(b: ^Buffer) {fold_here(b)}, true},
	{"展開する", '}', {.Ctrl, .Shift}, proc(b: ^Buffer) {unfold_here(b)}, true},
	{"すべて折りたたむ", 0, {}, proc(b: ^Buffer) {fold_all(b); ensure_visible(b)}, true},
	{"すべて展開する", 0, {}, proc(b: ^Buffer) {unfold_all(b)}, true},
	{"文字を大きく", '=', {.Ctrl}, proc(b: ^Buffer) {zed.font_size = min(zed.font_size + 1, 48)}, false},
	{"文字を大きく", '+', {.Ctrl, .Shift}, proc(b: ^Buffer) {zed.font_size = min(zed.font_size + 1, 48)}, false},
	{"文字を小さく", '-', {.Ctrl}, proc(b: ^Buffer) {zed.font_size = max(zed.font_size - 1, 8)}, false},
	{"戻る", K_LEFT, {.Alt}, proc(b: ^Buffer) {nav_back()}, false},
	{"進む", K_RIGHT, {.Alt}, proc(b: ^Buffer) {nav_forward()}, false},
	{"終了", 'q', {.Ctrl}, proc(b: ^Buffer) {app.running = false}, false},
	// editing
	{"元に戻す", 'z', {.Ctrl}, proc(b: ^Buffer) {clear(&b.extra); undo(b); ensure_visible(b)}, true},
	{"やり直し", 'z', {.Ctrl, .Shift}, proc(b: ^Buffer) {clear(&b.extra); undo(b, redo = true); ensure_visible(b)}, true},
	{"やり直し", 'y', {.Ctrl}, proc(b: ^Buffer) {clear(&b.extra); undo(b, redo = true); ensure_visible(b)}, true},
	{"すべて選択", 'a', {.Ctrl}, proc(b: ^Buffer) {
			clear(&b.extra)
			b.anchor = {}
			b.cur = {len(b.lines) - 1, len(b.lines[len(b.lines) - 1])}
		}, true},
	{"コピー", 'c', {.Ctrl}, proc(b: ^Buffer) {copy_sel(b, false)}, true},
	{"切り取り", 'x', {.Ctrl}, proc(b: ^Buffer) {copy_sel(b, true)}, true},
	{"貼り付け", 'v', {.Ctrl}, proc(b: ^Buffer) {paste(b)}, true},
	{"vim モードの切替", 0, {}, proc(b: ^Buffer) {setting_toggle("vim_mode")}, false},
	{"行コメントの切替", '/', {.Ctrl}, proc(b: ^Buffer) {each_caret(b, toggle_comment)}, true},
	{"行を削除", 'k', {.Ctrl, .Shift}, proc(b: ^Buffer) {each_caret(b, delete_line)}, true},
	{"行を複製", 'd', {.Ctrl, .Shift}, proc(b: ^Buffer) {each_caret(b, duplicate_line)}, true},
	{"行を選択", 'l', {.Ctrl}, proc(b: ^Buffer) {clear(&b.extra); select_line(b)}, true},
	{"下に行を挿入", K_RETURN, {.Ctrl}, proc(b: ^Buffer) {each_caret(b, newline_below)}, true},
	{"上に行を挿入", K_RETURN, {.Ctrl, .Shift}, proc(b: ^Buffer) {each_caret(b, newline_above)}, true},
	{"行を結合", 'j', {.Ctrl}, proc(b: ^Buffer) {clear(&b.extra); join_lines(b)}, true},
	{"インデント", ']', {.Ctrl}, proc(b: ^Buffer) {shift_lines(b, false)}, true},
	{"インデント解除", '[', {.Ctrl}, proc(b: ^Buffer) {shift_lines(b, true)}, true},
	{"対応する括弧へ移動", 'm', {.Ctrl}, proc(b: ^Buffer) {goto_bracket(b)}, true},
	{"選択範囲を広げる", K_RIGHT, {.Alt, .Shift}, proc(b: ^Buffer) {clear(&b.extra); expand_selection(b)}, true},
	{"選択範囲を狭める", K_LEFT, {.Alt, .Shift}, proc(b: ^Buffer) {clear(&b.extra); shrink_selection(b)}, true},
	{"行を並べ替え", 0, {}, proc(b: ^Buffer) {clear(&b.extra); sort_lines(b)}, true},
	{"大文字に変換", 0, {}, proc(b: ^Buffer) {clear(&b.extra); change_case(b, true)}, true},
	{"小文字に変換", 0, {}, proc(b: ^Buffer) {clear(&b.extra); change_case(b, false)}, true},
	{"行を上へ移動", K_UP, {.Alt}, proc(b: ^Buffer) {move_lines(b, -1)}, true},
	{"行を下へ移動", K_DOWN, {.Alt}, proc(b: ^Buffer) {move_lines(b, 1)}, true},
	{"次の一致もカーソルで選択", 'd', {.Ctrl}, proc(b: ^Buffer) {add_next_occurrence(b)}, true},
	{"すべての一致をカーソルで選択", 'l', {.Ctrl, .Shift}, proc(b: ^Buffer) {select_all_occurrences(b)}, true},
	{"上にカーソルを追加", K_UP, {.Ctrl, .Alt}, proc(b: ^Buffer) {add_caret_vertical(b, -1)}, true},
	{"下にカーソルを追加", K_DOWN, {.Ctrl, .Alt}, proc(b: ^Buffer) {add_caret_vertical(b, 1)}, true},
	{"フォーマット", 'i', {.Ctrl, .Shift}, proc(b: ^Buffer) {format_now(b)}, true},
	{"整形: 保存時の自動整形を切り替え", 0, {}, proc(b: ^Buffer) {format_toggle()}, false},
	{"整形: このプロジェクトを信頼する", 0, {}, proc(b: ^Buffer) {project_trust()}, false},
	{"行末の空白を削除", 0, {}, proc(b: ^Buffer) {trim_trailing(b)}, true},
	// search
	{"検索", 'f', {.Ctrl}, proc(b: ^Buffer) {start_input(b, .Find)}, true},
	{"置換", 'h', {.Ctrl}, proc(b: ^Buffer) {start_input(b, .Replace)}, true},
	{"行へ移動", 'g', {.Ctrl}, proc(b: ^Buffer) {start_input(b, .Line)}, true},
	{"次を検索", K_F3, {}, proc(b: ^Buffer) {find_next(b, false)}, true},
	{"前を検索", K_F3, {.Shift}, proc(b: ^Buffer) {find_next(b, true)}, true},
	// language server
	{"定義へ移動", K_F12, {}, proc(b: ^Buffer) {if !lsp_definition(b, b.cur) do no_server()}, true},
	{"参照を検索", K_F12, {.Shift}, proc(b: ^Buffer) {if !lsp_references(b, b.cur) do no_server()}, true},
	{"シンボルの名前を変更", K_F2_, {}, proc(b: ^Buffer) {start_input(b, .Rename)}, true},
	{"コードアクション", '.', {.Ctrl}, proc(b: ^Buffer) {if !lsp_code_actions(b) do no_server()}, true},
	{"ファイル内のシンボル", 'o', {.Ctrl, .Shift}, proc(b: ^Buffer) {if !lsp_symbols(b) do no_server()}, true},
	{"プロジェクト内のシンボル", 't', {.Ctrl}, proc(b: ^Buffer) {picker_open(.Symbols, "プロジェクト内のシンボルを検索…", make([dynamic]Pick))}, false},
	{"診断の一覧", 'm', {.Ctrl, .Shift}, proc(b: ^Buffer) {diagnostics_picker(b)}, true},
	{"次の診断へ", K_F8, {}, proc(b: ^Buffer) {goto_diag(b, 1)}, true},
	{"前の診断へ", K_F8, {.Shift}, proc(b: ^Buffer) {goto_diag(b, -1)}, true},
	{"ホバー情報", 'k', {.Ctrl}, proc(b: ^Buffer) {app.hover_pos = b.cur; lsp_hover(b, b.cur)}, true},
	{"補完", ' ', {.Ctrl}, proc(b: ^Buffer) {if !lsp_completion(b) && !buffer_words(b) do toast("補完の候補がありません")}, true},
	{"引数のヒント", ' ', {.Ctrl, .Shift}, proc(b: ^Buffer) {lsp_signature(b)}, true},
}

no_server :: proc() {toast("このファイルの言語サーバーが動いていません")}

key_label :: proc(c: Cmd) -> string {
	if c.key == 0 do return ""
	sb := strings.builder_make(context.temp_allocator)
	if .Ctrl in c.mods do strings.write_string(&sb, "Ctrl+")
	if .Alt in c.mods do strings.write_string(&sb, "Alt+")
	if .Shift in c.mods do strings.write_string(&sb, "Shift+")
	switch c.key {
	case K_TAB, K_ISO_LEFT_TAB: strings.write_string(&sb, "Tab")
	case K_UP: strings.write_string(&sb, "↑")
	case K_DOWN: strings.write_string(&sb, "↓")
	case K_LEFT: strings.write_string(&sb, "←")
	case K_RIGHT: strings.write_string(&sb, "→")
	case 0xffbe ..= 0xffc9: fmt.sbprintf(&sb, "F%d", c.key - 0xffbd)
	case K_PAGEUP: strings.write_string(&sb, "PageUp")
	case K_PAGEDOWN: strings.write_string(&sb, "PageDown")
	case K_HOME: strings.write_string(&sb, "Home")
	case K_END: strings.write_string(&sb, "End")
	case K_DELETE: strings.write_string(&sb, "Delete")
	case K_BACKSPACE: strings.write_string(&sb, "Backspace")
	case K_RETURN: strings.write_string(&sb, "Enter")
	case ' ': strings.write_string(&sb, "Space")
	case: strings.write_rune(&sb, rune(c.key) - 32 if c.key >= 'a' && c.key <= 'z' else rune(c.key))
	}
	return strings.to_string(sb)
}

run_cmd :: proc(c: Cmd) {
	b := cur_buf()
	if c.need_buf && b == nil do return
	c.run(b)
}

cycle_tab :: proc(d: int) {
	if len(app.bufs) == 0 do return
	app.active = (app.active + d + len(app.bufs)) % len(app.bufs)
	app.comp_on = false
}

// ---------------------------------------------------------------------------

on_key :: proc(ev: Ev) {
	kev = ev
	if key_wait >= 0 {
		keymap_key(ev)
		return
	}
	if menu.on {
		menu.on = false
		if ev.key == K_ESCAPE do return
	}
	if term.on && term.focus && app.mode == .Edit {
		switch {
		case ev.key == '`' && ev.mods == {.Ctrl}: term_toggle()
		case ev.key == 'p' && ev.mods == {.Ctrl, .Shift}: open_palette()
		case ev.key == '~' && ev.mods == {.Ctrl, .Shift}: term_new()
		case ev.key == K_PAGEUP && ev.mods == {.Ctrl}: term_cycle(-1)
		case ev.key == K_PAGEDOWN && ev.mods == {.Ctrl}: term_cycle(1)
		case ev.key == 'c' && ev.mods == {.Ctrl, .Shift}: term_copy()
		case ev.key == 'v' && ev.mods == {.Ctrl, .Shift}: term_paste(plat_get_clipboard_text())
		case: term_key(ev)
		}
		return
	}
	if panel_clip_key(ev) do return
	b := cur_buf()
	if device.on {
		if ev.key == K_ESCAPE do device_close()
		return
	}
	if app.mode == .Edit && !(app.panel_focus && app.panel_on) && vim_key(b, ev) do return
	// Tab takes Copilot's gray text, Enter the completion list's entry
	if ev.key == K_TAB && ev.mods == {} && app.mode == .Edit && !app.panel_focus && copilot_accept(b) do return
	// popups that eat keys first
	if v := cur_view(); v != nil && app.mode == .Edit && !app.panel_focus && view_key(v, ev) do return
	if app.mode == .Edit && app.comp_on && b != nil {
		n := len(app.shown)
		switch ev.key {
		case K_UP: app.comp_sel = (app.comp_sel + n - 1) % n; return
		case K_DOWN: app.comp_sel = (app.comp_sel + 1) % n; return
		case K_RETURN, K_KP_ENTER, K_TAB: accept_completion(b); return
		case K_ESCAPE: app.comp_on = false; return
		}
	}
	if b != nil && app.mode == .Edit && !app.panel_focus && len(b.snip) > 0 && (ev.key == K_TAB || ev.key == K_ISO_LEFT_TAB) && .Ctrl not_in ev.mods {
		if snippet_next(b, -1 if ev.key == K_ISO_LEFT_TAB || .Shift in ev.mods else 1) do return
	}
	mods := ev.mods
	for c in COMMANDS {
		if c.key != 0 && c.key == ev.key && c.mods == mods {
			// in an input bar, plain editing shortcuts belong to the bar
			if app.mode != .Edit && c.key != 'p' && c.key != 'q' && c.key != 'w' && c.key != 'b' do break
			app.hover = ""
			run_cmd(c)
			return
		}
	}
	if app.mode != .Edit {
		mode_key(ev, b)
		return
	}
	if app.panel_focus && app.panel_on {
		panel_key(ev)
		return
	}
	if b == nil do return
	app.hover = ""
	if ev.key != 'w' do app.close_armed = nil
	switch ev.key {
	case K_ESCAPE:
		if len(b.extra) > 0 do clear(&b.extra)
		else do b.anchor = b.cur
		app.sig = ""
		clear(&b.snip)
		copilot_clear()
	case K_LEFT, K_RIGHT, K_UP, K_DOWN, K_PAGEUP, K_PAGEDOWN, K_HOME, K_END, K_BACKSPACE, K_DELETE, K_RETURN, K_KP_ENTER, K_TAB, K_ISO_LEFT_TAB:
		if len(b.extra) > 0 do b.want_x = -1
		each_caret(b, caret_key)
		if b.cur.line != app.sig_line do app.sig = ""
	case:
		if .Ctrl in mods || .Alt in mods || ev.text == "" do return
		ktext = ev.text
		each_caret(b, proc(b: ^Buffer) {insert_text(b, ktext)})
		after_typing(b, ev.text)
	}
}

ktext: string

// One caret's reaction to a navigation / editing key (kev).
caret_key :: proc(b: ^Buffer) {
	ctrl, shift := .Ctrl in kev.mods, .Shift in kev.mods

	a, z := order(b.anchor, b.cur)
	switch kev.key {
	case K_LEFT:
		p := word_left(b, b.cur) if ctrl else prev_col(b, b.cur)
		if has_sel(b) && !shift && !ctrl do p = a
		go(b, p, shift)
	case K_RIGHT:
		p := word_right(b, b.cur) if ctrl else next_col(b, b.cur)
		if has_sel(b) && !shift && !ctrl do p = z
		go(b, p, shift)
	case K_UP:
		if ctrl do b.scroll_y = max(b.scroll_y - 1, 0)
		else do vert_rows(b, -1, shift)
	case K_DOWN:
		if ctrl do b.scroll_y = min(b.scroll_y + 1, f32(max(row_count(b) - 1, 0)))
		else do vert_rows(b, 1, shift)
	case K_PAGEUP:
		vert_rows(b, -(int(rows()) - 2), shift)
	case K_PAGEDOWN:
		vert_rows(b, int(rows()) - 2, shift)
	case K_HOME:
		if ctrl do go(b, {}, shift)
		else {
			ind := len(indent_of(b, b.cur.line))
			go(b, {b.cur.line, 0 if b.cur.col == ind else ind}, shift) // smart home
		}
	case K_END:
		if ctrl do go(b, {len(b.lines) - 1, len(b.lines[len(b.lines) - 1])}, shift)
		else do go(b, {b.cur.line, len(b.lines[b.cur.line])}, shift)
	case K_BACKSPACE:
		backspace(b, ctrl)
	case K_DELETE:
		if has_sel(b) do go(b, replace(b, b.anchor, b.cur, ""), false)
		else do go(b, replace(b, b.cur, word_right(b, b.cur) if ctrl else next_col(b, b.cur), ""), false)
	case K_RETURN, K_KP_ENTER:
		newline(b)
	case K_TAB, K_ISO_LEFT_TAB:
		if shift || kev.key == K_ISO_LEFT_TAB do shift_lines(b, true)
		else if a.line != z.line do shift_lines(b, false)
		else if b.hard_tabs do insert_text(b, "\t")
		else {
			c := int(x_in_line(b, b.cur.line, b.cur.col) / app.cell_w)
			insert_text(b, strings.repeat(" ", b.tab_size - c % b.tab_size, context.temp_allocator))
		}
	}
}

after_typing :: proc(b: ^Buffer, s: string) {
	if is_sig_trigger(b, s) {
		app.sig_line = b.cur.line
		lsp_signature(b)
	}
	if s == ")" do app.sig = ""
	srv := lsp_for(b)
	live := srv != nil && srv.ready
	trigger := live && slice.contains(srv.triggers[:], s)
	if trigger || (is_word_byte(s[0]) && !app.comp_on) {
		if live do lsp_completion(b)
		else if b.lang != nil && b.lang.line_comment != "" do buffer_words(b) // code only: in prose Enter must stay a line break
	} else if app.comp_on {
		if is_word_byte(s[0]) do filter_completions()
		else do app.comp_on = false
	}
}

// ---------------------------------------------------------------------------
// Clipboard with several carets: one line per caret, pasted back one per caret.

copy_sel :: proc(b: ^Buffer, cut: bool) {
	if len(b.extra) > 0 {
		all := make([dynamic][2]Pos, context.temp_allocator)
		append(&all, [2]Pos{b.anchor, b.cur})
		append(&all, ..b.extra[:])
		slice.sort_by(all[:], proc(x, y: [2]Pos) -> bool {return lt(x[1], y[1])})
		parts := make([dynamic]string, context.temp_allocator)
		for c in all do append(&parts, text_range(b, c[0], c[1]))
		plat_set_clipboard_text(strings.join(parts[:], "\n", context.temp_allocator))
		if cut do each_caret(b, proc(b: ^Buffer) {go(b, replace(b, b.anchor, b.cur, ""), false)})
		return
	}
	if has_sel(b) {
		plat_set_clipboard_text(text_range(b, b.anchor, b.cur))
		if cut do go(b, replace(b, b.anchor, b.cur, ""), false)
		return
	}
	// no selection: the whole line, like Zed
	plat_set_clipboard_text(strings.concatenate({line_str(b, b.cur.line), "\n"}, context.temp_allocator))
	if cut do delete_line(b)
}

paste_parts: []string

paste :: proc(b: ^Buffer) {
	t := plat_get_clipboard_text()
	if t == "" do return
	t, _ = strings.remove_all(t, "\r", context.temp_allocator)
	paste_parts = {t}
	if parts := strings.split(strings.trim_suffix(t, "\n"), "\n", context.temp_allocator); len(b.extra) > 0 && len(parts) == len(b.extra) + 1 {
		paste_parts = parts
	}
	each_caret(b, proc(b: ^Buffer) {
		text := paste_parts[0]
		if len(paste_parts) > 1 {
			// this caret's rank from the top picks its line
			rank := 0
			for c, i in b.carets do if i != b.active_caret && lt(c[1], b.cur) do rank += 1
			text = paste_parts[min(rank, len(paste_parts) - 1)]
		}
		go(b, replace(b, b.anchor, b.cur, text), false)
	})
}

duplicate_line :: proc(b: ^Buffer) {
	l := b.cur.line
	replace(b, {l, len(b.lines[l])}, {l, len(b.lines[l])}, strings.concatenate({"\n", line_str(b, l)}, context.temp_allocator))
	go(b, {l + 1, b.cur.col}, false)
}

move_lines :: proc(b: ^Buffer, d: int) {
	clear(&b.extra)
	a, z := order(b.anchor, b.cur)
	last := z.line if z.col > 0 || z.line == a.line else z.line - 1
	if (d < 0 && a.line == 0) || (d > 0 && last + 1 >= len(b.lines)) do return
	block := text_range(b, {a.line, 0}, {last, len(b.lines[last])})
	if d < 0 {
		above := strings.clone(line_str(b, a.line - 1), context.temp_allocator)
		replace(b, {a.line - 1, 0}, {last, len(b.lines[last])}, strings.concatenate({block, "\n", above}, context.temp_allocator))
	} else {
		below := strings.clone(line_str(b, last + 1), context.temp_allocator)
		replace(b, {a.line, 0}, {last + 1, len(b.lines[last + 1])}, strings.concatenate({below, "\n", block}, context.temp_allocator))
	}
	b.anchor.line += d
	b.cur.line += d
	ensure_visible(b)
}

trim_trailing :: proc(b: ^Buffer) {
	first := true
	for l in 0 ..< len(b.lines) {
		s := line_str(b, l)
		t := strings.trim_right(s, " \t")
		if len(t) < len(s) {
			replace(b, {l, len(t)}, {l, len(s)}, "", merge = !first)
			first = false
		}
	}
	b.cur, b.anchor = clamp_pos(b, b.cur), clamp_pos(b, b.anchor)
}

// ---------------------------------------------------------------------------
// Input bars: find, replace, go to line, rename

start_input :: proc(b: ^Buffer, m: Mode) {
	vim.searching = false
	app.mode = m
	app.field = 0
	clear(&app.input)
	switch m {
	case .Find, .Replace:
		if has_sel(b) && b.anchor.line == b.cur.line do append(&app.input, text_range(b, b.anchor, b.cur))
		app.find_origin = b.cur
	case .Rename:
		a, z := word_at(b, b.cur)
		app.rename_pos = a
		append(&app.input, text_range(b, a, z))
	case .Line, .Edit, .Picker, .New_File, .New_Dir, .Rename_File, .Prompt:
	}
}

field_buf :: proc() -> ^[dynamic]u8 {return &app.input2 if app.mode == .Replace && app.field == 1 else &app.input}

mode_key :: proc(ev: Ev, b: ^Buffer) {
	if find_toggle_key(ev) do return
	f := field_buf()
	changed := false
	switch ev.key {
	case K_ESCAPE:
		app.mode = .Edit
		if vim.searching && b != nil do go(b, app.find_origin, false) // vim: back to where "/" was typed
		vim.searching = false
		return
	case K_BACKSPACE:
		if len(f) > 0 {
			_, n := utf8.decode_last_rune(f[:])
			resize(f, len(f) - n)
			changed = true
		}
	case K_TAB, K_ISO_LEFT_TAB:
		if app.mode == .Replace do app.field = 1 - app.field
	case K_UP, K_PAGEUP:
		app.sel_idx = max(app.sel_idx - (10 if ev.key == K_PAGEUP else 1), 0)
	case K_DOWN, K_PAGEDOWN:
		app.sel_idx = min(app.sel_idx + (10 if ev.key == K_PAGEDOWN else 1), max(len(app.hits) - 1, 0))
	case K_RETURN, K_KP_ENTER:
		submit_input(b, ev.mods)
		return
	case:
		if .Ctrl in ev.mods && ev.key == 'v' {
			t := plat_get_clipboard_text()
			if i := strings.index_byte(t, '\n'); i >= 0 do t = t[:i]
			append(f, t)
			changed = true
		} else if ev.text != "" && .Ctrl not_in ev.mods {
			append(f, ev.text)
			changed = true
		}
	}
	if changed do input_changed(b)
}

input_changed :: proc(b: ^Buffer) {
	switch app.mode {
	case .Picker:
		refilter_picker()
	case .Find, .Replace:
		// incremental search from where the search started
		if b != nil && app.field == 0 {
			b.cur, b.anchor = app.find_origin, app.find_origin
			if len(app.input) > 0 do find_next(b, false, quiet = true)
		}
	case .Line, .Rename, .Edit, .New_File, .New_Dir, .Rename_File, .Prompt:
	}
}

on_text :: proc(t: string) {
	if term.on && term.focus && app.mode == .Edit {
		term_write(t)
		return
	}
	if app.mode != .Edit {
		append(field_buf(), t)
		input_changed(cur_buf())
		return
	}
	if b := cur_buf(); b != nil && !vim_normal() {
		ktext = t
		each_caret(b, proc(b: ^Buffer) {insert_text(b, ktext)})
	}
}

submit_input :: proc(b: ^Buffer, mods: Mods) {
	q := string(app.input[:])
	switch app.mode {
	case .Picker:
		if app.pick_kind == .Search && .Ctrl in mods do project_replace_prompt(q)
		else do picker_choose(app.sel_idx)
	case .Find:
		if vim_search_done(b) do return
		if b != nil do find_next(b, .Shift in mods)
	case .Replace:
		if b == nil do return
		if .Ctrl in mods do replace_all(b)
		else do replace_one(b)
	case .Line:
		app.mode = .Edit
		if b == nil do return
		parts := strings.split(q, ":", context.temp_allocator)
		l, ok := strconv.parse_int(strings.trim_space(parts[0]))
		if !ok do return
		c := 0
		if len(parts) > 1 do c, _ = strconv.parse_int(strings.trim_space(parts[1]))
		push_nav()
		line := clamp(l - 1, 0, len(b.lines) - 1)
		col_ := 0
		// column counts characters, like the status bar
		for _, i in line_str(b, line) {
			if c <= 1 do break
			c -= 1
			col_ = i
		}
		if c > 1 || col_ > 0 do col_ = min(next_col(b, {line, col_}).col, len(b.lines[line]))
		go(b, {line, col_}, false)
		scroll_center(b, b.cur)
	case .Rename:
		app.mode = .Edit
		if b != nil && q != "" do lsp_rename(b, app.rename_pos, q)
	case .New_File, .New_Dir, .Rename_File:
		submit_file_op(q)
	case .Prompt:
		app.mode = .Edit
		if prompt.submit != nil do prompt.submit(q)
	case .Edit:
	}
}
