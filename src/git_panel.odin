package main

// Git panel (left panel tab): commit message, commit / push / pull buttons, the changed files, and
// what a folder without a repository or a remote needs. GitHub goes through the user's gh command
// (login, creating and listing repositories), so the editor never sees or stores a token.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"

git_busy: bool // one at a time: they would fight over git's index.lock
git_msg: string // commit message, kept until a commit succeeds
git_note: string // why the last action failed
@(private = "file") git_next: proc(ok: bool, out: string)
@(private = "file") git_top: f32 // y of the first row, set while drawing
@(private = "file") want_push: bool

gh: struct {
	user:    string,
	checked: bool,
}

git_say :: proc(note: string) {
	delete(git_note)
	git_note = strings.clone(note)
	if note != "" do toast(note)
}

// A git (or gh) command in the repository that may take a while; `done` runs after the panel is up to date again.
git_job :: proc(label: string, argv: []string, done: proc(ok: bool, out: string)) {
	if git_busy {
		toast("前の git 操作が終わるのを待っています")
		return
	}
	git_say("")
	git_next = done
	git_busy = job_start(label, argv, project_root, proc(ok: bool, out: string) {
		git_busy = false
		after_git()
		if git_next != nil do git_next(ok, out)
	}) != nil
}

// ---------------------------------------------------------------------------
// Commit, push, pull

git_conflicted :: proc(c: Git_Change) -> bool {return c.x == 'U' || c.y == 'U' || (c.x == c.y && (c.x == 'A' || c.x == 'D'))}

// "更新: a.odin, b.odin ほか 3 件": what the button commits with when no message was written.
git_default_msg :: proc() -> string {
	staged := git_rows()[0].n > 0
	names := make([dynamic]string, context.temp_allocator)
	n, added, deleted := 0, 0, 0
	for r in git_rows() do if r.kind == .File && r.staged == staged {
		c := git_changes[r.change]
		code := c.x if staged else c.y
		n += 1
		if code == 'A' || code == '?' do added += 1
		if code == 'D' do deleted += 1
		if len(names) < 3 do append(&names, filepath.base(c.path))
	}
	verb := "追加" if n > 0 && added == n else "削除" if n > 0 && deleted == n else "更新"
	more := fmt.tprintf(" ほか %d 件", n - len(names)) if n > len(names) else ""
	return fmt.tprintf("%s: %s%s", verb, strings.join(names[:], ", ", context.temp_allocator), more)
}

// Commits what is staged; nothing staged = everything.
git_commit :: proc(push := false) {
	if git_busy do return
	git_status_refresh()
	if git_branch == "" {
		toast("git リポジトリではありません")
		return
	}
	for b in all_bufs() do if b.dirty && is_under(b.path, git_root) {
		git_say(fmt.tprintf("%s が未保存です。保存してからコミットしてください", filepath.base(b.path)))
		return
	}
	for c in git_changes do if git_conflicted(c) {
		git_say("競合しているファイル (U) があります。直して「+」でステージしてください")
		return
	}
	rows := git_rows()
	if len(git_changes) == 0 {
		if push do git_push()
		else do toast("変更がありません")
		return
	}
	msg := strings.clone(git_msg if strings.trim_space(git_msg) != "" else git_default_msg(), context.temp_allocator)
	if rows[0].n == 0 do if ok, err := git_run("add", "-A", ":/"); !ok {
		git_say(err)
		return
	}
	want_push = push
	git_job("コミット中…", {"git", "commit", "-q", "-m", msg}, proc(ok: bool, out: string) {
		if !ok {
			if strings.contains(out, "user.email") || strings.contains(out, "user.name") do git_identity()
			else do git_say(job_error(out))
			return
		}
		delete(git_msg)
		git_msg = ""
		toast("コミットしました")
		if want_push do git_push()
	})
}

git_message_prompt :: proc() {
	prompt_open("コミットメッセージ (空なら自動で付けます)", 0xe729, git_msg, proc(q: string) {
		delete(git_msg)
		git_msg = strings.clone(strings.trim_space(q))
	})
}

git_commit_prompt :: proc() {
	git_status_refresh()
	if git_branch == "" || len(git_changes) == 0 {
		toast("git リポジトリではありません" if git_branch == "" else "変更がありません")
		return
	}
	hint := "コミットメッセージ (ステージ済みの変更をコミット)" if git_rows()[0].n > 0 else "コミットメッセージ (すべての変更をコミット)"
	prompt_open(hint, 0xe729, git_msg, proc(q: string) {
		if strings.trim_space(q) == "" do return
		delete(git_msg)
		git_msg = strings.clone(strings.trim_space(q))
		git_commit()
	})
}

// First commit on a new machine: git wants a name and an address. GitHub's private address is offered.
git_identity :: proc() {
	git_say("git に名前とメールアドレスを登録してください")
	ask :: proc(initial: string) {
		prompt_open("コミットに載せる 名前 <メールアドレス>", 0xf007, initial, proc(q: string) {
			i, j := strings.index_byte(q, '<'), strings.last_index_byte(q, '>')
			if i < 1 || j < i {
				toast("「名前 <メールアドレス>」の形で入力してください")
				return
			}
			name, mail := strings.trim_space(q[:i]), strings.trim_space(q[i + 1:j])
			if ok, err := git_run("config", "--global", "user.name", name); !ok do git_say(err)
			else if ok2, err2 := git_run("config", "--global", "user.email", mail); !ok2 do git_say(err2)
			else do git_commit(want_push)
		})
	}
	if gh.user == "" || job_start("", {"gh", "api", "user", "--jq", `"\(.login) <\(.id)+\(.login)@users.noreply.github.com>"`}, "", proc(ok: bool, out: string) {
		   ask(strings.trim_space(out) if ok else "")
	   }) == nil {
		ask("")
	}
}

git_push :: proc() {
	switch {
	case git_branch == "": toast("git リポジトリではありません")
	case git_remote == "": gh_publish_picker()
	case git_branch == "HEAD": toast("ブランチの上にいません。先にブランチを作ってください")
	case git_unborn: toast("まだコミットがありません")
	case:
		done :: proc(ok: bool, out: string) {
			if ok do toast("プッシュしました")
			else if strings.contains(out, "fetch first") || strings.contains(out, "non-fast-forward") do git_say("GitHub 側に新しいコミットがあります。先にプルしてください")
			else do git_say(job_error(out))
		}
		if git_upstream do git_job("プッシュ中…", {"git", "push"}, done)
		else do git_job("プッシュ中…", {"git", "push", "-u", "origin", git_branch}, done)
	}
}

// merge = false only moves forward, so it never leaves the files half merged.
git_pull :: proc(merge := false) {
	if git_branch == "" || git_remote == "" {
		toast("プル元のリモートがありません")
		return
	}
	done :: proc(ok: bool, out: string) {
		conflict := false
		for c in git_changes do if git_conflicted(c) do conflict = true
		switch {
		case ok: toast("プルしました")
		case conflict: git_say("競合しました。U のファイルを直して「+」でステージし、コミットしてください")
		case strings.contains(out, "Not possible to fast-forward") || strings.contains(out, "divergent"): git_say("両方に新しいコミットがあります。「…」→「プルして統合 (マージ)」を使ってください")
		case strings.contains(out, "no tracking information"): git_say("このブランチはまだ GitHub にありません。先にプッシュしてください")
		case: git_say(job_error(out))
		}
	}
	if merge do git_job("プル中…", {"git", "pull", "--no-rebase", "--no-edit"}, done)
	else do git_job("プル中…", {"git", "pull", "--ff-only"}, done)
}

git_fetch :: proc() {
	git_job("確認中…", {"git", "fetch", "--prune"}, proc(ok: bool, out: string) {
		if !ok do git_say(job_error(out))
		else do toast(fmt.tprintf("プルできるコミット: %d", git_behind))
	})
}

// Only a commit that nobody else has yet; its changes stay staged.
git_undo_commit :: proc() {
	if git_busy || git_unborn || git_branch == "" do return
	if git_upstream && git_ahead == 0 {
		toast("最後のコミットはもうプッシュ済みです")
		return
	}
	ok, msg := git_run("reset", "--soft", "HEAD~1")
	toast("最後のコミットを取り消しました (変更は残っています)" if ok else msg)
	after_git()
}

// The file goes to the trash and the version before takes its place: the staged one, or for a staged
// change the last commit's. Nothing is lost for good.
git_discard :: proc(path: string, staged: bool) {
	for b in all_bufs() do if b.path == path && b.dirty {
		toast("未保存の変更があります。先に保存するか元に戻してください")
		return
	}
	known, _ := git_run("--literal-pathspecs", "ls-files", "--error-unmatch", "--", path)
	committed, _ := git_run("cat-file", "-e", fmt.tprintf("HEAD:%s", strings.trim_prefix(path[min(len(git_root), len(path)):], "/")))
	if os.exists(path) && !move_to_trash(path) {
		toast("ゴミ箱へ移動できなかったので、変更はそのままです")
		return
	}
	ok, msg := true, ""
	if staged && committed do ok, msg = git_run("--literal-pathspecs", "checkout", "-q", "HEAD", "--", path)
	else if staged do ok, msg = git_run("--literal-pathspecs", "rm", "-q", "--cached", "--", path)
	else if known do ok, msg = git_run("--literal-pathspecs", "checkout", "-q", "--", path)
	if !ok do toast(msg)
	if !os.exists(path) do close_buffers_under(path)
	if ok do toast(fmt.tprintf("変更を破棄しました (元のファイルはゴミ箱にあります): %s", filepath.base(path)))
	after_git()
}

// ---------------------------------------------------------------------------
// New repositories

GITIGNORE :: `# 秘密の情報
.env
.env.*
!.env.example
*.pem
*.key

# 依存とビルド結果
node_modules/
target/
dist/
build/
__pycache__/
.venv/
.zig-cache/
zig-out/
`

git_init :: proc() -> bool {
	if project_root == "" {
		open_folder_prompt()
		return false
	}
	if ok, msg := git_run("init", "-q", "-b", "main"); !ok {
		git_say(msg)
		return false
	}
	// "コミット" takes every file, so what must not be published is left out from the start
	if p := pj(project_root, ".gitignore"); !os.exists(p) do _ = os.write_entire_file(p, transmute([]u8)string(GITIGNORE))
	after_git()
	toast("リポジトリを作りました")
	return true
}

// GitHub allows letters, digits, "-", "_" and "."
gh_repo_name :: proc(s: string) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	for c in transmute([]u8)s {
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'
		if ok do append(&out, c)
		else if len(out) > 0 && out[len(out) - 1] != '-' do append(&out, '-')
	}
	return strings.trim(string(out[:]), "-.")
}

@(private = "file") publish_name: string
@(private = "file") publish_flag: string

gh_publish_picker :: proc() {
	if project_root == "" do return
	if gh.user == "" {
		gh_login()
		return
	}
	if git_branch == "" && !git_init() do return
	if publish_name == "" do publish_name = strings.clone(gh_repo_name(filepath.base(git_root)))
	if publish_name == "" {
		gh_publish_rename()
		return
	}
	items := make([dynamic]Pick)
	full := fmt.tprintf("%s/%s", gh.user, publish_name)
	append(&items, Pick{label = strings.clone("非公開で作る"), detail = fmt.aprintf("%s  自分だけが見られます", full), path = strings.clone("--private")})
	append(&items, Pick{label = strings.clone("公開で作る"), detail = fmt.aprintf("%s  誰でも見られます", full), path = strings.clone("--public")})
	append(&items, Pick{label = strings.clone("名前を変える…"), path = strings.clone("")})
	picker_open(.Publish, "GitHub にリポジトリを作ってプッシュ…", items)
}

@(private = "file")
gh_publish_rename :: proc() {
	prompt_open("GitHub でのリポジトリ名 (英数字と - _ .)", 0xf09b, publish_name, proc(q: string) {
		delete(publish_name)
		publish_name = strings.clone(gh_repo_name(strings.trim_space(q)))
		if publish_name != "" do gh_publish_picker()
	})
}

gh_publish :: proc(flag: string) {
	if flag == "" {
		gh_publish_rename()
		return
	}
	publish_flag = "--public" if flag == "--public" else "--private"
	create :: proc() {
		git_job("GitHub に作成中…", {"gh", "repo", "create", publish_name, publish_flag, "--source", git_root, "--remote", "origin", "--push"}, proc(ok: bool, out: string) {
			if !ok {
				git_say(job_error(out))
				return
			}
			toast(fmt.tprintf("GitHub に作りました: %s/%s", gh.user, publish_name))
			delete(publish_name)
			publish_name = ""
		})
	}
	if !git_unborn {
		create()
		return
	}
	// a remote needs a first commit
	if ok, msg := git_run("add", "-A", ":/"); !ok {
		git_say(msg)
		return
	}
	git_job("コミット中…", {"git", "commit", "-q", "--allow-empty", "-m", "最初のコミット"}, proc(ok: bool, out: string) {
		if ok do create()
		else if strings.contains(out, "user.email") || strings.contains(out, "user.name") do git_identity()
		else do git_say(job_error(out))
	})
}

// ---------------------------------------------------------------------------
// GitHub account

gh_refresh :: proc() {
	gh.checked = true
	if find_app("gh") == "" do return
	job_start("", {"gh", "config", "get", "-h", "github.com", "user"}, "", proc(ok: bool, out: string) {
		delete(gh.user)
		gh.user = strings.clone(strings.trim_space(out)) if ok else ""
	})
}

GH_LOGIN :: "GitHub にログイン中…"

gh_login :: proc() {
	if find_app("gh") == "" {
		git_say("GitHub との連携には gh (GitHub CLI) を入れてください")
		return
	}
	if job_running(GH_LOGIN) do return
	job_start(GH_LOGIN, {"gh", "auth", "login", "--hostname", "github.com", "--git-protocol", "https", "--web", "--skip-ssh-key"}, "", proc(ok: bool, out: string) {
		if device.on && device.cancel == gh_login_cancel {
			device.cancel = nil
			device_close()
		}
		if !ok {
			git_say(fmt.tprintf("ログインできませんでした: %s", job_error(out)))
			return
		}
		// so that `git push` uses this login, too
		job_start("", {"gh", "auth", "setup-git", "--hostname", "github.com"}, "", proc(ok: bool, out: string) {
			if ok do toast("GitHub にログインしました")
			else do git_say(job_error(out))
			gh_refresh()
		})
	}, proc(line: string) {
		if code := device_code(line); code != "" do device_show("GitHub にログイン", code, "https://github.com/login/device", gh_login_cancel)
	})
}

gh_login_cancel :: proc() {job_cancel(GH_LOGIN)}

// "! First copy your one-time code: ABCD-1234"
device_code :: proc(line: string) -> string {
	i := strings.index(line, "one-time code: ")
	if i < 0 do return ""
	s := strings.trim_space(line[i + len("one-time code: "):])
	return s[:9] if len(s) >= 9 && s[4] == '-' else ""
}

// https://github.com/owner/repo of a remote, "" = not on GitHub
github_url :: proc(remote: string) -> string {
	for p in ([?]string{"https://github.com/", "git@github.com:", "ssh://git@github.com/"}) do if strings.has_prefix(remote, p) {
		return fmt.tprintf("https://github.com/%s", strings.trim_suffix(strings.trim_suffix(remote[len(p):], "/"), ".git"))
	}
	return ""
}

gh_open_web :: proc() {
	if u := github_url(git_remote); u != "" do open_url(u)
	else do toast("GitHub のリポジトリではありません")
}

gh_pull_request :: proc() {
	u := github_url(git_remote)
	switch {
	case u == "": toast("GitHub のリポジトリではありません")
	case git_branch == "main" || git_branch == "master": toast("先に新しいブランチを作って、そこにコミットしてください")
	case !git_upstream || git_ahead > 0: git_say("先にプッシュしてください")
	case: open_url(fmt.tprintf("%s/compare/%s?expand=1", u, uri(git_branch)[len("file://"):]))
	}
}

@(private = "file") clone_to: string

// The user's own repositories to pick from; without a login, an address.
gh_clone_picker :: proc() {
	if gh.user == "" {
		clone_prompt()
		return
	}
	job_start("リポジトリの一覧を取得中…", {"gh", "repo", "list", "--limit", "300", "--json", "nameWithOwner,description,visibility"}, "", proc(ok: bool, out: string) {
		if !ok {
			toast(job_error(out))
			clone_prompt()
			return
		}
		v, _ := json.parse(transmute([]u8)out, allocator = context.temp_allocator)
		items := make([dynamic]Pick)
		append(&items, Pick{label = strings.clone("URL を入力…"), path = strings.clone("")})
		list, _ := v.(json.Array)
		for r in list {
			private := str(obj(r, "visibility")) != "PUBLIC"
			append(&items, Pick{
				label = strings.clone(str(obj(r, "nameWithOwner"))),
				detail = fmt.aprintf("%s%s", "非公開  " if private else "", str(obj(r, "description"))),
				path = fmt.aprintf("https://github.com/%s.git", str(obj(r, "nameWithOwner"))),
			})
		}
		picker_open(.Clone, "クローンするリポジトリ…", items)
	})
}

clone_prompt :: proc() {
	prompt_open("クローンする URL か owner/repo", 0xf09b, "", proc(q: string) {git_clone(strings.trim_space(q))})
}

// "owner/repo" is GitHub; anything git could read as an option or a helper program is refused.
clone_url :: proc(s: string) -> string {
	if strings.has_prefix(s, "-") || strings.contains(s, "::") do return ""
	if strings.contains(s, "://") || strings.contains(s, "@") do return s
	if strings.count(s, "/") == 1 && gh_repo_name(s) == strings.concatenate({filepath.dir(s), "-", filepath.base(s)}, context.temp_allocator) do return fmt.tprintf("https://github.com/%s.git", s)
	return ""
}

git_clone :: proc(address: string) {
	if address == "" {
		clone_prompt()
		return
	}
	u := clone_url(address)
	name := strings.trim_suffix(filepath_base(u), ".git")
	if i := strings.last_index_byte(name, ':'); i >= 0 do name = name[i + 1:]
	if u == "" || name == "" || name == "." || name == ".." {
		toast("その URL は使えません")
		return
	}
	parent := filepath.dir(project_root) if project_root != "" else os.get_env("HOME", context.temp_allocator)
	dest := pj(parent, name)
	if os.exists(dest) {
		toast(fmt.tprintf("すでにあります: %s", dest))
		return
	}
	delete(clone_to)
	clone_to = strings.clone(dest)
	job_start(fmt.tprintf("%s をクローン中…", name), {"git", "clone", "--", u, dest}, parent, proc(ok: bool, out: string) {
		if !ok do toast(job_error(out))
		else do switch_project(clone_to)
	})
}

// ---------------------------------------------------------------------------
// The panel

git_more_menu :: proc() {
	menu_open(app.mx, app.my, {
		cmd_item("git: リモートを確認 (フェッチ)"),
		cmd_item("git: プルして統合 (マージ)"),
		cmd_item("git: コミットの履歴", sep = true),
		cmd_item("ブランチを切り替え"),
		cmd_item("git: 変更を退避 (stash)", sep = true),
		cmd_item("git: 退避した変更を戻す"),
		cmd_item("git: 最後のコミットに加える (amend)"),
		cmd_item("git: 最後のコミットを取り消す"),
		cmd_item("GitHub: PR・Issue・Actions の一覧", sep = true),
		cmd_item("GitHub: プルリクエストを作る"),
		cmd_item("GitHub: ブラウザで開く"),
		cmd_item("GitHub: リポジトリをクローン"),
	})
}

git_file_menu :: proc(x, y: f32, i: int) {
	rows := git_rows()
	if i < 0 || i >= len(rows) || rows[i].kind != .File do return
	app.panel_sel = i
	menu_open(x, y, {
		{label = "差分を見る", key = "Enter", run = proc() {if r := git_rows(); app.panel_sel < len(r) do git_row_diff(r[app.panel_sel])}},
		{label = "ファイルを開く", key = "O", run = proc() {if r := git_rows(); app.panel_sel < len(r) do git_row_open(r[app.panel_sel])}},
		{label = "このファイルの履歴", run = proc() {hist_open(menu.path)}},
		{label = "ステージから外す" if rows[i].staged else "ステージする", key = "Space", run = proc() {if r := git_rows(); app.panel_sel < len(r) do git_toggle_stage(r[app.panel_sel])}},
		{label = "変更を破棄 (ゴミ箱へ)", run = proc() {if r := git_rows(); app.panel_sel < len(r) do git_discard(menu.path, r[app.panel_sel].staged)}, sep = true},
	}, git_changes[rows[i].change].path)
}

git_row_at :: proc(y: f32) -> int {
	if y < git_top do return -1
	return int((y - git_top + app.panel_scroll) / (PANEL_ROW * app.S))
}

git_panel_click :: proc(x, y: f32) {
	rows := git_rows()
	i := git_row_at(y)
	if git_branch == "" || i < 0 || i >= len(rows) do return
	app.panel_sel = i
	if x > app.panel.x + app.panel.w - 34 * app.S do git_toggle_stage(rows[i])
	else do git_row_diff(rows[i])
}

// ↑↓ move, Space stages / unstages, Enter shows the diff, o opens the file, c commits, p pushes.
git_panel_key :: proc(ev: Ev) {
	rows := git_rows()
	app.panel_sel = clamp(app.panel_sel, 0, len(rows) - 1)
	switch ev.key {
	case K_ESCAPE: app.panel_focus = false
	case K_UP: app.panel_sel = max(app.panel_sel - 1, 0)
	case K_DOWN: app.panel_sel = min(app.panel_sel + 1, len(rows) - 1)
	case ' ': git_toggle_stage(rows[app.panel_sel])
	case 'c': git_commit_prompt()
	case 'p': git_push()
	case K_RETURN, K_KP_ENTER: git_row_diff(rows[app.panel_sel])
	case 'o': git_row_open(rows[app.panel_sel])
	}
	panel_scroll_to_sel(git_top)
}

// Muted text over several lines; returns the y below it.
panel_note :: proc(y: f32, s: string, c: Color) -> f32 {
	S := app.S
	small := app.ui - i32(S)
	y := y
	for l in ai_wrap(s, app.panel.w - 24 * S, small, true) {
		text(app.panel.x + 12 * S, y + 14 * S, l, small, c)
		y += 19 * S
	}
	return y + 4 * S
}

draw_git_panel :: proc() {
	S := app.S
	r := app.panel
	small := app.ui - i32(S)
	x, w := r.x + 8 * S, r.w - 16 * S
	y := r.y + PANEL_TOP * S + 2 * S
	set_clip(r)
	defer reset_clip()
	full :: proc(y: ^f32, label: string, icon: rune, run: proc(), primary := false, enabled := true) {
		ui_button(app.panel.x + 8 * app.S, y^, label, run, primary, app.panel.w - 16 * app.S, icon, enabled)
		y^ += 34 * app.S
	}

	if !gh.checked do gh_refresh()
	// account
	if gh.user != "" {
		draw_glyph_c(x + 4 * S, y + 18 * S, 0xf09b, app.ui, col("text.muted"))
		text(x + 24 * S, y + 18 * S, gh.user, small, col("text.muted"))
		y += 28 * S
	} else do full(&y, "GitHub にログイン", 0xf09b, gh_login, enabled = !job_running(GH_LOGIN))

	if git_note != "" do y = panel_note(y, git_note, col("error"))
	git_top = y
	if git_branch == "" {
		if project_root != "" {
			y = panel_note(y, "このフォルダはまだ git で管理されていません。", col("text.muted"))
			full(&y, "リポジトリを作る", 0xe702, proc() {git_init()}, true, !git_busy)
			full(&y, "作って GitHub に公開…", 0xf09b, gh_publish_picker, enabled = !git_busy)
		} else do full(&y, "フォルダを開く", 0xf07c, open_folder_prompt)
		full(&y, "GitHub からクローン…", 0xf019, gh_clone_picker)
		return
	}

	// message
	field := Rect{x, y, w, 30 * S}
	rrect(field, 6 * S, col("element.hover") if contains(field, app.mx, app.my) else col("editor.background"))
	rrect(field, 6 * S, col("border"), max(S, 1))
	set_clip({field.x, field.y, field.w - 6 * S, field.h})
	hint := git_default_msg() if len(git_changes) > 0 else "コミットメッセージ"
	text(field.x + 10 * S, baseline(field, small), git_msg if git_msg != "" else hint, small, col("text") if git_msg != "" else col("text.placeholder"))
	set_clip(r)
	append(&status_buttons, Ui_Button{field, git_message_prompt, 0})
	y += 36 * S

	rows := git_rows()
	half := (w - 6 * S) / 2
	some := len(git_changes) > 0 && !git_busy
	ui_button(x, y, "コミット" if rows[0].n > 0 else "すべてコミット", proc() {git_commit()}, true, half, 0xf00c, some)
	ui_button(x + half + 6 * S, y, "＋プッシュ", proc() {git_commit(push = true)}, false, half, 0xf0ee, some)
	y += 34 * S
	if git_remote == "" do full(&y, "GitHub に公開…", 0xf09b, gh_publish_picker, enabled = !git_busy)
	else {
		third := (w - 34 * S - 12 * S) / 2
		pull := "プル" if git_behind == 0 else fmt.tprintf("プル %d", git_behind)
		push := "プッシュ" if git_ahead == 0 else fmt.tprintf("プッシュ %d", git_ahead)
		ui_button(x, y, pull, proc() {git_pull()}, git_behind > 0, third, 0xf063, !git_busy)
		ui_button(x + third + 6 * S, y, push, git_push, git_ahead > 0, third, 0xf062, !git_busy && !git_unborn)
		ui_button(x + 2 * third + 12 * S, y, "…", git_more_menu, w = 34 * S)
		y += 34 * S
	}

	git_top = y
	area := Rect{r.x, y, r.w - 1, r.y + r.h - y}
	rh := PANEL_ROW * S
	app.panel_scroll = min(app.panel_scroll, max(f32(len(rows)) * rh - area.h, 0))
	for g, i in rows {
		y := y + f32(i) * rh - app.panel_scroll
		if y + rh < area.y do continue
		if y > r.y + r.h do break
		set_clip(area)
		row := Rect{r.x + 4 * S, y, r.w - 8 * S, rh}
		hot := contains(row, app.mx, app.my) && contains(area, app.mx, app.my)
		if app.panel_focus && i == app.panel_sel do rrect(row, 5 * S, col("element.selected"))
		else if hot do rrect(row, 5 * S, col("element.hover"))
		bl := baseline(row, app.ui)
		if g.kind == .File || g.n > 0 {
			mark := "−" if g.staged else "+"
			text(row.x + row.w - 20 * S, bl, mark, app.ui, col("text") if hot else col("text.muted"))
		}
		set_clip({area.x, area.y, area.w - 30 * S, area.h}) // long names stop before the +/− column
		if g.kind != .File {
			text(row.x + 8 * S, bl, fmt.tprintf("%s (%d)", "ステージ済み" if g.staged else "変更", g.n), small, col("text.muted"))
			continue
		}
		c := git_changes[g.change]
		code := c.x if g.staged else c.y
		kc := col("modified")
		if code == 'A' || code == '?' do kc = col("created")
		else if code == 'D' || code == 'U' do kc = col("deleted")
		text(row.x + 10 * S, bl, fmt.tprintf("%c", rune(code)), app.ui, kc)
		tx := row.x + 28 * S
		tx += text(tx, bl, filepath.base(c.path), app.ui, col("text")) + 8 * S
		if d := rel_path(filepath.dir(c.path)); d != "" do text(tx, bl, d, small, col("text.muted"))
	}
}
