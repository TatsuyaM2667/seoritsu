# Seoritsu

半透明のコードエディタ。純 Odin で Wayland を直接たたく（GTK/SDL/GPU なし）。
Wayland・描画層は Ame-FileManager（`~/AmeFileManger/src/gui/`）から複製したもの。

## Zed から借りるもの

インストール済みの Zed（ネイティブ版 `~/.local/share/zed`、無ければ Flatpak 版 `~/.var/app/dev.zed.Zed`）を読む：

- **settings.json** — `experimental.theme_overrides`（色・透過・`syntax`・`players`）、`buffer_font_family` / `buffer_font_size` / `ui_font_size`、
  `autosave`、`format_on_save`、`diagnostics.inline`、`lsp.<名前>.binary / initialization_options / settings`
- **拡張機能** — `extensions/installed/*/extension.toml` の言語サーバー定義、`languages/*/config.toml`（拡張子・コメント・hard_tabs）、
  `highlights.scm` のキーワード
- **言語サーバー本体** — Zed がダウンロード済みのもの（`extensions/work/<拡張>/`、`languages/<名前>/`）、無ければ `PATH`

設定が無ければ、GitHub Dark 系の透過テーマ（エディタ 72%、パネル 65%）がデフォルト。

## 機能

- **LSP**（Zed がダウンロード済みのサーバー）：診断（波線・行末・ガター・ミニマップ）、セマンティックハイライト、補完、
  ホバー、引数のヒント、インレイヒント、定義へ、参照、名前の変更（複数ファイル）、コードアクション、シンボル、
  保存時フォーマット。差分だけ送る同期で大きいファイルも軽い
- **編集**：マルチカーソル（Ctrl+D / Ctrl+Shift+L / Alt+クリック / Ctrl+Alt+↑↓、コピペは 1 行 1 カーソル）、
  括弧の自動補完と対応表示、同じ単語のハイライト、行の移動・複製・削除、行コメント、自動インデント、IME、
  選択範囲を括弧や引用符で囲む、言語サーバーが無いファイルでの単語補完
- **移動・検索**：ファイル検索、コマンドパレット、プロジェクト全体検索（ripgrep）と一括置換、検索・置換
  （大文字小文字の区別・単語単位・正規表現、置換文字列で `$1` も可、件数表示）、行へ移動、戻る/進む
- **マウス操作**：右クリックメニュー（プロジェクトパネル：新規ファイル/フォルダ・名前変更・ゴミ箱・パスのコピー・ファイルマネージャ/ターミナルで開く、タブ：閉じる/ほかを閉じる/右側を閉じる、エディタ：定義・参照・名前変更・コードアクション・フォーマット・コピペ）、
  ステータスバーのボタン（パネル切替・エラー/警告一覧・行へ移動・ターミナル）
- **ドラッグ&ドロップ**：パネル内でファイル/フォルダを移動、ファイルマネージャとの間でコピー・移動、エディタへ落とすと開く（フォルダならそのプロジェクトへ切り替え）、タブの並べ替え。
  パネルでは Ctrl+C / X / V / D（コピー・切り取り・貼り付け・複製、ファイルマネージャのクリップボードと共通）
- **プロジェクトと git**：タイトルバーのプロジェクト名 → 最近のプロジェクト、ブランチ名 → ブランチの切り替え・作成。
  行の並べ替え・大文字/小文字変換
- **ペイン・ターミナル**：横に分割（同じファイルもペインごとにカーソルとスクロールを保持）、下部に内蔵ターミナル
  （Kuraokami があれば `kuraokami --shell`、なければ $SHELL。256 色/トゥルーカラー・全画面アプリ・日本語の全角幅に対応）。外部ターミナルは Ctrl+Alt+T。
  複数のターミナル（タブ）、マウスで選択してコピー、`src/a.odin:12:3` のような表示を Ctrl+クリックで開く
- **AI パネル**：手元の `claude` / GitHub Copilot CLI（`copilot`） / `opencode` / `agy` に質問（パネル下の名前をクリックで切替、会話は続きから）。
  コードの変更も頼めます。変更はエディタがタブの中で行い、未保存のまま残すので（Zed の `autosave` が有効なら通常どおり保存）、
  Ctrl+Z か「AI: 直前の変更を元に戻す」で戻せます。変更できるのはプロジェクトの中だけで、`.git` は対象外です。
  AI のコマンド自体は読み取り専用で動かし、コマンドの実行はさせず、プロジェクト側のフック・プラグイン・MCP も動かしません。
  開いているファイル名・行・選択範囲（16 KB まで）・未保存のファイルの内容（24 KB まで）と、AI が読んだファイルは、その AI の提供元に送られます。
  `agy` だけはプロジェクトの外のファイルも読めるため（ホームの隠しフォルダは拒否）、信頼できないリポジトリでは claude か opencode を。
  起動アニメーションは [Kuraokami](https://kuraokami.pages.dev/) から移植（クリックで飛ばせます）。ロゴと製品名は各社の商標です
- **折り返し・折りたたみ**：Zed の `soft_wrap` 設定を読む。折りたたみはインデント単位で、セッションに保存される
- **git パネル（ボタンだけで操作）**：リポジトリの作成、コミット（メッセージを書かなければ自動で付ける）、コミット＋プッシュ、プッシュ、プル、
  フェッチ、マージ、最後のコミットの取り消し（プッシュ前だけ）、ファイルごとのステージ / 解除（＋ / −）、
  右クリックで変更の破棄（元のファイルはゴミ箱へ）。次/前の変更へ移動、変更前の表示、行の blame。
  新しいリポジトリには `.env` や鍵を除外する `.gitignore` を付ける
- **GitHub**：ログイン（ブラウザにコードを入力）、リポジトリを作って公開 / 非公開でプッシュ、一覧から選んでクローン、プルリクエスト、ブラウザで開く。
  すべて `gh`（GitHub CLI）経由で、エディタはトークンを読みも保存もしない
- **GitHub Copilot の提案**：ステータスバーの Copilot アイコンから有効化とログイン。書いている途中に灰色で提案が出て、Tab で入力、Esc で消す。
  最初は無効。有効にすると編集中のファイルの内容が GitHub に送られる（`.env`・鍵・`secret` などの名前のファイルは送らない）。要 Node.js と Copilot の契約（無料プランも可）
- **自動整形**：保存時と Ctrl+Shift+I。Zed の `format_on_save` / `formatter` に従い、無指定なら Prettier（JS / TS / CSS / HTML / JSON / Markdown / YAML…）、
  言語サーバー、`ruff`・`rustfmt`・`gofmt`・`clang-format`・`shfmt` などの順に探す。変わった行だけを置き換え、1 回の Ctrl+Z で戻る。
  Prettier が無ければ整形時に入れる。プロジェクトのプログラムを読み込む Prettier 設定は「整形: このプロジェクトを信頼する」まで使わない
- **拡張機能とテーマ**：左の列のパズルのアイコン（Ctrl+Shift+X）から Zed の公式レジストリを検索して追加・更新・削除。
  使えるのは言語（色分け・コメント・言語サーバーの指定）とテーマ。アイコンテーマ、スニペット、拡張が持つプログラム（WASM）は未対応。
  Zed 側のフォルダは変更しない。JavaScript 製の言語サーバーは、無ければステータスバーから入れられる
- **アウトラインと git**：アウトラインパネル（言語サーバーのシンボル）、「git: この変更を元に戻す」（未保存の編集にも対応）
- **画面**：Zed と同じ配置（上にプロジェクト名と git ブランチ、左にプロジェクトパネル、タブの下にパンくず）、ツリーとタブに git の変更色
- **その他**：git の変更をガターに表示、ミニマップ、セッション復元（開いていたタブとカーソル）、
  外部で変更されたファイルの再読み込み、Zed の autosave

## 軽さ（実測）

| | |
|---|---|
| メモリ | 16〜19 MB（2,500 行の Odin ファイル）、43 MB（20 万行・6.7 MB） |
| 起動にかかる CPU 時間 | 0.05 秒（20 万行で 0.2 秒） |
| 待機中の CPU | ほぼ 0%（点滅なし・タイマー駆動なし。入力が来た時だけ描画） |
| バイナリ | 約 2.7 MB（tree-sitter とロゴを含む） |

## キー

コマンドはすべて Ctrl+Shift+P（コマンドパレット）からショートカット付きで探せます。

| キー | |
|---|---|
| Ctrl+P / Ctrl+Shift+P / Ctrl+Shift+F | ファイル / コマンド / プロジェクト内検索 |
| Ctrl+F / Ctrl+H / Ctrl+G | 検索 / 置換（Ctrl+Enter ですべて） / 行へ移動 |
| Ctrl+D / Ctrl+Shift+L / Alt+クリック | 次の一致を追加 / すべての一致 / カーソル追加 |
| Ctrl+Shift+H | プロジェクト内を置換（検索結果で Ctrl+Enter） |
| Alt+C / Alt+W / Alt+R | 検索中：大文字小文字の区別 / 単語単位 / 正規表現 |
| F7 / F8（Shift で逆方向） | 次の git の変更 / 次の診断 |
| Ctrl+Shift+G | git パネル（↑↓、Space でステージ、Enter で開く、`c` でコミット、`p` でプッシュ） |
| Ctrl+Shift+I / Ctrl+Shift+X | 整形 / 拡張機能とテーマ |
| Tab / Esc | Copilot の提案を入力 / 消す |
| F12 / Shift+F12 / F2 / Ctrl+. | 定義 / 参照 / 名前変更 / コードアクション |
| Ctrl+Shift+O / Ctrl+Shift+M / Ctrl+K | シンボル / 診断一覧 / ホバー |
| Alt+← / Alt+→ | 戻る / 進む |
| Alt+↑↓ / Ctrl+Shift+D / Ctrl+Shift+K | 行の移動 / 複製 / 削除 |
| Ctrl+Alt+M / Ctrl+B | ミニマップ / プロジェクトパネル |
| Ctrl+N / Ctrl+O / Ctrl+Alt+O | 新しいファイル / フォルダを開く / 最近のプロジェクト |
| Ctrl+Shift+S / Ctrl+Shift+T | 名前を付けて保存 / 閉じたタブを開き直す |
| Ctrl+L / Ctrl+J / Ctrl+M | 行を選択 / 行を結合 / 対応する括弧へ |
| Ctrl+Enter / Ctrl+Shift+Enter | 下に行を挿入 / 上に行を挿入 |
| Ctrl+] / Ctrl+[ | インデント / 解除 |
| Alt+Shift+→ / Alt+Shift+← | 選択範囲を構文単位で広げる / 狭める（tree-sitter） |
| Ctrl+\\ / Ctrl+Alt+← → | 右に分割 / ペイン間の移動 |
| Ctrl+\` | 内蔵ターミナルの表示切替（Shift+PgUp/PgDn で履歴、Ctrl+Shift+C / V でコピー・貼り付け、Ctrl+Shift+\` で追加、Ctrl+PgUp/PgDn で切替） |
| Alt+Z | 折り返しの切替 |
| Ctrl+Shift+[ / Ctrl+Shift+] | 折りたたむ / 展開する（行番号の横の ▸ をクリックでも） |
| Ctrl+Shift+B | アウトライン（左パネルのタブ） |
| Ctrl+Shift+E | プロジェクトパネルへ移動（↑↓←→ / Enter、`a` 新規ファイル、`Shift+A` 新規フォルダ、`r`・F2 名前変更、Delete 2 回でゴミ箱へ、Esc で戻る） |
| Ctrl+Alt+A / Ctrl+Alt+I | AI パネル / AI に質問 |
| Ctrl+Alt+T | 外部ターミナルをプロジェクトのフォルダで開く（kuraokami → ghostty → foot … の順。パレットの「ターミナルアプリを選ぶ」で変更） |

## インストール

Arch Linux（AUR）：

```sh
yay -S seoritsu-git
```

## ビルド

Odin・Zig・clang と、wayland / libxkbcommon / freetype2 の開発ファイルが必要。

```sh
./build.sh        # ./seoritsu
./build.sh test   # + テスト
./seoritsu [フォルダ or ファイル…]
```

終了時やフォーカスが外れた時、Zed の `autosave` が有効なら保存。無効なら未保存分を `<ファイル>.unsaved` に書き出す。

## ライセンス

GPL-3.0-or-later（[LICENSE](LICENSE)）。同梱の tree-sitter は MIT（`third_party/tree-sitter/LICENSE`）。
AI のロゴと製品名は各社の商標で、Seoritsu は各社と提携していません。
