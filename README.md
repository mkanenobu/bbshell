# bsh — Blood で育てる sh → bash 互換シェル

純 Blood 製の Readline 行エディタ（`readline.blood`）と最小限の POSIX C シム (`csrc/bsh_shim.c`) で構築し、POSIX `sh` から段階的に `bash` 完全互換へ育てる学習用シェルです（外部 C ライブラリ依存なし）。

## 構成

- `package.blood` — Blood パッケージ & C FFI 設定（外部ライブラリ依存なし）
- `csrc/bsh_shim.c` — POSIX (`termios` rawモード / `fork` / `execvp` / `waitpid` / `pipe` / `dup2` / `open` / `glob` / `regex` 等) の薄い C シム
- `sys.blood` — Blood `extern service Native` バインディング
- `readline.blood` — 純 Blood 製 Readline（複数行折り返し描画・`SIGWINCH` リサイズ・UTF-8/全角幅・Emacs キー・Undo `Ctrl-_`・マルチスロット Kill Ring `Alt-Y`・`HISTFILE`/`HISTCONTROL`/`HISTSIZE` 永続履歴・`Ctrl-R` 逆検索・`bind`・空白エスケープ/変数名/プログラム可能 Tab 補完）
- `pattern.blood` — POSIX シェルパターンマッチ (`*`, `?`, `[...]`)、前方/後方削除、置換、bash `extglob` (`?`/`*`/`+`/`@`/`!`)
- `brace.blood` — bash ブレース展開 (`{a,b}`, `{1..10..2}`, `{01..05}`, `{a..z}`, ネスト対応)
- `alias.blood` — コマンド位置・再帰防止・末尾スペース連鎖対応のエイリアス展開器
- `ast.blood` — `Word = Vec<WordPart>` を採用した拡張しやすい AST
- `lexer.blood` — クォート・ANSI-C `$'...'`・展開・IO番号・`&>`/`&>>`/`|&`・ヒアドキュメント・`((...))`・`<(...)`・`=~` 正規表現・`extglob`・行番号・未完了入力検出対応の字句解析器
- `parser.blood` — 再帰下降パーサ（パイプ/`|&`・リダイレクト・`&`・`if`/`while`/`for`/`for ((...))`/`case`/`[[ ... ]]`/`(( ... ))`・`function` 定義）
- `state.blood` — スカラー・配列・連想配列・nameref (`declare -n`)・`readonly`・動的スコープ (`local`)・`shopt`・`LINENO`/`FUNCNAME`/`BASH_SOURCE`/`PIPESTATUS`・補完仕様 (`complete`)・trap・alias・ジョブテーブル管理
- `arith.blood` — `$((...))` / `((...))` 算術式評価器（配列要素・`++`/`--`・ビット演算・カンマ・16進/8進対応）
- `exec.blood` — 展開エンジン・`[[ ... ]]`（`=~` + `BASH_REMATCH`）・`pipefail`/`lastpipe`・`trap EXIT/ERR/DEBUG/RETURN`・`shopt`/`source`/`mapfile`/`getopts`/`exec`/`command`/`builtin`/`type`/`compgen`/`complete` 実行器
- `main.blood` — CLI オプション (`-c`/`-s`/`-euo pipefail`/`--norc`/`--rcfile`/`--version`)・`~/.bshrc` 読込・`PS1`/`PS2` 継続対応の Readline 対話 REPL エントリ
- `tests/diff_test.sh` — 本家 `bash --posix` との差分テスト

## コマンド

```sh
blood check                  # 型・所有権・エフェクト検査
blood test                   # Blood ユニット/E2E テスト
blood build bsh.main -o ./bsh # ネイティブバイナリ生成
./bsh                        # Readline 付き対話 REPL を起動
bash tests/diff_test.sh      # bash --posix との差分テスト
```

## 次のステップ（sh → bash への拡張順）

1. **POSIX `sh` の完成度アップ**
   - `case ... in ... esac` とパターンマッチ (`*`, `?`, `[...]`)
   - ヒアドキュメント (`<<EOF`, `<<-EOF`, `<<'EOF'`)
   - パラメータ展開の残り (`${var#pat}`, `${var##pat}`, `${var%pat}`, `${var%%pat}`)
   - `trap`（`EXIT`, `SIGINT` 等）、`set -e` / `set -u` / `set -x` の実行時挙動、`read`・`printf` ビルトイン
2. **対話・ジョブ制御**
   - プロセスグループ (`setpgid`)・端末制御 (`tcsetpgrp`)・`&`・`jobs`/`fg`/`bg`
   - `alias` / `unalias`
   - 未完了構文（クォートや `if` の途中）での `PS2` 継続入力
3. **bash 拡張構文・データ型**
   - `[[ ... ]]`、`(( ... ))`、C スタイル `for ((i=0; i<n; i++))`
   - 配列 `arr=(a b)`・連想配列 `declare -A`・`local`（動的スコープ）
   - ブレース展開 `{a,b}` / `{1..10}`、プロセス置換 `<(cmd)`、ANSI-C クォート `$'...'`
   - `complete` / `compgen` を Readline の補完コールバックに接続
