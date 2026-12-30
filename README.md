# bbshell

A POSIX `sh` / GNU Bash 5.x-compatible shell with a built-in Readline line editor, POSIX ERE regex engine, decimal floating-point formatter, and glob expander, with zero external C library dependencies.

## Architecture

### Core Shell
- `package.blood` — Package and FFI manifest (no external C library dependencies)
- `main.blood` — CLI (`-c`/`-s`/`-l`/`-i`/`-n`/`-euo pipefail`/`--posix`/`--norc`/`--noprofile`/`--rcfile`/`--version`), startup/logout file loading (`/etc/profile`, `~/.bash_profile`, `~/.bashrc`, `~/.bbshellrc`, `~/.bash_logout`, `$BASH_ENV`, `~/.inputrc`), and interactive REPL supporting `PS1`/`PS2` (`\u`, `\h`, `\w`, `\W`, `\D{...}`, `\[...\]`, `promptvars`) and `PROMPT_COMMAND`
- `lexer.blood` — Lexer supporting quoting, ANSI-C `$'...'`, heredocs/`case`/comments inside `$(...)`, `${ ...; }`, `((...))` vs `( (` disambiguation, IO numbers, `{fd}>`, `&>`/`&>>`/`|&`, heredocs, `<(...)`, `=~` regexes, line numbers, and incomplete-input detection
- `parser.blood` — Recursive-descent parser (pipelines/`|&`/multiple `!`/`time`, redirections, `&`, `if`/`while`/`until`/`for`/`for ((...))`/`select`/`case` (`;&`, `;;&`), `[[ ... ]]`/`(( ... ))`, `coproc`, and function definitions)
- `ast.blood` — Structured AST built around `Word = Vec<WordPart>`
- `state.blood` — Scalars, sparse indexed arrays, associative arrays, namerefs (`declare -n`), variable attributes (`-i`/`-l`/`-u`/`-r`/`-x`), dynamic scoping (`local`, `local -`), `shopt`/`set -o`, special variables (`LINENO`, `FUNCNAME`, `BASH_SOURCE`, `BASH_LINENO`, `PIPESTATUS`, `BASHPID`, `BASH_SUBSHELL`, `EPOCHSECONDS`, `OSTYPE`, `HOSTNAME`, `$-`), completion specs, key bindings, command hash table, and job table
- `arith.blood` — `$((...))` / `((...))` / `let` arithmetic evaluator (64-bit two's-complement wrapping arithmetic, dynamic recursion, associative/indexed array elements, `++`/`--`, right-associative `**`, `base#num`, short-circuit `&&`/`||`/`?:`, and `nounset` support)
- `pattern.blood` — POSIX shell pattern matching (`*`, `?`, `[...]`, `[[:class:]]`), prefix/suffix stripping, pattern replacement (with $O(N)$ literal and fixed-length fast paths), and Bash `extglob` (`?`/`*`/`+`/`@`/`!`)
- `regex.blood` — PikeVM NFA-based POSIX ERE regex engine (`[[ =~ ]]` & `BASH_REMATCH`, linear-time guarantee, UTF-8, `[[:class:]]`, `{m,n}`, and `nocasematch`)
- `floatfmt.blood` — Decimal floating-point formatter (`printf %f/%F/%e/%E/%g/%G`, width, precision, flags, and round-half-to-even)
- `brace.blood` — Bash brace expansion (`{a,b}`, `{1..10..2}`, `{01..05}`, `{a..z}`, nested expressions)
- `alias.blood` — Alias expander with command-position checks, recursion prevention, and chained expansion
- `exec.blood` — Streaming script evaluator (`eval_script_streaming`), per-part UTF-8 IFS word splitting, globbing/`globstar` (`**`)/`failglob`/`nullglob`, expansion engine, `[[ ... ]]`, foreground pipeline job control, and builtins (`fc`, `history`, `bind`, `shopt`, `declare`/`local`/`readonly`, `printf`, `read`, `mapfile`, `getopts`, `pushd`/`popd`/`dirs`, `exec`, `trap`, `coproc`, `ulimit`, `caller`, `hash`, `type`, `command`, `complete`/`compgen`/`compopt`, etc.)
- `readline.blood` — Built-in Readline (multiline wrapping, `SIGWINCH`, UTF-8/wide-character display width, Emacs keybindings, Undo `Ctrl-_`, Kill Ring `Alt-Y`, `Alt-.`, `Ctrl-R`/`Ctrl-S` 23-line candidate preview UI, `bind -x` with `READLINE_LINE`/`READLINE_POINT` including `fzf` integration, `~/.inputrc` `completion-ignore-case`/`completion-map-case`, and programmable Tab completion)
- `comp_plugins.blood` — Standalone pluggable completion loader decoupled from the main shell module (lazy loading on first Tab press, supporting both `.sh` scripts and executable plugins)
- `sys.blood` — Native OS syscall bindings

### Pluggable Completion Plugins (`completions/`)
When Tab completion is triggered for a command without an existing `complete` registration, `bbshell` searches plugin directories in priority order and loads matching plugins lazily:

1. `$BBSHELL_COMPLETION_DIRS` (colon-separated)
2. `$XDG_CONFIG_HOME/bbshell/completions` (defaults to `~/.config/bbshell/completions`)
3. `<bbshell-binary-dir>/completions` (bundled plugins)

Two plugin formats are supported per command `<cmd>` (no rebuild required):
- `<cmd>.sh` — Standard Bash completion script sourced once on first Tab to register `complete -F ... <cmd>`
- `<cmd>` (`chmod +x`) — Executable plugin in any language; receives `COMP_LINE`, `COMP_POINT`, `COMP_CWORD`, and `COMP_CMD` in its environment plus command words as arguments, and prints one candidate per line to stdout

Bundled task-runner plugins: `make` (`gmake`), `npm`, `pnpm`, `yarn`, `bun`, `just`, and `cargo` (`Makefile` targets, nearest `package.json` `"scripts"` across parent directories, `justfile` recipes, and `Cargo.toml` bins/examples).

### POSIX Syscall Shim
- `csrc/bbshell_shim.c` — Thin OS syscall wrapper (`termios`, `ioctl(TIOCGWINSZ)`, `poll`, `fork`/`execvp`/`waitpid`, `pipe`/`dup2`/`fcntl`, `mkstemp`/`unlink` for >4KB heredocs, `sigaction`/`setpgid`/`tcsetpgrp`, `opendir`/`readdir`/`stat`, `getrlimit`/`setrlimit`, `localtime_r`/`strftime`). Zero dependencies on `glob`, `regex`, or `stdio`.

### Test Suites
- `Makefile` — Task runner for building, static checks, and test suites
- `tests/diff_test.sh` — POSIX, Bash-extension, and CLI differential tests (173 cases, run under both GNU Bash and self-hosted `./bbshell`)
- `tests/pty_test.py` — Interactive PTY regression tests (Readline, `Ctrl-R` 23-line preview, `bind -x`/`fzf`, `~/.inputrc` case-insensitive completion, `complete -F`, pluggable task-runner completions, `PROMPT_COMMAND`, and single-command & pipeline job control)
- `tests/fuzz_diff.py` — Grammar-based differential fuzzer comparing output and exit codes against GNU Bash 5.x
- `tests/spec_runner.py` & `tests/spec/*.test.sh` — Oils (OSH) spec test runner (17 files, 516 cases)
- `tests/bash_tests_runner.py` & `tests/bash_tests/*.tests` — GNU Bash 5.3 official test suite runner (67 suites)

## Commands (`make`)

```sh
make help                    # Show available targets
make                         # Build release binary (./bbshell)
make dev                     # Build debug binary
make run                     # Build and launch interactive REPL
make check                   # Type, ownership, and effect check
make lint                    # Run linter
make unit                    # Run unit tests
make test                    # Full regression suite (check + lint + unit + build + diff + pty + fuzz)
make test-diff               # Run tests/diff_test.sh (GNU Bash & self-hosted ./bbshell)
make test-pty                # Run interactive PTY regression tests
make test-fuzz               # Run differential fuzzer (FUZZ_COUNT=400 FUZZ_SEED=42)
make test-spec               # Run Oils Spec suite (single: make test-spec SPEC=arith)
make test-bash               # Run GNU Bash 5.3 official suites (single: make test-bash SUITE=parser)
make test-all                # Regression suite + Oils Spec + GNU Bash official compatibility reports
make clean                   # Remove built binary (./bbshell)
```

## Verification Results

- `make lint`: **0 findings** / `make unit`: **15/15 PASS**
- `tests/diff_test.sh`: **173/173 PASS** (both GNU Bash 5.3 and self-hosted `./bbshell`)
- `tests/pty_test.py`: **10/10 PASS**
- `tests/fuzz_diff.py` (`--count 400 --seed 42`): **339/339 (100.0%)**
- `tests/spec_runner.py` (17 Oils Spec files): **472/516 (91.5%)**
- `tests/bash_tests_runner.py` (67 GNU Bash 5.3 official suites): 9 exact passes (`shopt`, `ifs`, `parser`, `extglob2`, `extglob3`, `glob-bracket`, `invert`, `precedence`, `strip`), 0 runtime traps
