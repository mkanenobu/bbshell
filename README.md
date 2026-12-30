# bsh — Blood 製 sh → GNU Bash 5.x 互換シェル

純 Blood 製の Readline 行エディタ（`readline.blood`）、POSIX ERE 正規表現エンジン（`regex.blood`）、浮動小数点フォーマッタ（`floatfmt.blood`）、グロブ展開器と、最小限の POSIX システムコール C シム（`csrc/bsh_shim.c`・外部 C ライブラリ依存なし）で構築した Bash 互換シェルです。

## 構成

### コア（Pure Blood）
- `package.blood` — Blood パッケージ & C FFI 設定（外部 C ライブラリ依存なし）
- `main.blood` — CLI (`-c`/`-s`/`-l`/`-i`/`-n`/`-euo pipefail`/`--norc`/`--noprofile`/`--rcfile`/`--version`)、スタートアップ／ログアウトファイル自動読込（`/etc/profile`, `~/.bash_profile`, `~/.bashrc`, `~/.bshrc`, `~/.bash_logout`, `$BASH_ENV`, `~/.inputrc`）、`PS1`/`PS2`（`\u`, `\h`, `\w`, `\W`, `\D{...}`, `\[...\]`, `promptvars`）・`PROMPT_COMMAND` 対応 REPL
- `lexer.blood` — クォート・ANSI-C `$'...'`・`$(...)` 内ヒアドキュメント／`case`／コメント・`${ ...; }`・`((...))` vs `( (` 曖昧性解消・IO 番号・`{fd}>`・`&>`/`&>>`/`|&`・ヒアドキュメント・`<(...)`・`=~` 正規表現・行番号・未完了入力検出対応の字句解析器
- `parser.blood` — 再帰下降パーサ（パイプ/`|&`/複数 `!`/`time`・リダイレクト・`&`・`if`/`while`/`until`/`for`/`for ((...))`/`select`/`case` (`;&`, `;;&`)・`[[ ... ]]`/`(( ... ))`・`coproc`・関数定義）
- `ast.blood` — `Word = Vec<WordPart>` を採用した AST
- `state.blood` — スカラー・疎配列・連想配列・nameref (`declare -n`)・変数属性 (`-i`/`-l`/`-u`/`-r`/`-x`)・動的スコープ (`local`, `local -`)・`shopt`・特殊変数 (`LINENO`, `FUNCNAME`, `BASH_SOURCE`, `BASH_LINENO`, `PIPESTATUS`, `BASHPID`, `BASH_SUBSHELL`, `EPOCHSECONDS`, `OSTYPE`, `HOSTNAME`, `$-`)・補完仕様・キーバインド・ジョブテーブル管理
- `arith.blood` — `$((...))` / `((...))` / `let` 算術式評価器（動的再帰評価、連想配列・配列要素、`++`/`--`、`**` 右結合べき乗、`base#num`、短絡評価 `&&`/`||`/`?:`、`nounset` 対応）
- `pattern.blood` — POSIX シェルパターンマッチ (`*`, `?`, `[...]`, `[[:class:]]`)、前方／後方削除、置換、bash `extglob` (`?`/`*`/`+`/`@`/`!`)
- `regex.blood` — PikeVM NFA ベースの純 Blood POSIX ERE 正規表現エンジン（`[[ =~ ]]` & `BASH_REMATCH`、線形時間保証、UTF-8・`[[:class:]]`・`{m,n}`・`nocasematch` 対応）
- `floatfmt.blood` — 純 Blood 10 進浮動小数点フォーマッタ（`printf %f/%F/%e/%E/%g/%G`、幅・精度・フラグ・偶数丸め）
- `brace.blood` — bash ブレース展開 (`{a,b}`, `{1..10..2}`, `{01..05}`, `{a..z}`, ネスト対応)
- `alias.blood` — コマンド位置・再帰防止・連鎖展開対応のエイリアス展開器
- `exec.blood` — 逐次スクリプト実行器（`eval_script_streaming`）、Part 単位の UTF-8 対応 IFS 単語分割、純 Blood グロブ／`globstar` (`**`)／`failglob`／`nullglob`、展開エンジン、`[[ ... ]]`、各種ビルトイン（`fc`, `history`, `bind`, `shopt`, `declare`/`local`/`readonly`, `printf`, `read`, `mapfile`, `getopts`, `pushd`/`popd`/`dirs`, `exec`, `trap`, `coproc`, `ulimit`, `caller`, `complete`/`compgen`/`compopt` 等）
- `readline.blood` — 純 Blood 製 Readline（複数行折り返し描画・`SIGWINCH`・UTF-8/全角幅・Emacs キー・Undo `Ctrl-_`・Kill Ring `Alt-Y`・`Alt-.`・`Ctrl-R`/`Ctrl-S` 最大 23 行候補プレビュー UI・`bind -x` 実行＋`READLINE_LINE`/`READLINE_POINT`（`fzf` 連携対応）・`~/.inputrc` `completion-ignore-case` / `completion-map-case`・プログラム可能 Tab 補完）
- `sys.blood` — Blood `extern service Native` バインディング

### 最小 POSIX C シム
- `csrc/bsh_shim.c` — OS システムコール層のみの薄いラッパー（`termios`, `ioctl(TIOCGWINSZ)`, `poll`, `fork`/`execvp`/`waitpid`, `pipe`/`dup2`/`fcntl`, `sigaction`/`setpgid`/`tcsetpgrp`, `opendir`/`readdir`/`stat`, `getrlimit`/`setrlimit`, `localtime_r`/`strftime`）。`glob`・`regex`・`stdio` には非依存。

### テストスイート
- `Makefile` — ビルド・検査・全テスト実行のタスクランナー
- `tests/diff_test.sh` — POSIX + Bash 拡張 + CLI の差分テスト（172 ケース、GNU Bash & セルフホスト `./bsh` 両対応）
- `tests/pty_test.py` — 対話 PTY 回帰テスト（Readline、`Ctrl-R` 23 行プレビュー、`bind -x` / `fzf`、`~/.inputrc` 大文字小文字無視補完、`complete -F`、`PROMPT_COMMAND`、ジョブ制御）
- `tests/fuzz_diff.py` — GNU Bash 5.x と出力・終了コードを比較する文法ベース Differential Fuzzer
- `tests/spec_runner.py` & `tests/spec/*.test.sh` — Oils (OSH) 仕様テスト 17 ファイル（516 ケース）の比較ランナー
- `tests/bash_tests_runner.py` & `tests/bash_tests/*.tests` — GNU Bash 5.3 公式テスト 67 スイートの比較ランナー

## コマンド（`make`）

```sh
make help                    # 利用可能なターゲット一覧を表示
make                         # リリースビルド (./bsh)
make dev                     # デバッグビルド
make run                     # ビルドして対話 REPL を起動
make check                   # Blood 型・所有権・エフェクト検査
make lint                    # Blood リンタ実行
make unit                    # Blood ユニットテスト実行
make test                    # 回帰テスト一式 (check + lint + unit + build + diff + pty + fuzz)
make test-diff               # tests/diff_test.sh (GNU Bash & セルフホスト ./bsh)
make test-pty                # 対話 PTY 回帰テスト
make test-fuzz               # Differential Fuzzer (FUZZ_COUNT=400 FUZZ_SEED=42)
make test-spec               # Oils Spec 全件比較 (単体: make test-spec SPEC=arith)
make test-bash               # GNU Bash 5.3 公式 67 スイート比較 (単体: make test-bash SUITE=parser)
make test-all                # 回帰テスト一式 + Oils Spec + GNU Bash 公式レポート
make clean                   # ビルド成果物 (./bsh) を削除
```

## 互換性テストの現在地

- `blood lint`: **0 findings** / `blood test`: **13/13 PASS**
- `tests/diff_test.sh`: **172/172 PASS**（GNU Bash 5.3・セルフホスト `./bsh` 双方）
- `tests/pty_test.py`: **8/8 PASS**
- `tests/fuzz_diff.py` (`--count 400 --seed 42`): **339/339 (100.0%)**
- `tests/spec_runner.py`（Oils Spec 17 ファイル）: **472/516 (91.5%)**
- `tests/bash_tests_runner.py`（GNU Bash 5.3 公式 67 スイート）: 7 スイート 100% 完全一致（`parser`, `extglob2`, `extglob3`, `glob-bracket`, `invert`, `precedence`, `strip`）、残りスイートの差分を順次解消中
