package main

import "core:encoding/json"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
ENV_KEYS :: [6]string{"PATH", "HOME", "XDG_STATE_HOME", "SHELL", "XDG_DATA_HOME", "GIT_CONFIG_GLOBAL"}

// A folder with bin/ on PATH, and nothing of the real home folder in reach.
test_env :: proc() -> (dir: string, old: [6]string) {
	for k, i in ENV_KEYS do old[i] = os.get_env(k, context.temp_allocator)
	dir, _ = os.make_directory_temp("", "seoritsu-ai-*", context.temp_allocator)
	for d in ([?]string{"bin", "proj", "state"}) do os.make_directory_all(pj(dir, d))
	os.set_env("PATH", strings.concatenate({pj(dir, "bin"), ":/usr/bin:/bin"}, context.temp_allocator))
	os.set_env("HOME", dir)
	os.set_env("XDG_STATE_HOME", pj(dir, "state"))
	os.set_env("SHELL", "/bin/sh")
	os.set_env("XDG_DATA_HOME", pj(dir, "data"))
	os.set_env("GIT_CONFIG_GLOBAL", pj(dir, ".gitconfig")) // makepkg sets it to /dev/null
	return
}

test_env_end :: proc(dir: string, old: [6]string) {
	for k, i in ENV_KEYS do if old[i] != "" do os.set_env(k, old[i])
	else do os.unset_env(k)
	os.remove_all(dir)
}

test_exe :: proc(dir, name, script: string) {
	p := pj(dir, "bin", name)
	_ = os.write_entire_file(p, transmute([]u8)strings.concatenate({"#!/bin/sh\n", script}, context.temp_allocator))
	_ = os.chmod(p, os.Permissions_All)
}

@(private = "file")
ai_reset :: proc(kind: AI_Kind, dir: string) {
	ai = {kind = kind}
	app.bufs, app.files, app.mode, app.S = nil, nil, .Edit, 1
	project_root = pj(dir, "proj", allocator = context.allocator)
}

@(private = "file")
answer :: proc() -> string {
	for _ in 0 ..< 500 {
		ai_poll()
		if !ai.busy do break
		time.sleep(10 * time.Millisecond)
	}
	return ai.items[len(ai.items) - 1].text
}

@(private = "file")
file :: proc(dir, name: string) -> string {
	data, _ := os.read_entire_file(pj(dir, name), context.temp_allocator)
	return string(data)
}

@(test)
ai_claude :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Claude, dir)
	// `cat` only returns when the question's pipe is really closed
	test_exe(dir, "claude", `cat > "$HOME/q"; printf '%s ' "$@" > "$HOME/args"; pwd > "$HOME/cwd"
echo "some notice" >&2
echo '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"こん"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"にちは"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"tool_use","name":"Read"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text"}}}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"end"}}}'
printf '{"type":"result","subtype":"success","is_error":false,"session_id":"s1"}'
`)
	ai_submit("  質問  ")
	testing.expect(t, ai.busy, "started")
	testing.expect_value(t, answer(), "こんにちは\n\nend")
	testing.expect_value(t, ai.session, "s1")
	testing.expect(t, strings.has_suffix(file(dir, "q"), "\n質問"), "the question arrives on stdin")
	testing.expect_value(t, file(dir, "cwd"), strings.concatenate({project_root, "\n"}, context.temp_allocator))
	args := file(dir, "args")
	for a in ([?]string{"--restricted", "--strict-mcp-config", "--tools Read,Grep,Glob "}) do testing.expect(t, strings.contains(args, a), a)
	ai_submit("続き")
	answer()
	testing.expect(t, strings.contains(file(dir, "args"), "--resume s1"), "the conversation continues")

	test_exe(dir, "claude", `echo '{"type":"result","subtype":"error","is_error":true,"result":"limit reached"}'`)
	ai_submit("x")
	testing.expect_value(t, answer(), "\nエラー: limit reached")
	testing.expect_value(t, ai.session, "") // the next question starts a new conversation
	test_exe(dir, "claude", `echo "not logged in" >&2; exit 1`)
	ai_submit("x")
	testing.expect(t, strings.contains(answer(), "not logged in"), "the reason is shown")
	ai_clear()
}

@(test)
ai_opencode :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Opencode, dir)
	test_exe(dir, "opencode", `cat > "$HOME/q"; printf '%s ' "$@" > "$HOME/args"; printf '%s' "$OPENCODE_CONFIG_CONTENT" > "$HOME/config"; printf '%s' "$OPENCODE_DISABLE_PROJECT_CONFIG" > "$HOME/noproject"
echo " opencode is up to date"
echo '{"type":"tool_use","sessionID":"ses_1","part":{"tool":"read"}}'
echo '{"type":"text","sessionID":"ses_1","part":{"text":"one"}}'
echo '{"type":"text","sessionID":"ses_1","part":{"text":"two"}}'
`)
	ai_submit("q")
	testing.expect_value(t, answer(), "one\n\ntwo")
	testing.expect_value(t, ai.session, "ses_1")
	testing.expect(t, strings.contains(file(dir, "args"), "--standalone --agent seoritsu"), "own server, own agent")
	testing.expect_value(t, file(dir, "noproject"), "1")
	cfg, err := json.parse(transmute([]u8)file(dir, "config"), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "config is JSON")
	testing.expect_value(t, str(obj(obj(obj(obj(cfg, "agent"), "seoritsu"), "permission"), "*")), "deny")
	test_exe(dir, "opencode", `printf '%s ' "$@" > "$HOME/args"; echo '{"type":"error","sessionID":"ses_1","error":{"name":"E","data":{"message":"no model"}}}'`)
	ai_submit("q")
	testing.expect_value(t, answer(), "\nエラー: no model")
	testing.expect(t, strings.contains(file(dir, "args"), "--session ses_1"), "the conversation continued")
	testing.expect_value(t, ai.session, "")

	// stopping reaches the programs the script started
	test_exe(dir, "opencode", `sleep 60 & echo $! > "$HOME/child"; wait`)
	ai_submit("q")
	for _ in 0 ..< 200 {
		if file(dir, "child") != "" do break
		time.sleep(10 * time.Millisecond)
	}
	child := pj("/proc", strings.trim_space(file(dir, "child")), "cmdline")
	alive :: proc(p: string) -> bool {
		d, err := os.read_entire_file(p, context.temp_allocator)
		return err == nil && len(d) > 0 // a zombie has an empty command line
	}
	testing.expect(t, alive(child), "running")
	ai_stop()
	testing.expect(t, !ai.busy && strings.contains(ai.items[len(ai.items) - 1].text, "停止しました"), "stopped")
	for _ in 0 ..< 200 {
		if !alive(child) do break
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !alive(child), "its child is gone too")
	ai_clear()
}

@(test)
ai_agy :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Agy, dir)
	os.make_directory_all(pj(dir, ".ssh"))
	_ = os.write_entire_file(pj(project_root, "a.txt"), transmute([]u8)string("x"))
	test_exe(dir, "agy", `pwd > "$HOME/cwd"; printf '%s\n' "$@" > "$HOME/args"
while [ $# -gt 0 ]; do [ "$1" = --settings ] && printf '%s' "$2" > "$HOME/settings"; shift; done
echo '{"event":"init","conversation_id":"c1"}'
echo '{"event":"step_update","step_update":{"step_index":1,"state":"ACTIVE","step_type":"tool","tool_name":"read_file"}}'
echo '{"event":"step_update","step_update":{"step_index":3,"text_delta":"a"}}'
echo '{"event":"step_update","step_update":{"step_index":3,"text_delta":"b"}}'
echo '{"event":"step_update","step_update":{"step_index":5,"text_delta":"c"}}'
echo '{"event":"result","result":{"conversation_id":"c1","status":"SUCCESS","response":"ab c"}}'
`)
	ai_submit("q")
	testing.expect_value(t, answer(), "ab\n\nc")
	testing.expect_value(t, ai.session, "c1")
	// it runs the hooks of the folder it starts in: never the project
	testing.expect_value(t, strings.trim_space(file(dir, "cwd")), pj(dir, "state/seoritsu/agy"))
	args := file(dir, "args")
	testing.expect(t, !strings.contains(args, "--add-dir"), "adding the project would run its hooks as well")
	testing.expect(t, strings.contains(args, "a.txt"), "it can't list files, so it is told")
	s, err := json.parse(transmute([]u8)file(dir, "settings"), allocator = context.temp_allocator)
	testing.expect(t, err == .None, "settings are JSON")
	deny, _ := obj(obj(s, "permissions"), "deny").(json.Array)
	testing.expect_value(t, len(deny), 5)
	testing.expect_value(t, str(deny[4]), strings.concatenate({"read_file(", pj(dir, ".ssh"), ")"}, context.temp_allocator))
	ai_submit("q")
	answer()
	testing.expect(t, strings.contains(file(dir, "args"), "--conversation\nc1"), "the conversation continues")
	ai_clear()
}

// The choice is saved, switching starts a new conversation, the animation plays once per conversation.
@(test)
ai_choice :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Claude, dir)
	test_exe(dir, "agy", "")
	ai_load()
	testing.expect_value(t, ai.kind, AI_Kind.Agy) // the only one installed
	ai_show()
	testing.expect(t, ai_animating(), "a new conversation starts with the animation")
	ai_submit("q")
	testing.expect(t, !ai_animating(), "which never covers an answer")
	answer()
	ai_set("opencode")
	testing.expect(t, len(ai.items) == 0 && ai_animating(), "another AI: a new conversation")
	ai.kind = .Claude
	ai_load()
	testing.expect_value(t, ai.kind, AI_Kind.Opencode)
	ai.splash = 0
	ai_show()
	testing.expect(t, !ai_animating(), "not again when the panel is reopened")
	ai_clear()
	app.panel_on, app.panel_mode = false, .Files
}

// Every moment of the three animations stays inside its area, and ends with nothing drawn.
@(test)
splash_frames :: proc(t: ^testing.T) {
	W, H :: 200, 160
	buf := make([]u32, W * H, context.temp_allocator)
	saved := cv
	defer cv = saved
	cv = {raw_data(buf), W, H, W, {0, 0, W, H}}
	app.S = 1
	area := Rect{20, 10, 150, 130}
	for kind in AI_Kind {
		testing.expectf(t, len(LOGO_PNG[kind]) > 0, "%v logo", kind)
		for step in 0 ..= 84 {
			for &p in buf do p = 0
			splash_draw(kind, area, f32(step) / 10)
			drawn := false
			for p, i in buf do if p != 0 {
				drawn = true
				testing.expectf(t, contains(area, f32(i % W), f32(i / W)), "%v at %v s draws outside", kind, f32(step) / 10)
				break
			}
			if step > 5 && step < 80 do testing.expectf(t, drawn, "%v at %v s is empty", kind, f32(step) / 10)
			if step == 84 do testing.expectf(t, !drawn, "%v leaves something behind", kind)
		}
		for &p in buf do p = 0
		draw_logo(kind, {100, 80}, 24, 1)
		n := 0
		for p in buf do if p != 0 do n += 1
		testing.expectf(t, n > 200, "%v logo has %v pixels", kind, n)
	}
}

// Changes written in an answer: made in the buffers, one undo step per file, only where allowed.
@(test)
ai_edits :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Claude, dir)
	ai_edit_reset()
	put :: proc(name, text: string) {_ = os.write_entire_file(pj(project_root, name), transmute([]u8)text)}
	put("a.txt", "one\ntwo\nthree\nsame\nsame\n")
	put("keep.txt", "mine")
	os.make_directory_all(pj(project_root, ".git"))
	os.make_directory_all(pj(dir, "outside"))
	_ = os.symlink(pj(dir, "outside"), pj(project_root, "link"))
	_ = os.symlink(pj(project_root, ".git"), pj(project_root, "g"))
	_ = os.symlink(pj(dir, "outside/new.txt"), pj(project_root, "dangling"))

	for p in ([?]string{"a.txt", "./new/deep/b.txt", pj(project_root, "a.txt")}) {
		_, ok := ai_target(p)
		testing.expectf(t, ok, "%s is allowed", p)
	}
	for p in ([?]string{"", ".", "../outside/x", "/etc/passwd", ".git/config", "sub/.git/hooks/x", "link/x", "g/config", "dangling"}) {
		_, ok := ai_target(p)
		testing.expectf(t, !ok, "%s is refused", p)
	}

	// paths from the root of the repository "proj" is a folder of
	from_repo, _ := ai_target("proj/a.txt")
	testing.expect_value(t, from_repo, pj(project_root, "a.txt"))
	from_repo, _ = ai_target("proj/fresh.txt")
	testing.expect_value(t, from_repo, pj(project_root, "fresh.txt"))

	a := open_file(pj(project_root, "a.txt"))
	keep := open_file(pj(project_root, "keep.txt"))
	a.cur, a.anchor = {2, 3}, {2, 3} // after "thr"
	answer_text := "Sure:\n<<<<<<< a.txt\ntwo\n=======\nTWO\n2\n>>>>>>>\n\n<<<<<<< a.txt\none\n=======\n>>>>>>>\n" +
		"<<<<<<< new/b.md\n=======\n# hi\n```\ncode\n```\n>>>>>>>\n" +
		"<<<<<<< a.txt\nsame\n=======\nx\n>>>>>>>\n<<<<<<< a.txt\nnope\n=======\nx\n>>>>>>>\n<<<<<<< ../outside/x\n=======\nx\n>>>>>>>\n<<<<<<< a.txt\nthree\n=======\ncut off"
	testing.expect_value(t, len(ai_parse_edits(answer_text)), 6)
	report := ai_apply(answer_text)
	testing.expect_value(t, buffer_text(a), "TWO\n2\nthree\nsame\nsame\n")
	testing.expect_value(t, a.cur, Pos{2, 3}) // still in "three"
	testing.expect(t, a.dirty, "not saved")
	testing.expect_value(t, file(project_root, "a.txt"), "one\ntwo\nthree\nsame\nsame\n")
	nb := find_buffer(pj(project_root, "new/b.md"))
	testing.expect(t, nb != nil && buffer_text(nb) == "# hi\n```\ncode\n```\n", "new file")
	testing.expect(t, cur_buf() == keep, "the file being edited stays in front")
	testing.expect(t, strings.has_prefix(report, "✓ 3 か所を変更しました (未保存): a.txt, new/b.md"), report)
	for s in ([?]string{"2 か所にあり", "見つかりません", "../outside/x: プロジェクトの外"}) do testing.expect(t, strings.contains(report, s), s)
	testing.expect(t, !os.exists(pj(dir, "outside/x")), "nothing outside")
	testing.expect(t, strings.contains(ai_question("q"), "a.txt is not saved; use this text, not the file on disk]\nTWO"), "the AI gets the unsaved text")

	ai_undo_edits()
	testing.expect_value(t, buffer_text(a), "one\ntwo\nthree\nsame\nsame\n")
	testing.expect(t, !a.dirty && buffer_text(nb) == "", "one step takes everything back")
	ai_apply("<<<<<<< a.txt\ntwo\n=======\nTWO\n>>>>>>>")
	replace(a, {0, 0}, {0, 0}, "typed ")
	ai_undo_edits()
	testing.expect_value(t, buffer_text(a), "typed one\nTWO\nthree\nsame\nsame\n") // edited since: left alone

	// through a real answer: applied when it is complete, not when it breaks off
	BLOCK :: `echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"<<<<<<< keep.txt\nmine\n=======\nyours\n>>>>>>>\n"}}}'`
	test_exe(dir, "claude", BLOCK)
	ai_submit("q")
	answer()
	testing.expect_value(t, buffer_text(keep), "mine")
	test_exe(dir, "claude", BLOCK + "\n" + `echo '{"type":"result","subtype":"success","session_id":"s"}'`)
	ai_submit("q")
	testing.expect(t, strings.contains(answer(), "✓ 1 か所を変更しました"), "summary in the panel")
	testing.expect_value(t, buffer_text(keep), "yours")
	testing.expect(t, strings.contains(ai_question("q"), "[Result of your last changes: ✓"), "and for the AI")
	ai_clear()
	ai_edit_reset()
	app.bufs, app.files, app.tree = nil, nil, nil
	app.panel_on, app.panel_mode = false, .Files
}

@(test)
ai_copilot :: proc(t: ^testing.T) {
	dir, old := test_env()
	defer test_env_end(dir, old)
	ai_reset(.Copilot, dir)
	test_exe(dir, "copilot", `cat > "$HOME/q"; printf '%s ' "$@" > "$HOME/args"
echo "warning: something" >&2
echo '{"type":"assistant.message_start","data":{}}'
echo '{"type":"assistant.message_delta","data":{"deltaContent":"on"}}'
echo '{"type":"assistant.message_delta","data":{"deltaContent":"e"}}'
echo '{"type":"tool.execution_start","data":{"toolName":"view"}}'
echo '{"type":"assistant.message","data":{"content":"one"}}'
echo '{"type":"assistant.message_start","data":{}}'
echo '{"type":"assistant.message_delta","data":{"deltaContent":"two"}}'
echo '{"type":"result","sessionId":"c1","exitCode":0}'`)
	ai_submit("q")
	testing.expect_value(t, answer(), "one\n\ntwo")
	testing.expect_value(t, ai.session, "c1")
	args := file(dir, "args")
	testing.expect(t, strings.contains(args, "--available-tools view grep glob --deny-tool shell write"), args)
	testing.expect(t, strings.contains(args, "--no-custom-instructions --disable-builtin-mcps"), args)
	ai_submit("again")
	answer()
	testing.expect(t, strings.contains(file(dir, "args"), "--session-id c1"), "the conversation continued")
	ai_clear()
}
