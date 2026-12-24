package main

// GitHub as a tab: pull requests, issues and Actions runs of this repository, through `gh`.
// A click on a row shows what can be done with it.

import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:time"

GH_List :: enum {Pulls, Issues, Runs}
GH_State :: enum {None, Good, Bad, Waiting}

GH_Item :: struct {
	id:               string, // number of a pull request / issue, id of a run
	title, meta, url: string,
	state:            GH_State,
}

GH_View :: struct {
	list:       GH_List,
	items:      [GH_List][dynamic]GH_Item,
	busy, seen: [GH_List]bool,
	note:       [GH_List]string,
}

GH_LISTS := [GH_List]string{.Pulls = "プルリクエスト", .Issues = "Issue", .Runs = "Actions"}

gh_items_clear :: proc(list: ^[dynamic]GH_Item) {
	for i in list do for s in ([?]string{i.id, i.title, i.meta, i.url}) do delete(s)
	clear(list)
}

gh_view_clear :: proc(g: ^GH_View) {
	for l in GH_List {
		gh_items_clear(&g.items[l])
		delete(g.items[l])
		delete(g.note[l])
	}
	g^ = {}
}

gh_view_open :: proc() {
	if github_url(git_remote) == "" {
		toast("GitHub のリポジトリではありません")
		return
	}
	v, _ := view_open(.GitHub, "GitHub")
	gh_view_load(v)
}

gh_view_load :: proc(v: ^Tab_View) {
	g := &v.gh
	if g.busy[g.list] do return
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, "gh")
	switch g.list {
	case .Pulls: append(&argv, "pr", "list", "-L", "50", "--json", "number,title,author,headRefName,isDraft,reviewDecision,statusCheckRollup,updatedAt,url")
	case .Issues: append(&argv, "issue", "list", "-L", "50", "--json", "number,title,author,labels,updatedAt,url")
	case .Runs: append(&argv, "run", "list", "-L", "30", "--json", "databaseId,displayTitle,status,conclusion,headBranch,workflowName,createdAt,url")
	}
	j := job_start("", argv[:], project_root, proc(ok: bool, out: string) {
		l := GH_List(job_now.version)
		for v in all_views() do if v.kind == .GitHub {
			v.gh.busy[l], v.gh.seen[l] = false, true
			delete(v.gh.note[l])
			v.gh.note[l] = strings.clone("" if ok else job_error(out))
			if ok do gh_view_parse(&v.gh, l, out)
		}
	})
	if j != nil do j.version, g.busy[g.list] = int(g.list), true
}

gh_view_parse :: proc(g: ^GH_View, l: GH_List, out: string) {
	gh_items_clear(&g.items[l])
	v, _ := json.parse(transmute([]u8)out, parse_integers = true, allocator = context.temp_allocator)
	arr, _ := v.(json.Array)
	for x in arr {
		it := GH_Item{url = strings.clone(str(obj(x, "url")))}
		who := str(obj(obj(x, "author"), "login"))
		switch l {
		case .Pulls:
			it.id, it.title = fmt.aprint(num(obj(x, "number"))), strings.clone(str(obj(x, "title")))
			it.state = gh_checks(obj(x, "statusCheckRollup"))
			review := ""
			switch str(obj(x, "reviewDecision")) {
			case "APPROVED": review = "   承認済み"
			case "CHANGES_REQUESTED": review = "   修正の依頼あり"
			case "REVIEW_REQUIRED": review = "   レビュー待ち"
			}
			draft, _ := obj(x, "isDraft").(json.Boolean)
			it.meta = fmt.aprintf("#%s   %s   %s   %s%s%s", it.id, who, str(obj(x, "headRefName")), gh_ago(str(obj(x, "updatedAt"))), "   下書き" if draft else "", review)
		case .Issues:
			it.id, it.title = fmt.aprint(num(obj(x, "number"))), strings.clone(str(obj(x, "title")))
			names := make([dynamic]string, context.temp_allocator)
			labels, _ := obj(x, "labels").(json.Array)
			for n in labels do append(&names, str(obj(n, "name")))
			it.meta = fmt.aprintf("#%s   %s   %s   %s", it.id, who, gh_ago(str(obj(x, "updatedAt"))), strings.join(names[:], ", ", context.temp_allocator))
		case .Runs:
			it.id, it.title = fmt.aprint(num(obj(x, "databaseId"))), strings.clone(str(obj(x, "displayTitle")))
			it.state = .Waiting
			if str(obj(x, "status")) == "completed" do switch str(obj(x, "conclusion")) {
			case "success": it.state = .Good
			case "skipped", "neutral", "cancelled": it.state = .None
			case: it.state = .Bad
			}
			it.meta = fmt.aprintf("%s   %s   %s", str(obj(x, "workflowName")), str(obj(x, "headBranch")), gh_ago(str(obj(x, "createdAt"))))
		}
		append(&g.items[l], it)
	}
}

// One state for all checks of a pull request: check runs have status + conclusion, old commit statuses `state`.
gh_checks :: proc(v: json.Value) -> GH_State {
	arr, _ := v.(json.Array)
	out := GH_State.None
	for c in arr {
		s := str(obj(c, "state"))
		if s == "" do s = str(obj(c, "conclusion")) if str(obj(c, "status")) == "COMPLETED" else "PENDING"
		switch s {
		case "SUCCESS": if out == .None do out = .Good
		case "SKIPPED", "NEUTRAL":
		case "PENDING", "EXPECTED": out = .Waiting
		case: return .Bad
		}
	}
	return out
}

@(private = "file")
gh_ago :: proc(iso: string) -> string {
	t, n := time.iso8601_to_time_utc(iso)
	return ago(time.to_unix_seconds(t)) if n > 0 else ""
}

@(private = "file")
gh_picked :: proc() -> (it: GH_Item, ok: bool) { // menu.path holds the id: the list may have been read again
	v := cur_view()
	if v == nil || v.kind != .GitHub do return
	for i in v.gh.items[v.gh.list] do if i.id == menu.path do return i, true
	return
}

@(private = "file")
gh_row_menu :: proc() {
	v := cur_view()
	if v == nil || v.kind != .GitHub || ui_arg >= len(v.gh.items[v.gh.list]) do return
	it := v.gh.items[v.gh.list][ui_arg]
	web := Menu_Item{label = "ブラウザで開く", run = proc() {if it, ok := gh_picked(); ok do open_url(it.url)}}
	switch v.gh.list {
	case .Pulls:
		menu_open(app.mx, app.my, {
			web,
			{label = "変更をブラウザで見る", run = proc() {if it, ok := gh_picked(); ok do open_url(fmt.tprintf("%s/files", it.url))}},
			{label = "このブランチに切り替えて試す", run = proc() {
				if it, ok := gh_picked(); ok do git_job("切り替え中…", {"gh", "pr", "checkout", it.id}, proc(ok: bool, out: string) {
					if ok do toast("プルリクエストのブランチに切り替えました")
					else do git_say(job_error(out))
				})
			}},
			{label = "マージ…", run = proc() {
				it, ok := gh_picked()
				if !ok do return
				items := make([dynamic]Pick)
				for m in ([?][2]string{{"マージコミットを作る", "--merge"}, {"1 つのコミットにまとめる (squash)", "--squash"}, {"つなぎ直す (rebase)", "--rebase"}}) {
					append(&items, Pick{label = strings.clone(m[0]), detail = fmt.aprintf("#%s %s", it.id, it.title), path = strings.clone(m[1]), raw = strings.clone(it.id)})
				}
				picker_open(.Merge, "GitHub でマージする方法を選ぶ (Esc でやめる)…", items)
			}, sep = true},
		}, it.id)
	case .Issues:
		menu_open(app.mx, app.my, {
			web,
			{label = "作業用のブランチを作って切り替える", run = proc() {
				if it, ok := gh_picked(); ok do git_job("ブランチを作成中…", {"gh", "issue", "develop", it.id, "--checkout"}, proc(ok: bool, out: string) {
					if ok do toast("ブランチを作って切り替えました")
					else do git_say(job_error(out))
				})
			}},
		}, it.id)
	case .Runs:
		menu_open(app.mx, app.my, {
			web,
			{label = "失敗したところのログを見る" if it.state == .Bad else "ログを見る", run = proc() {
				if it, ok := gh_picked(); ok do term_command(fmt.tprintf("gh run view %s %s", it.id, "--log-failed" if it.state == .Bad else "--log" if it.state != .Waiting else ""), project_root)
			}},
			{label = "もう一度実行", run = proc() {
				it, ok := gh_picked()
				if !ok do return
				argv := make([dynamic]string, context.temp_allocator)
				append(&argv, "gh", "run", "rerun", it.id)
				if it.state == .Bad do append(&argv, "--failed")
				job_start("Actions を実行中…", argv[:], project_root, proc(ok: bool, out: string) {
					toast("もう一度実行しています" if ok else job_error(out))
					for v in all_views() do if v.kind == .GitHub do gh_view_load(v)
				})
			}},
		}, it.id)
	}
}

gh_merge :: proc(id, how: string) {
	git_job("マージ中…", {"gh", "pr", "merge", id, how}, proc(ok: bool, out: string) {
		if ok do toast("GitHub でマージしました")
		else do git_say(job_error(out))
		for v in all_views() do if v.kind == .GitHub do gh_view_load(v)
	})
}

gh_new_issue :: proc() {
	prompt_open("新しい Issue の題名 (Enter で GitHub に作成)", 0xf09b, "", proc(q: string) {
		title := strings.trim_space(q)
		if title == "" do return
		job_start("Issue を作成中…", {"gh", "issue", "create", "--title", title, "--body", ""}, project_root, proc(ok: bool, out: string) {
			toast("Issue を作りました" if ok else job_error(out))
			for v in all_views() do if v.kind == .GitHub do gh_view_load(v)
		})
	})
}

draw_github :: proc(v: ^Tab_View, r: Rect) {
	S := app.S
	g := &v.gh
	small := app.ui - i32(S)
	y := r.y + 10 * S - v.scroll
	x := r.x + 16 * S
	for l in GH_List {
		w := f32(text_width(GH_LISTS[l], app.ui, true)) + 24 * S
		br := Rect{x, y, w, 30 * S}
		if l == g.list do rrect(br, 6 * S, col("element.selected"))
		else if contains(br, app.mx, app.my) do rrect(br, 6 * S, col("element.hover"))
		text(x + 12 * S, baseline(br, app.ui), GH_LISTS[l], app.ui, col("text") if l == g.list else col("text.muted"))
		click_area(br, r, proc() {
			v := cur_view()
			v.gh.list, v.scroll = GH_List(ui_arg), 0
			if !v.gh.seen[v.gh.list] do gh_view_load(v)
		}, int(l))
		x += w + 6 * S
	}
	y += 42 * S
	list := g.items[g.list][:]
	if len(list) == 0 {
		msg := "読み込み中…" if g.busy[g.list] else g.note[g.list] if g.note[g.list] != "" else "何もありません"
		text(r.x + 24 * S, y + 22 * S, msg, app.ui, col("text.muted"))
	}
	h := 48 * S
	for it, i in list {
		if y + h > r.y && y < r.y + r.h {
			row := Rect{r.x + 6 * S, y + 1, r.w - 22 * S, h - 2}
			if contains(r, app.mx, app.my) && contains(row, app.mx, app.my) do rrect(row, 6 * S, col("element.hover"))
			icon, c := rune(0xf111), col("text.muted")
			switch it.state {
			case .None: if g.list != .Runs do c = col("created")
			case .Good: icon, c = 0xf00c, col("created")
			case .Bad: icon, c = 0xf00d, col("error")
			case .Waiting: c = col("warning")
			}
			if g.list == .Issues do icon = 0xf192
			draw_glyph_c(row.x + 12 * S, y + 21 * S, icon, small, c)
			text(row.x + 36 * S, y + 20 * S, it.title, app.ui, col("text"))
			text(row.x + 36 * S, y + 39 * S, it.meta, small, col("text.muted"))
			click_area(row, r, gh_row_menu, i)
		}
		y += h
	}
	v.height = y + v.scroll - r.y + 20 * S
}
