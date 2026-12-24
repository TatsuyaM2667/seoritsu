package main

// Git history as a tab: commits, the files of each one, their diffs. Also who wrote the caret's line
// (shown behind it), stash and amend.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

Commit_File :: struct {
	status:    u8,
	path, old: string, // absolute
}

Commit :: struct {
	hash, author, refs, subject: string,
	at:                          i64,
	open:                        bool,
	files:                       [dynamic]Commit_File,
}

History :: struct {
	path:    string, // "": the whole project
	commits: [dynamic]Commit,
	more:    bool, // there are older ones
	want:    int, // how many to read
	busy:    bool,
	note:    string,
}

HISTORY_PAGE :: 200

@(private = "file")
commit_free :: proc(c: ^Commit) {
	for s in ([?]string{c.hash, c.author, c.refs, c.subject}) do delete(s)
	for f in c.files {delete(f.path); delete(f.old)}
	delete(c.files)
}

hist_clear :: proc(h: ^History) {
	for &c in h.commits do commit_free(&c)
	delete(h.commits)
	delete(h.path)
	delete(h.note)
	h^ = {}
}

hist_open :: proc(path := "") {
	if git_branch == "" {
		toast("git リポジトリではありません")
		return
	}
	v, fresh := view_open(.History, "履歴" if path == "" else fmt.tprintf("%s (履歴)", filepath.base(path)))
	if !fresh && v.hist.path != path do hist_clear(&v.hist)
	if v.hist.path == "" do v.hist.path = strings.clone(path)
	hist_load(v)
}

hist_load :: proc(v: ^Tab_View) {
	h := &v.hist
	if h.busy || git_root == "" do return
	h.want = max(h.want, HISTORY_PAGE)
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "git", "-C", git_root, "--literal-pathspecs", "log", "-n", fmt.tprint(h.want + 1), "--format=%x1e%H%x1f%an%x1f%at%x1f%D%x1f%s")
	if h.path != "" do append(&argv, "--follow", "--", git_rel(h.path))
	j := job_start("", argv[:], git_root, proc(ok: bool, out: string) {
		for v in all_views() do if v.kind == .History && v.hist.busy && v.hist.path == job_now.tag {
			v.hist.busy = false
			hist_parse(&v.hist, out if ok else "")
			delete(v.hist.note)
			v.hist.note = strings.clone("" if ok && len(v.hist.commits) > 0 else "まだコミットがありません")
		}
	})
	if j != nil do j.tag, h.busy = strings.clone(h.path), true
}

hist_parse :: proc(h: ^History, out: string) {
	opened := make(map[string]bool, context.temp_allocator)
	for &c in h.commits {
		if c.open do opened[strings.clone(c.hash, context.temp_allocator)] = true
		commit_free(&c)
	}
	clear(&h.commits)
	for rec in strings.split(out, "\x1e", context.temp_allocator) {
		f := strings.split_n(strings.trim_right(rec, "\n"), "\x1f", 5, context.temp_allocator)
		if len(f) < 5 do continue
		at, _ := strconv.parse_i64(f[2])
		append(&h.commits, Commit{hash = strings.clone(f[0]), author = strings.clone(f[1]), at = at, refs = strings.clone(f[3]), subject = strings.clone(f[4])})
	}
	h.more = len(h.commits) > h.want
	if h.more {
		c := pop(&h.commits)
		commit_free(&c)
	}
	for &c in h.commits do if opened[c.hash] do hist_expand(&c)
}

hist_expand :: proc(c: ^Commit) {
	c.open = true
	if len(c.files) > 0 do return
	// a merge: what it brought to the branch it was made on
	out, _ := git_out("show", "--first-parent", "--format=", "--name-status", "-M", "-z", c.hash)
	parts := strings.split(strings.trim_left(out, "\n"), "\x00", context.temp_allocator)
	for i := 0; i + 1 < len(parts); i += 2 {
		st := strings.trim_left(parts[i], "\n")
		if st == "" do break
		f := Commit_File{status = st[0], path = pj(git_root, parts[i + 1], allocator = context.allocator)}
		if (f.status == 'R' || f.status == 'C') && i + 2 < len(parts) {
			f.old = f.path
			f.path = pj(git_root, parts[i + 2], allocator = context.allocator)
			i += 1
		}
		append(&c.files, f)
	}
}

// "3 日前"
ago :: proc(at: i64) -> string {
	s := max(time.to_unix_seconds(time.now()) - at, 0)
	switch {
	case s < 60: return "たった今"
	case s < 3600: return fmt.tprintf("%d 分前", s / 60)
	case s < 86400: return fmt.tprintf("%d 時間前", s / 3600)
	case s < 86400 * 30: return fmt.tprintf("%d 日前", s / 86400)
	case s < 86400 * 365: return fmt.tprintf("%d か月前", s / (86400 * 30))
	}
	return fmt.tprintf("%d 年前", s / (86400 * 365))
}

@(private = "file")
hist_commit :: proc() -> ^Commit {
	v := cur_view()
	if v == nil || v.kind != .History || ui_arg / 10000 >= len(v.hist.commits) do return nil
	return &v.hist.commits[ui_arg / 10000]
}

draw_history :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	h := &v.hist
	small := app.ui - i32(S)
	if len(h.commits) == 0 {
		v.height = 0
		text(r.x + 24 * S, r.y + 40 * S, "読み込み中…" if h.busy else h.note, app.ui, col("text.muted"))
		return
	}
	ch, fh := 46 * S, 26 * S
	y := r.y - v.scroll
	seen :: proc(y, h: f32, r: Rect) -> bool {return y + h > r.y && y < r.y + r.h}
	for &c, i in h.commits {
		if seen(y, ch, r) {
			row := Rect{r.x + 6 * S, y + 1, r.w - 22 * S, ch - 2}
			if contains(r, app.mx, app.my) && contains(row, app.mx, app.my) do rrect(row, 6 * S, col("element.hover"))
			else if c.open do rrect(row, 6 * S, col("element.selected"))
			ahead := h.path == "" && i < git_ahead && git_upstream
			rrect({row.x + 10 * S, y + ch / 2 - 4 * S, 8 * S, 8 * S}, 4 * S, col("modified") if ahead else col("accent"))
			x := row.x + 30 * S
			for ref in strings.split(c.refs, ", ", context.temp_allocator) do if ref != "" {
				w := f32(text_width(ref, small, true)) + 12 * S
				rrect({x, y + 5 * S, w, 18 * S}, 5 * S, col("element.selected"))
				text(x + 6 * S, baseline({x, y + 5 * S, w, 18 * S}, small), ref, small, col("text.accent"))
				x += w + 6 * S
			}
			set_clip({r.x, r.y, row.x + row.w - r.x, r.h})
			text(x, y + 19 * S, c.subject, app.ui, col("text"))
			text(row.x + 30 * S, y + 38 * S, fmt.tprintf("%s   %s   %s%s", c.author, ago(c.at), c.hash[:min(7, len(c.hash))], "   未プッシュ" if ahead else ""), small, col("text.muted"))
			set_clip(r)
			click_area(row, r, proc() {
				if c := hist_commit(); c != nil {
					if c.open do c.open = false
					else do hist_expand(c)
				}
			}, i * 10000)
		}
		y += ch
		if !c.open do continue
		for f, k in c.files {
			if k >= 9999 do break
			if seen(y, fh, r) {
				row := Rect{r.x + 30 * S, y, r.w - 46 * S, fh}
				if contains(r, app.mx, app.my) && contains(row, app.mx, app.my) do rrect(row, 5 * S, col("element.hover"))
				kc := col("created") if f.status == 'A' else col("deleted") if f.status == 'D' else col("modified")
				bl := baseline(row, app.ui)
				text(row.x + 10 * S, bl, fmt.tprintf("%c", rune(f.status)), app.ui, kc)
				x := row.x + 30 * S
				x += text(x, bl, filepath.base(f.path), app.ui, col("text")) + 8 * S
				rel := git_rel(f.path)
				if f.old != "" do text(x, bl, fmt.tprintf("%s → %s", git_rel(f.old), rel), small, col("text.muted"))
				else if d := filepath.dir(rel); d != "." && d != "" do text(x, bl, d, small, col("text.muted"))
				click_area(row, r, proc() {
					if c := hist_commit(); c != nil && ui_arg % 10000 < len(c.files) {
						f := c.files[ui_arg % 10000]
						diff_open(f.path, fmt.tprintf("%s^", c.hash), c.hash, f.old)
					}
				}, i * 10000 + k)
			}
			y += fh
		}
		if seen(y, 36 * S, r) {
			small_button :: proc(x: ^f32, y: f32, label: string, r: Rect, arg: int, run: proc()) {
				S := app.S
				small := app.ui - i32(S)
				br := Rect{x^, y + 4 * S, f32(text_width(label, small, true)) + 16 * S, 24 * S}
				if contains(br, app.mx, app.my) do rrect(br, 5 * S, col("element.hover"))
				rrect(br, 5 * S, col("border"), max(S, 1))
				text(br.x + 8 * S, baseline(br, small), label, small, col("text"))
				click_area(br, r, run, arg)
				x^ += br.w + 6 * S
			}
			x := r.x + 40 * S
			small_button(&x, y, "番号をコピー", r, i * 10000, proc() {if c := hist_commit(); c != nil {plat_set_clipboard_text(c.hash); toast("コピーしました")}})
			if github_url(git_remote) != "" do small_button(&x, y, "GitHub で開く", r, i * 10000, proc() {if c := hist_commit(); c != nil do open_url(fmt.tprintf("%s/commit/%s", github_url(git_remote), c.hash))})
			small_button(&x, y, "打ち消すコミットを作る", r, i * 10000, proc() {if c := hist_commit(); c != nil do git_revert_commit(c.hash)})
		}
		y += 36 * S
	}
	if h.more {
		br := Rect{r.x + 30 * S, y + 6 * S, 200 * S, 28 * S}
		if contains(br, app.mx, app.my) do rrect(br, 6 * S, col("element.hover"))
		rrect(br, 6 * S, col("border"), max(S, 1))
		text(br.x + 14 * S, baseline(br, small), "もっと古いコミット", small, col("text"))
		click_area(br, r, proc() {v := cur_view(); v.hist.want += 5 * HISTORY_PAGE; hist_load(v)})
		y += 44 * S
	}
	v.height = y + v.scroll - r.y + 20 * S
}

// ---------------------------------------------------------------------------
// More things to do with commits

git_revert_commit :: proc(hash: string) {
	git_job("打ち消し中…", {"git", "revert", "--no-edit", hash}, proc(ok: bool, out: string) {
		if ok {
			toast("打ち消すコミットを作りました")
			return
		}
		git_run("revert", "--abort") // back to where it was, nothing half done
		after_git()
		git_say("打ち消せませんでした (マージのコミットか、あとの変更と重なっているか、未コミットの変更があります)")
	})
}

// Adds the staged changes (nothing staged: all) to the last commit, as long as nobody else has it.
git_amend :: proc() {
	if git_busy do return
	git_status_refresh()
	switch {
	case git_branch == "" || git_unborn: toast("まだコミットがありません")
	case git_upstream && git_ahead == 0: toast("最後のコミットはもうプッシュ済みです")
	case len(git_changes) == 0 && strings.trim_space(git_msg) == "": toast("変更がありません")
	case:
		for b in all_bufs() do if b.dirty && is_under(b.path, git_root) {
			git_say(fmt.tprintf("%s が未保存です。保存してからコミットしてください", filepath.base(b.path)))
			return
		}
		for c in git_changes do if git_conflicted(c) {
			git_say("競合しているファイル (U) があります。直して「+」でステージしてください")
			return
		}
		if git_rows()[0].n == 0 do if ok, err := git_run("add", "-A", ":/"); !ok {
			git_say(err)
			return
		}
		argv := make([dynamic]string, context.temp_allocator)
		append(&argv, "git", "commit", "-q", "--amend")
		if m := strings.trim_space(git_msg); m != "" do append(&argv, "-m", m)
		else do append(&argv, "--no-edit")
		git_job("コミット中…", argv[:], proc(ok: bool, out: string) {
			if !ok {
				git_say(job_error(out))
				return
			}
			delete(git_msg)
			git_msg = ""
			toast("最後のコミットに加えました")
		})
	}
}

git_stash :: proc() {
	for b in all_bufs() do if b.dirty && is_under(b.path, git_root) {
		git_say(fmt.tprintf("%s が未保存です。先に保存してください", filepath.base(b.path)))
		return
	}
	if len(git_changes) == 0 {
		toast("変更がありません")
		return
	}
	git_job("退避中…", {"git", "stash", "push", "-q", "--include-untracked"}, proc(ok: bool, out: string) {
		if ok do toast("変更を退避しました。「退避した変更を戻す」で戻せます")
		else do git_say(job_error(out))
	})
}

// Without --index conflicts keep the stash, so nothing gets lost.
git_stash_pop :: proc() {
	git_job("戻しています…", {"git", "stash", "pop", "-q"}, proc(ok: bool, out: string) {
		if ok do toast("退避した変更を戻しました")
		else if strings.contains(out, "No stash") do toast("退避した変更はありません")
		else do git_say(job_error(out))
	})
}

// ---------------------------------------------------------------------------
// Who wrote the caret's line, a moment after it stops there

blame: struct {
	buf:     ^Buffer,
	line:    int,
	version: int,
	due:     i64,
	text:    string,
	n:       int, // number of the question, answers to older ones are dropped
	busy:    bool, // one git at a time
}

blame_tick :: proc() {
	b := cur_buf()
	if !app.blame || b == nil || git_branch == "" do return
	if b != blame.buf || b.cur.line != blame.line || b.version != blame.version {
		blame.buf, blame.line, blame.version = b, b.cur.line, b.version
		delete(blame.text)
		blame.text = ""
		blame.n += 1
		blame.due = ticks_ms() + 400
	}
	if blame.due == 0 || ticks_ms() < blame.due do return
	if blame.busy {
		blame.due = ticks_ms() + 100
		return
	}
	blame.due = 0
	if len(b.lines[b.cur.line]) == 0 do return
	n := b.cur.line + 1
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "git", "blame", "--porcelain", "-L", fmt.tprintf("%d,%d", n, n))
	if b.dirty { // the text as it is now, so unsaved edits don't shift lines
		tmp := pj(state_dir(), fmt.tprintf("blame-line-%d", os.get_pid()))
		if os.write_entire_file(tmp, transmute([]u8)buffer_text(b)) != nil do return
		append(&argv, "--contents", tmp)
	}
	append(&argv, "--", b.path)
	j := job_start("", argv[:], filepath.dir(b.path), proc(ok: bool, out: string) {
		blame.busy = false
		os.remove(pj(state_dir(), fmt.tprintf("blame-line-%d", os.get_pid())))
		if !ok || job_now.version != blame.n do return
		delete(blame.text)
		blame.text = strings.clone(blame_short(out))
	})
	if j != nil do j.version, blame.busy = blame.n, true
}

blame_short :: proc(porcelain: string) -> string {
	if strings.has_prefix(porcelain, "00000000") do return "まだコミットされていません"
	author, summary := "", ""
	at: i64
	for l in strings.split_lines(porcelain, context.temp_allocator) {
		if strings.has_prefix(l, "\t") do break
		if strings.has_prefix(l, "author ") do author = l[7:]
		if strings.has_prefix(l, "summary ") do summary = l[8:]
		if strings.has_prefix(l, "author-time ") do at, _ = strconv.parse_i64(l[12:])
	}
	if author == "" do return ""
	return fmt.tprintf("%s, %s · %s", author, ago(at), summary)
}
