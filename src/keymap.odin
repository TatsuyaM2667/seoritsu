package main

// The user's own shortcuts: a file with `command name=<mods>:<keysym>` lines (state folder, `keys`) over COMMANDS.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

@(private = "file")
defaults: [len(COMMANDS)]Cmd
@(private = "file")
defaults_kept: bool

key_wait := -1 // the command that gets the next key pressed

// Some commands have two shortcuts; "name#2" is the second.
@(private = "file")
key_id :: proc(i: int) -> string {
	n := 1
	for c in COMMANDS[:i] do if c.name == COMMANDS[i].name do n += 1
	return COMMANDS[i].name if n == 1 else fmt.tprintf("%s#%d", COMMANDS[i].name, n)
}

keymap_load :: proc() {
	if !defaults_kept do defaults, defaults_kept = COMMANDS, true
	COMMANDS = defaults
	data, _ := os.read_entire_file(pj(state_dir(), "keys"), context.temp_allocator)
	own := make(map[string]string, context.temp_allocator)
	for l in strings.split_lines(string(data), context.temp_allocator) do if i := strings.last_index_byte(l, '='); i > 0 do own[l[:i]] = l[i + 1:]
	for &c, i in COMMANDS do if v, ok := own[key_id(i)]; ok {
		k := strings.index_byte(v, ':')
		if k < 0 do continue
		mods, ok1 := strconv.parse_int(v[:k])
		key, ok2 := strconv.parse_u64_of_base(v[k + 1:], 16)
		if ok1 && ok2 && mods >= 0 && mods < 8 do c.key, c.mods = u32(key), transmute(Mods)u8(mods)
	}
}

@(private = "file")
keymap_save :: proc() {
	sb := strings.builder_make(context.temp_allocator)
	for c, i in COMMANDS do if c.key != defaults[i].key || c.mods != defaults[i].mods do fmt.sbprintf(&sb, "%s=%d:%x\n", key_id(i), transmute(u8)c.mods, c.key)
	pref_set("keys", strings.to_string(sb))
}

keymap_picker :: proc() {
	items := make([dynamic]Pick)
	append(&items, Pick{label = strings.clone("すべて最初の割り当てに戻す"), cmd = -1})
	for c, i in COMMANDS do append(&items, Pick{label = strings.clone(c.name), detail = strings.clone(key_label(c)), cmd = i})
	picker_open(.Keys, "キーを変えるコマンドを選ぶ…", items)
}

keymap_choose :: proc(i: int) {
	if i >= 0 {
		key_wait = i
		return
	}
	COMMANDS = defaults
	keymap_save()
	toast("最初の割り当てに戻しました")
}

// The key for the waiting command. Esc leaves it, Backspace takes its key away.
keymap_key :: proc(ev: Ev) {
	switch ev.key {
	case 0, 0xffe1 ..= 0xffee, 0xfe03: return // Shift, Ctrl, Alt… alone: wait for the rest
	}
	c := &COMMANDS[key_wait]
	key, mods := ev.key, ev.mods
	if mods == {} && key == K_ESCAPE {
		key_wait = -1
		return
	}
	if mods == {} && key == K_BACKSPACE do key = 0
	else if .Ctrl not_in mods && .Alt not_in mods && !(key >= 0xffbe && key <= 0xffc9) {
		toast("Ctrl か Alt と一緒に押すか、F1〜F12 を使ってください")
		return
	}
	key_wait = -1
	taken := ""
	if key != 0 do for &o in COMMANDS do if &o != c && o.key == key && o.mods == mods {
		taken = o.name
		o.key, o.mods = 0, {}
	}
	c.key, c.mods = key, mods
	keymap_save()
	if key == 0 do toast(fmt.tprintf("「%s」のキーを外しました", c.name))
	else if taken != "" do toast(fmt.tprintf("%s を「%s」にしました (「%s」からは外れました)", key_label(c^), c.name, taken))
	else do toast(fmt.tprintf("%s を「%s」にしました", key_label(c^), c.name))
}

draw_key_wait :: proc() {
	if key_wait < 0 do return
	S := app.S
	a := fmt.tprintf("「%s」に使うキーを押してください", COMMANDS[key_wait].name)
	b := "Esc: やめる   Backspace: キーを外す"
	w := max(f32(text_width(a, app.ui, true)), f32(text_width(b, app.ui, true))) + 48 * S
	r := Rect{(app.W - w) / 2, app.H * 0.3, w, 84 * S}
	popup(r)
	text(r.x + 24 * S, r.y + 34 * S, a, app.ui, col("text"))
	text(r.x + 24 * S, r.y + 62 * S, b, app.ui - i32(S), col("text.muted"))
}
