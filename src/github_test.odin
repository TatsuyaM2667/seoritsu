package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

// Everything here talks to fake programs or to a repository in a temporary folder, never to GitHub.

@(private = "file")
finish_jobs :: proc() {
	for _ in 0 ..< 1000 {
		job_poll()
		if len(jobs) == 0 do return
		time.sleep(5 * time.Millisecond)
	}
}

@(private = "file")
file :: proc(parts: ..string) -> string {
	data, _ := os.read_entire_file(pj(..parts), context.temp_allocator)
	return string(data)
}
@(private = "file")
write :: proc(path, s: string) {_ = os.write_entire_file(path, transmute([]u8)s)}

@(private = "file")
fresh :: proc(dir: string) {
	app.bufs, app.files, app.mode, app.S, panes = nil, nil, .Edit, 1, nil
	app.input, app.saving, app.format_only, app.toast, app.expanded, app.tree = nil, nil, nil, "", nil, nil
	jobs, git_busy, git_msg, git_note, gh, device = nil, false, "", "", {}, {}
	git_branch, git_root, git_remote, git_status, git_changes = "", "", "", nil, nil
	project_root = pj(dir, "proj", allocator = context.allocator)
	zed.settings, zed.data, zed.config, zed.format_save = nil, pj(dir, "zed", allocator = context.allocator), pj(dir, "zedconf", allocator = context.allocator), true
	test_exe(dir, "xdg-open", `echo "$1" >> "$HOME/opened"`) // no browser window during tests
}

@(private = "file")
fresh_end :: proc() {
	app.bufs, app.files, app.input, app.saving, app.format_only, app.toast, app.expanded, app.tree, app.mode = nil, nil, nil, nil, nil, "", nil, nil, .Edit
	jobs, git_busy, git_msg, git_note, gh, device = nil, false, "", "", {}, {}
	git_branch, git_root, git_remote, git_status, git_changes = "", "", "", nil, nil
	project_root, zed.settings, zed.data, zed.config = "", nil, "", ""
}

@(test)
git_status_head :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, line, branch: string, up, unborn: bool, ahead, behind: int) {
		git_upstream, git_unborn, git_ahead, git_behind = false, false, 0, 0
		git_head(line)
		testing.expect_value(t, git_branch, branch)
		testing.expect_value(t, git_upstream, up)
		testing.expect_value(t, git_unborn, unborn)
		testing.expect_value(t, git_ahead, ahead)
		testing.expect_value(t, git_behind, behind)
	}
	check(t, "main", "main", false, false, 0, 0)
	check(t, "main...origin/main", "main", true, false, 0, 0)
	check(t, "a/b.c...origin/a/b.c [ahead 1, behind 12]", "a/b.c", true, false, 1, 12)
	check(t, "x...origin/x [gone]", "x", false, false, 0, 0)
	check(t, "No commits yet on main", "main", false, true, 0, 0)
	check(t, "HEAD (no branch)", "HEAD", false, false, 0, 0)
	git_branch = ""
}

@(test)
git_buttons :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	proj, other := project_root, pj(dir, "other")
	remote := pj(dir, "remote.git")

	testing.expect(t, git_init(), app.toast)
	testing.expect_value(t, git_branch, "main")
	testing.expect(t, git_unborn, "no commit yet")
	testing.expect(t, strings.contains(file(proj, ".gitignore"), ".env"), "secrets are left out")
	write(pj(proj, "a.txt"), "one\n")
	write(pj(proj, ".env"), "TOKEN=1")

	// without an identity the commit asks for one, then goes on by itself
	git_commit()
	finish_jobs()
	testing.expect_value(t, app.mode, Mode.Prompt)
	prompt.submit("Tester <t@example.com>")
	finish_jobs()
	testing.expect_value(t, git_note, "")
	_, subject := git_run("log", "-1", "--format=%s")
	testing.expect(t, strings.has_prefix(strings.trim_space(subject), "追加: "), subject)
	listed, _ := git_run("ls-files", "--error-unmatch", ".gitignore", "a.txt")
	testing.expect(t, listed, "every file")
	listed, _ = git_run("ls-files", "--error-unmatch", ".env")
	testing.expect(t, !listed, "but not the secrets")

	// push for the first time, then with "commit + push"
	_, _ = git_run("init", "-q", "--bare", "-b", "main", remote)
	_, _ = git_run("remote", "add", "origin", fmt.tprintf("file://%s", remote))
	git_status_refresh()
	testing.expect(t, !git_upstream, "not on the remote yet")
	git_push()
	testing.expect(t, git_busy, "runs in the background")
	finish_jobs()
	testing.expect(t, git_upstream && git_ahead == 0, git_note)
	write(pj(proj, "a.txt"), "two\n")
	git_msg = strings.clone("  -m is no option ")
	git_commit(push = true)
	finish_jobs()
	testing.expect_value(t, git_ahead, 0)
	testing.expect_value(t, git_msg, "")
	_, subject = git_run("log", "-1", "--format=%s", "origin/main")
	testing.expect_value(t, strings.trim_space(subject), "-m is no option")

	// somebody else pushes: a push is refused with a reason, a pull brings it
	_, _ = git_run("clone", "-q", fmt.tprintf("file://%s", remote), other)
	write(pj(other, "b.txt"), "b\n")
	_, _ = git_run("-C", other, "add", "-A")
	_, _ = git_run("-C", other, "commit", "-qm", "theirs")
	_, _ = git_run("-C", other, "push", "-q")
	write(pj(proj, "c.txt"), "c\n")
	git_commit(push = true)
	finish_jobs()
	testing.expect(t, strings.contains(git_note, "先にプル"), git_note)
	git_pull()
	finish_jobs()
	testing.expect(t, strings.contains(git_note, "マージ"), git_note)
	testing.expect(t, !os.exists(pj(proj, "b.txt")), "nothing half merged")
	git_pull(merge = true)
	finish_jobs()
	testing.expect_value(t, git_note, "")
	testing.expect_value(t, file(proj, "b.txt"), "b\n")

	// the last commit comes back as changes, but never one that is already pushed
	git_push()
	finish_jobs()
	git_undo_commit()
	_, subject = git_run("log", "-1", "--format=%s")
	testing.expect(t, strings.has_prefix(subject, "Merge"), "a pushed commit stays")
	write(pj(proj, "a.txt"), "three\n")
	git_commit()
	finish_jobs()
	testing.expect_value(t, git_ahead, 1)
	git_undo_commit()
	testing.expect_value(t, git_ahead, 0)
	testing.expect_value(t, file(proj, "a.txt"), "three\n")

	// discard: old text back, the new one in the trash (undoing the commit left it staged)
	git_discard(pj(proj, "a.txt"), false)
	testing.expect_value(t, file(proj, "a.txt"), "three\n")
	git_discard(pj(proj, "a.txt"), true)
	testing.expect_value(t, file(proj, "a.txt"), "two\n")
	testing.expect_value(t, git_rows()[0].n, 0)
	write(pj(proj, "new.txt"), "n")
	_, _ = git_run("add", "new.txt")
	git_discard(pj(proj, "new.txt"), true)
	testing.expect_value(t, len(git_changes), 0)
	testing.expect_value(t, file(dir, "data/Trash/files/a.txt"), "three\n")

	// an unsaved file stops the commit
	b := fbuf("x")
	b.path, b.dirty = pj(proj, "a.txt"), true
	write(pj(proj, "a.txt"), "four\n")
	git_commit()
	testing.expect(t, len(jobs) == 0 && strings.contains(git_note, "未保存"), git_note)
}

@(test)
github_login_publish_clone :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	write(pj(dir, ".gitconfig"), "[user]\n\tname = T\n\temail = t@t\n")
	test_exe(dir, "gh", `echo "$*" >> "$HOME/gh"
case "$1 $2" in
"auth login") echo "! First copy your one-time code: AB12-CD34"; echo "Open this URL"; while [ ! -e "$HOME/go" ]; do sleep 0.01; done; touch "$HOME/in" ;;
"config get") [ -e "$HOME/in" ] && echo octo ;;
"repo create") [ "$3" = taken ] && { echo "GraphQL: Name already exists on this account" >&2; exit 1; }; git -C "$6" remote add origin https://github.com/octo/x.git ;;
"repo list") echo '[{"nameWithOwner":"octo/one","description":"d","visibility":"PRIVATE"}]' ;;
esac`)
	gh_publish_picker() // not signed in: that comes first
	for _ in 0 ..< 500 do if !device.on {
		job_poll()
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, device.code, "AB12-CD34")
	write(pj(dir, "go"), "")
	finish_jobs()
	testing.expect(t, !device.on, "the card closes itself")
	testing.expect_value(t, gh.user, "octo")
	testing.expect(t, strings.contains(file(dir, "gh"), "auth setup-git"), "git uses the login")
	testing.expect_value(t, strings.trim_space(file(dir, "opened")), "https://github.com/login/device")

	// "stop" ends gh
	os.remove(pj(dir, "go"))
	gh_login()
	for _ in 0 ..< 500 do if !device.on {
		job_poll()
		time.sleep(2 * time.Millisecond)
	}
	device_close()
	finish_jobs()
	testing.expect_value(t, len(jobs), 0)

	// a folder without git: repository, first commit and GitHub in one go
	write(pj(project_root, "a.txt"), "a")
	gh_publish_picker()
	testing.expect_value(t, app.pick_kind, Picker_Kind.Publish)
	gh_publish("--private")
	finish_jobs()
	testing.expect(t, strings.contains(file(dir, "gh"), fmt.tprintf("repo create proj --private --source %s --remote origin --push", git_root)), file(dir, "gh"))
	testing.expect_value(t, git_remote, "https://github.com/octo/x.git")
	testing.expect(t, !git_unborn, "there is a commit")

	testing.expect_value(t, gh_repo_name("日本 my app!"), "my-app")
	testing.expect_value(t, github_url("git@github.com:o/r.git"), "https://github.com/o/r")
	testing.expect_value(t, github_url("https://gitlab.com/o/r"), "")
	testing.expect_value(t, clone_url("o/r"), "https://github.com/o/r.git")
	for bad in ([?]string{"--upload-pack=x", "ext::sh -c x", "a/b/c", "x"}) do testing.expect_value(t, clone_url(bad), "")
	gh_clone_picker()
	finish_jobs()
	testing.expect_value(t, app.pick_kind, Picker_Kind.Clone)
	app.mode = .Edit
}

@(test)
formatting :: proc(t: ^testing.T) {
	// whatever the formatter returns, the buffer must end up with exactly that
	cases := [][2]string {
		{"a\nb\nc\n", "a\nB\nc\n"}, {"a\n", "a\n"}, {"a", "a\n"}, {"a\n\n\n", "a\n"}, {"", "x\ny"},
		{"x\ny", "y"}, {"a\nb", "b\na"}, {"a\na\na\n", "a\na\n"}, {"a\nb\n", "\na\nb\n"}, {"q\nw\ne", "q"},
	}
	for c in cases {
		b := fbuf(c[0])
		b.cur = {len(b.lines) - 1, 0}
		apply_formatted(b, c[1])
		testing.expect_value(t, buffer_text(b), c[1])
		undo(b)
		testing.expect_value(t, buffer_text(b), c[0])
	}

	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	defer {servers = nil}
	test_exe(dir, "gofmt", `tr a-z A-Z`)
	test_exe(dir, "rustfmt", `echo "error: line 1 is broken" >&2; exit 1`)
	b := fbuf("ab\n")
	b.path = strings.clone(pj(project_root, "x.go"))
	b.dirty = true
	save(b)
	testing.expect_value(t, file(b.path), "") // formatted first, saved after
	finish_jobs()
	testing.expect_value(t, file(b.path), "AB\n")

	// a broken file is saved as it is
	r := fbuf("fn (\n")
	r.path = strings.clone(pj(project_root, "x.rs"))
	r.dirty = true
	save(r)
	finish_jobs()
	testing.expect_value(t, file(r.path), "fn (\n")
	testing.expect(t, strings.contains(app.toast, "line 1 is broken"), app.toast)

	// switched off
	format_toggle()
	b = fbuf("cd\n")
	b.path = strings.clone(pj(project_root, "y.go"))
	b.dirty = true
	save(b)
	testing.expect_value(t, file(b.path), "cd\n")

	// Prettier configs that would run the project's programs
	sub := pj(project_root, "s")
	os.make_directory_all(sub)
	p := pj(sub, "a.ts")
	testing.expect_value(t, prettier_code_config(p), "")
	code :: proc(sub, p, name, text: string) -> bool {
		write(pj(sub, name), text)
		defer os.remove(pj(sub, name))
		return prettier_code_config(p) != ""
	}
	testing.expect(t, !code(sub, p, ".prettierrc", `{"semi": false}`), "plain JSON")
	testing.expect(t, !code(sub, p, ".prettierrc", "semi: false\n"), "plain YAML")
	testing.expect(t, code(sub, p, ".prettierrc", `{"plugins": ["./x.js"]}`), "plugin")
	testing.expect(t, code(sub, p, ".prettierrc", `{"\u0070lugins": ["./x.js"]}`), "escaped plugin")
	testing.expect(t, code(sub, p, ".prettierrc", `"@org/config"`), "shared config")
	testing.expect(t, code(sub, p, "prettier.config.mjs", ""), "a program")
	testing.expect(t, code(project_root, p, ".prettierrc.js", ""), "in a parent folder")
	testing.expect(t, code(sub, p, "package.json", `{"prettier": "./evil.js"}`), "package.json names a module")
	testing.expect(t, !code(sub, p, "package.json", `{"name": "x"}`), "package.json without Prettier")
}

@(test)
extensions_and_themes :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	fresh(dir)
	defer fresh_end()
	defer {
		ext = {}
		theme_defaults()
		load_languages()
	}
	pack := pj(dir, "pack")
	os.make_directory_all(pj(pack, "themes"))
	os.make_directory_all(pj(pack, "languages/foo"))
	write(pj(pack, "extension.toml"), "id = \"foo\"\nname = \"Foo\"\nversion = \"1.2.0\"\n")
	write(pj(pack, "languages/foo/config.toml"), "name = \"Foo\"\npath_suffixes = [\"foo\"]\nline_comments = [\"%% \"]\n")
	write(pj(pack, "themes/t.json"), `{"themes":[{"name":"Foo Dark","appearance":"dark","style":{"editor.background":"#102030ff","editor.foreground":"#aabbccff","text":null,"syntax":{"keyword":{"color":"#ff0000ff"}}}}]}`)
	test_exe(dir, "curl", `for a; do o="$p"; p="$a"; [ "$o" = -o ] && f="$a"; done
echo "$p" >> "$HOME/urls"
[ -e "$HOME/offline" ] && exit 6
if [ -n "$f" ]; then tar -czf "$f" -C "$HOME/pack" .; else echo '{"data":[
{"id":"foo","name":"Foo","version":"1.2.0","description":"d","provides":["themes"],"download_count":5},
{"id":"big","name":"Big","version":"0.1.0","description":"d","provides":["context-servers"],"download_count":9},
{"id":"../evil","name":"E","version":"1","provides":[]},{"id":"ok","name":"E","version":"../../x","provides":[]}]}'; fi`)
	theme_defaults()
	load_languages()
	testing.expect(t, language_for("a.foo") == nil, "unknown at first")
	b := fbuf("x")
	b.path = strings.clone(pj(project_root, "a.foo"))

	ext_search("f&o/o")
	finish_jobs()
	testing.expect(t, strings.contains(file(dir, "urls"), "filter=f%26o%2Fo"), file(dir, "urls"))
	testing.expect_value(t, len(ext.list), 2) // the two with a path in them are refused
	testing.expect(t, ext.list[0].id == "big" && !ext.list[0].usable, "popular first, unusable marked")

	ext_install(ext.list[1])
	finish_jobs()
	owner, version := ext_installed("foo")
	testing.expect(t, owner == "ours" && version == "1.2.0", app.toast)
	testing.expect(t, b.lang != nil && b.lang.name == "Foo", "open files get the language")
	testing.expect_value(t, app.pick_kind, Picker_Kind.Theme) // it brought a theme: offered at once
	app.mode = .Edit

	seen := theme["editor.background"].a
	theme_set("Foo Dark")
	testing.expect_value(t, theme["editor.background"].r, 0x10)
	testing.expect_value(t, theme["editor.background"].a, seen) // still translucent
	testing.expect_value(t, syntax[.Keyword].r, 0xff)
	testing.expect_value(t, syntax[.Text].r, 0xaa)

	// a failed update leaves the installed one alone
	write(pj(dir, "offline"), "")
	ext_install(ext.list[1])
	finish_jobs()
	owner, _ = ext_installed("foo")
	testing.expect_value(t, owner, "ours")

	ext_remove("foo")
	owner, _ = ext_installed("foo")
	testing.expect_value(t, owner, "")
	testing.expect(t, b.lang == nil, "and lose it again")
	theme_set("")
}

@(test)
copilot_text :: proc(t: ^testing.T) {
	defer copilot = {}
	defer {app.bufs, app.mode = nil, .Edit}
	b := fbuf("let x = f()\n")
	suggest :: proc(b: ^Buffer, a: Pos, z: int, text: string) {
		copilot_clear()
		copilot.sug_buf, copilot.a, copilot.tail = b, a, len(b.lines[a.line]) - z
		copilot.text = strings.clone(text)
		copilot.raw = strings.clone("{}")
	}
	type :: proc(b: ^Buffer, s: string) {
		b.cur = replace(b, b.cur, b.cur, s)
		b.anchor = b.cur
	}
	b.cur, b.anchor = {0, 10}, {0, 10}
	suggest(b, {0, 0}, 11, "let x = f(a, b)") // the ")" is already there
	rest, ok := copilot_ghost(b)
	testing.expect_value(t, rest, "a, b")
	type(b, "a,")
	rest, ok = copilot_ghost(b)
	testing.expect_value(t, rest, " b") // typed along
	testing.expect(t, copilot_accept(b), "accepted")
	testing.expect_value(t, line_str(b, 0), "let x = f(a, b)")
	testing.expect_value(t, b.cur, Pos{0, 14})
	testing.expect(t, !copilot_accept(b), "only once")

	b = fbuf("if x {\n")
	b.cur, b.anchor = {0, 6}, {0, 6}
	suggest(b, {0, 0}, 6, "if x {\n\treturn\n}")
	testing.expect(t, copilot_accept(b), "several lines")
	testing.expect_value(t, buffer_text(b), "if x {\n\treturn\n}\n")

	b = fbuf("ab")
	b.cur, b.anchor = {0, 2}, {0, 2}
	suggest(b, {0, 0}, 2, "abc")
	type(b, "x")
	_, ok = copilot_ghost(b)
	testing.expect(t, !ok, "something else was typed")

	for name in ([?]string{".env", ".env.local", "id_rsa", "server.pem", "secrets.yml", ".npmrc", "MyCredentials.json", "prod.tfvars"}) {
		testing.expect(t, !copilot_allowed(&Buffer{path = name}), name)
	}
	testing.expect(t, copilot_allowed(&Buffer{path = "/a/main.odin"}), "code")
}

// What goes to the server and what comes back, without the server.
@(test)
copilot_talk :: proc(t: ^testing.T) {
	defer copilot = {}
	defer {app.bufs, app.mode, app.toast = nil, .Edit, ""}
	fd: [2]posix.FD
	posix.pipe(&fd)
	defer {posix.close(fd[0]); posix.close(fd[1])}
	posix.fcntl(fd[0], .SETFL, posix.fcntl(fd[0], .GETFL) | i32(posix.O_NONBLOCK))
	sent :: proc(fd: posix.FD) -> string {
		buf := make([]u8, 65536, context.temp_allocator)
		n := posix.read(fd, &buf[0], len(buf))
		return string(buf[:max(n, 0)])
	}
	type :: proc(b: ^Buffer, s: string) {
		copilot_tick() // sees the old text first
		b.cur = replace(b, b.cur, b.cur, s)
		b.anchor = b.cur
		copilot_tick()
		time.sleep(150 * time.Millisecond)
		copilot_tick()
	}
	b := fbuf("let x\n")
	b.path = "/tmp/a.js"
	b.cur, b.anchor = {0, 5}, {0, 5}
	copilot = {}
	copilot.srv = new(Server)
	copilot.srv^ = {in_fd = fd[1], ready = true}
	copilot.state = .Signed_Out
	type(b, " ")
	testing.expect_value(t, sent(fd[0]), "") // nothing leaves before the login
	copilot_status("OK")
	type(b, "=")
	out := sent(fd[0])
	testing.expect(t, strings.contains(out, "textDocument/didOpen") && strings.contains(out, `let x =\n`), out)
	testing.expect(t, strings.contains(out, "textDocument/inlineCompletion"), out)
	req := Req{kind = .Copilot_Suggest, buf = b, version = b.version}
	item := `{"result":{"items":[{"insertText":"let x = 1","range":{"start":{"line":0,"character":0},"end":{"line":0,"character":7}},"command":{"command":"accepted","arguments":["id"]}}]}}`
	copilot_reply(req, json.parse(transmute([]u8)item, parse_integers = true, allocator = context.temp_allocator) or_else nil)
	rest, _ := copilot_ghost(b)
	testing.expect_value(t, rest, " 1")
	testing.expect(t, copilot_accept(b), "Tab")
	testing.expect(t, strings.contains(sent(fd[0]), `"command":"accepted"`), "the server hears about it")
	copilot_reply(req, json.parse(transmute([]u8)item, parse_integers = true, allocator = context.temp_allocator) or_else nil)
	_, late := copilot_ghost(b)
	testing.expect(t, !late, "an answer for older text is dropped")

	b = fbuf("KEY\n")
	b.path = "/tmp/.env"
	b.cur, b.anchor = {0, 3}, {0, 3}
	type(b, "=")
	testing.expect_value(t, sent(fd[0]), "") // secrets stay here
}
