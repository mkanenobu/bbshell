# bbshell

POSIX `sh` / GNU Bash 5.x 互換シェルです。Readline 行エディタ、POSIX ERE 正規表現エンジン、浮動小数点フォーマッタ、グロブ展開器をすべて内蔵し、外部 C ライブラリに依存しない構成になっています。

## 構成

### シェル本体
- `package.blood` — パッケージ & FFI 設定（外部 C ライブラリ依存なし）
- `main.blood` — CLI (`-c`/`-s`/`-l`/`-i`/`-n`/`-euo pipefail`/`--norc`/`--noprofile`/`--rcfile`/`--version`)、スタートアップ／ログアウトファイル自動読込（`/etc/profile`, `~/.bash_profile`, `~/.bashrc`, `~/.bbbshellellrc`, `~/.bash_logout`, `$BASH_ENV`, `~/.inputrc`）、`PS1`/`PS2`（`\u`, `\h`, `\w`, `\W`, `\D{...}`, `\[...\]`, `promptvars`）・`PROMPT_COMMAND` 対応 REPL
- `lexer.blood` — クォート・ANSI-C `$'...'`・`$(...)` 内ヒアドキュメント／`case`／コメント・`${ ...; }`・`((...))` vs `( (` 曖昧性解消・IO 番号・`{fd}>`・`&>`/`&>>`/`|&`・ヒアドキュメント・`<(...)`・`=~` 正規表現・行番号・未完了入力検出対応の字句解析器
- `parser.blood` — 再帰下降パーサ（パイプ/`|&`/複数 `!`/`time`・リダイレクト・`&`・`if`/`while`/`until`/`for`/`for ((...))`/`select`/`case` (`;&`, `;;&`)・`[[ ... ]]`/`(( ... ))`・`coproc`・関数定義）
- `ast.blood` — `Word = Vec<WordPart>` を採用した AST
- `state.blood` — スカラー・疎配列・連想配列・nameref (`declare -n`)・変数属性 (`-i`/`-l`/`-u`/`-r`/`-x`)・動的スコープ (`local`, `local -`)・`shopt`・特殊変数 (`LINENO`, `FUNCNAME`, `BASH_SOURCE`, `BASH_LINENO`, `PIPESTATUS`, `BASHPID`, `BASH_SUBSHELL`, `EPOCHSECONDS`, `OSTYPE`, `HOSTNAME`, `$-`)・補完仕様・キーバインド・ジョブテーブル管理
- `arith.blood` — `$((...))` / `((...))` / `let` 算術式評価器（動的再帰評価、連想配列・配列要素、`++`/`--`、`**` 右結合べき乗、`base#num`、短絡評価 `&&`/`||`/`?:`、`nounset` 対応）
- `pattern.blood` — POSIX シェルパターンマッチ (`*`, `?`, `[...]`, `[[:class:]]`)、前方／後方削除、置換、bash `extglob` (`?`/`*`/`+`/`@`/`!`)
- `regex.blood` — PikeVM NFA ベースの POSIX ERE 正規表現エンジン（`[[ =~ ]]` & `BASH_REMATCH`、線形時間保証、UTF-8・`[[:class:]]`・`{m,n}`・`nocasematch` 対応）
- `floatfmt.blood` — 10 進浮動小数点フォーマッタ（`printf %f/%F/%e/%E/%g/%G`、幅・精度・フラグ・偶数丸め）
- `brace.blood` — bash ブレース展開 (`{a,b}`, `{1..10..2}`, `{01..05}`, `{a..z}`, ネスト対応)
- `alias.blood` — コマンド位置・再帰防止・連鎖展開対応のエイリアス展開器
- `exec.blood` — 逐次スクリプト実行器（`eval_script_streaming`）、Part 単位の UTF-8 対応 IFS 単語分割、グロブ／`globstar` (`**`)／`failglob`／`nullglob`、展開エンジン、`[[ ... ]]`、各種ビルトイン（`fc`, `history`, `bind`, `shopt`, `declare`/`local`/`readonly`, `printf`, `read`, `mapfile`, `getopts`, `pushd`/`popd`/`dirs`, `exec`, `trap`, `coproc`, `ulimit`, `caller`, `complete`/`compgen`/`compopt` 等）
- `readline.blood` — 内蔵 Readline（複数行折り返し描画・`SIGWINCH`・UTF-8/全角幅・Emacs キー・Undo `Ctrl-_`・Kill Ring `Alt-Y`・`Alt-.`・`Ctrl-R`/`Ctrl-S` 最大 23 行候補プレビュー UI・`bind -x` 実行＋`READLINE_LINE`/`READLINE_POINT`（`fzf` 連携対応）・`~/.inputrc` `completion-ignore-case` / `completion-map-case`・プログラム可能 Tab 補完）
- `comp_plugins.blood` — メインモジュールから分離されたプラガブル補完ローダ（初回 Tab 時の遅延ロード、`.sh` 補完プラグインおよび実行可能プラグイン両対応）
- `sys.blood` — ネイティブ OS API バインディング

### プラガブル補完プラグイン (`completions/`)
Tab 補完時に対象コマンドの補完仕様が未登録の場合、以下の優先順でプラグインディレクトリを検索し遅延ロードします。
1. `$BBSHELL_COMPLETION_DIRS`（コロン区切り）
2. `$XDG_CONFIG_HOME/bbshell/completions`（未設定時は `~/.config/bbshell/completions`）
3. `<bbshell バイナリディレクトリ>/completions`（同梱プラグイン）

各コマンド `<cmd>` に対して 2 種類のプラグイン形式をサポートします。
- `<cmd>.sh` — 標準 Bash 補完スクリプト（初回 Tab 時に一度だけ `source` され、`complete -F ... <cmd>` を登録）
- `<cmd>`（実行権限 `+x`） — 任意言語の実行可能プラグイン（環境変数 `COMP_LINE`/`COMP_POINT`/`COMP_CWORD`/`COMP_CMD` と引数を受け取り、候補を 1 行ずつ標準出力へ返す）

同梱プラグイン: `make` (`gmake`), `npm`, `pnpm`, `yarn`, `bun`, `just`, `cargo`（`Makefile` ターゲット、`package.json` の `scripts` 親ディレクトリ探索、`justfile` レシピ、`Cargo.toml` ターゲット等）

### POSIX システムコールシム
- `csrc/bbshell_shim.c` — OS システムコール層のみの薄いラッパー（`termios`, `ioctl(TIOCGWINSZ)`, `poll`, `fork`/`execvp`/`waitpid`, `pipe`/`dup2`/`fcntl`, `sigaction`/`setpgid`/`tcsetpgrp`, `opendir`/`readdir`/`stat`, `getrlimit`/`setrlimit`, `localtime_r`/`strftime`）。`glob`・`regex`・`stdio` には非依存。

### テストスイート
- `Makefile` — ビルド・検査・全テスト実行のタスクランナー
- `tests/diff_test.sh` — POSIX + Bash 拡張 + CLI の差分テスト（173 ケース、GNU Bash & セルフホスト `./bbshell` 両対応）
- `tests/pty_test.py` — 対話 PTY 回帰テスト（Readline、`Ctrl-R` 23 行プレビュー、`bind -x` / `fzf`、`~/.inputrc` 大文字小文字無視補完、`complete -F`、`PROMPT_COMMAND`、ジョブ制御）
- `tests/fuzz_diff.py` — GNU Bash 5.x と出力・終了コードを比較する文法ベース Differential Fuzzer
- `tests/spec_runner.py` & `tests/spec/*.test.sh` — Oils (OSH) 仕様テスト 17 ファイル（516 ケース）の比較ランナー
- `tests/bash_tests_runner.py` & `tests/bash_tests/*.tests` — GNU Bash 5.3 公式テスト 67 スイートの比較ランナー

## コマンド（`make`）

```sh
make help                    # 利用可能なターゲット一覧を表示
make                         # リリースビルド (./bbshell)
make dev                     # デバッグビルド
make run                     # ビルドして対話 REPL を起動
make check                   # 型・所有権・エフェクト検査
make lint                    # リンタ実行
make unit                    # ユニットテスト実行
make test                    # 回帰テスト一式 (check + lint + unit + build + diff + pty + fuzz)
make test-diff               # tests/diff_test.sh (GNU Bash & セルフホスト ./bbshell)
make test-pty                # 対話 PTY 回帰テスト
make test-fuzz               # Differential Fuzzer (FUZZ_COUNT=400 FUZZ_SEED=42)
make test-spec               # Oils Spec 全件比較 (単体: make test-spec SPEC=arith)
make test-bash               # GNU Bash 5.3 公式 67 スイート比較 (単体: make test-bash SUITE=parser)
make test-all                # 回帰テスト一式 + Oils Spec + GNU Bash 公式レポート
make clean                   # ビルド成果物 (./bbshell) を削除
```

## 互換性テスト結果

- `make lint`: **0 findings** / `make unit`: **15/15 PASS**
- `tests/diff_test.sh`: **173/173 PASS**（GNU Bash 5.3・セルフホスト `./bbshell` 双方）
- `tests/pty_test.py`: **10/10 PASS**
- `tests/fuzz_diff.py` (`--count 400 --seed 42`): **339/339 (100.0%)**
- `tests/spec_runner.py`（Oils Spec 17 ファイル）: **472/516 (91.5%)**
- `tests/bash_tests_runner.py`（GNU Bash 5.3 公式 67 スイート）: 9 スイート完全一致（`shopt`, `ifs`, `parser`, `extglob2`, `extglob3`, `glob-bracket`, `invert`, `precedence`, `strip`）
