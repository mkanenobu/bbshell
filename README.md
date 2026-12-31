# bbshell

A POSIX `sh` / GNU Bash 5.x-compatible shell with a built-in Readline line editor, POSIX ERE regex engine, decimal floating-point formatter, and glob expander, with zero external C library dependencies.

## Architecture

### Core Shell (`src/`)
- `src/main.zig` — CLI (`-c`/`-s`/`-l`/`-i`/`-n`/`-euo pipefail`/`--posix`/`--norc`/`--noprofile`/`--rcfile`/`--version`), startup/logout file loading (`/etc/profile`, `~/.bash_profile`, `~/.bashrc`, `~/.bbshellrc`, `~/.bash_logout`, `$BASH_ENV`, `~/.inputrc`), and interactive REPL supporting `PS1`/`PS2` (`\u`, `\h`, `\w`, `\W`, `\D{...}`, `\[...\]`, `promptvars`) and `PROMPT_COMMAND`
- `src/lexer.zig` — Lexer supporting quoting, ANSI-C `$'...'`, heredocs/`case`/comments inside `$(...)`, `${ ...; }`, `((...))` vs `( (` disambiguation, IO numbers, `{fd}>`, `&>`/`&>>`/`|&`, heredocs, `<(...)`, `=~` regexes, line numbers, and incomplete-input detection
- `src/parser.zig` — Recursive-descent parser (pipelines/`|&`/multiple `!`/`time`, redirections, `&`, `if`/`while`/`until`/`for`/`for ((...))`/`select`/`case` (`;&`, `;;&`), `[[ ... ]]`/`(( ... ))`, `coproc`, and function definitions)
- `src/ast.zig` — Structured AST built around `Word` (`[]const WordPart`)
- `src/state.zig` — Scalars, indexed arrays (dense `ArrayList` fast path with lazy sparse `AutoHashMap` transition), associative arrays, namerefs (`declare -n`), variable attributes (`-i`/`-l`/`-u`/`-r`/`-x`), dynamic scoping (`local`, `local -`), `shopt`/`set -o`, special variables (`LINENO`, `FUNCNAME`, `BASH_SOURCE`, `BASH_LINENO`, `PIPESTATUS`, `BASHPID`, `BASH_SUBSHELL`, `EPOCHSECONDS`, `OSTYPE`, `HOSTNAME`, `$-`), completion specs, key bindings, command hash table, `$(...)` parse cache, and job table
- `src/arith.zig` — `$((...))` / `((...))` / `let` arithmetic evaluator (64-bit two's-complement wrapping arithmetic, dynamic recursion, associative/indexed array elements, `++`/`--`, right-associative `**`, `base#num`, short-circuit `&&`/`||`/`?:`, and `nounset` support)
- `src/pattern.zig` — POSIX shell pattern matching (`*`, `?`, `[...]`, `[[:class:]]`), prefix/suffix stripping, pattern replacement (with $O(N)$ literal and fixed-length fast paths), and Bash `extglob` (`?`/`*`/`+`/`@`/`!`)
- `src/regex.zig` — PikeVM NFA-based POSIX ERE regex engine (`[[ =~ ]]` & `BASH_REMATCH`, 16-slot LRU compile cache, stack-first scratch allocator, linear-time guarantee, UTF-8, `[[:class:]]`, `{m,n}`, and `nocasematch`)
- `src/floatfmt.zig` — Decimal floating-point formatter (`printf %f/%F/%e/%E/%g/%G`, width, precision, flags, and round-half-to-even)
- `src/brace.zig` — Bash brace expansion (`{a,b}`, `{1..10..2}`, `{01..05}`, `{a..z}`, nested expressions)
- `src/alias.zig` — Alias expander with command-position checks, recursion prevention, and chained expansion
- `src/exec.zig` — Streaming script evaluator (`evalScriptStreaming`), per-part UTF-8 IFS word splitting, globbing/`globstar` (`**`)/`failglob`/`nullglob`, expansion engine, `[[ ... ]]`, `coproc`, and foreground pipeline job control
- `src/builtins.zig` — Shell builtins (`fc`, `history`, `bind`, `shopt`, `declare`/`local`/`readonly`, `printf`, `read`, `mapfile`, `getopts`, `pushd`/`popd`/`dirs`, `exec`, `trap`, `ulimit`, `caller`, `hash`, `type`, `command`, `complete`/`compgen`/`compopt`, `jobs`/`fg`/`bg`/`wait`/`kill`, etc.)
- `src/readline.zig` — Built-in Readline (multiline wrapping, `SIGWINCH`, UTF-8/wide-character display width, Emacs keybindings, Undo `Ctrl-_`, Kill Ring `Alt-Y`, `Alt-.`, fzf-style `--reverse` `Ctrl-R` 23-line history picker with fuzzy/smart-case/multi-token/extended search, initial query inheritance, `Ctrl-R` sort toggle, `Shift-Delete` persistent deletion, multiline ` ↳ ` preview, and paste-on-Enter, built-in `Ctrl-T` file picker and `Alt-C` directory picker, `bind -x` with `READLINE_LINE`/`READLINE_POINT` including `fzf` integration, `~/.inputrc` `completion-ignore-case`/`completion-map-case`, and programmable Tab completion)
- `src/comp_plugins.zig` — Standalone pluggable completion loader decoupled from the main shell module (lazy loading on first Tab press, supporting both `.sh` scripts and executable plugins)
- `src/sys.zig` — Pure-Zig POSIX/OS syscall layer calling system libc directly (`termios`, `ioctl(TIOCGWINSZ)`, `poll`, `fork`/`execv`/`execvp`/`waitpid`, `pipe`/`dup2`/`fcntl`, `mkstemp`/`unlink` for >4KB heredocs, `sigaction`/`setpgid`/`tcsetpgrp`, `opendir`/`readdir` with `d_type`, `stat`/`fstatat`, `getrlimit`/`setrlimit`, `localtime_r`/`strftime`)
- `src/tests.zig` — Aggregated unit test entry point

### Pluggable Completion Plugins (`completions/`)
When Tab completion is triggered for a command without an existing `complete` registration, `bbshell` searches plugin directories in priority order and loads matching plugins lazily:

1. `$BBSHELL_COMPLETION_DIRS` (colon-separated)
2. `$XDG_CONFIG_HOME/bbshell/completions` (defaults to `~/.config/bbshell/completions`)
3. `<bbshell-binary-dir>/completions` (in-repo bundled plugins)
4. `<bbshell-binary-dir>/../share/bbshell/completions` (installed bundled plugins, e.g. `~/.local/share/bbshell/completions`)

Two plugin formats are supported per command `<cmd>` (no rebuild required):
- `<cmd>.sh` — Standard Bash completion script sourced once on first Tab to register `complete -F ... <cmd>`
- `<cmd>` (`chmod +x`) — Executable plugin in any language; receives `COMP_LINE`, `COMP_POINT`, `COMP_CWORD`, and `COMP_CMD` in its environment plus command words as arguments, and prints one candidate per line to stdout

Bundled task-runner plugins: `make` (`gmake`), `npm`, `pnpm`, `yarn`, `bun`, `just`, and `cargo` (`Makefile` targets, nearest `package.json` `"scripts"` across parent directories, `justfile` recipes, and `Cargo.toml` bins/examples).

### Test Suites
- `Makefile` — Task runner for building, static checks, and test suites
- `tests/diff_test.sh` — POSIX, Bash-extension, and CLI differential tests (178 cases, run under both GNU Bash and self-hosted `./bbshell`)
- `tests/pty_test.py` — Interactive PTY regression tests (Readline, `Ctrl-R` 23-line preview, `Shift-Delete`, `Ctrl-T`/`Alt-C` pickers, concurrent `history -a`/`-n`, `bind -x`/`fzf`, `~/.inputrc` case-insensitive completion, `complete -F`, pluggable task-runner completions, `PROMPT_COMMAND`, and single-command & pipeline job control)
- `tests/fuzz_diff.py` — Grammar-based differential fuzzer comparing output and exit codes against GNU Bash 5.x
- `tests/spec_runner.py` & `tests/spec/*.test.sh` — Oils (OSH) spec test runner (17 files, 516 cases)
- `tests/bash_tests_runner.py` & `tests/bash_tests/*.tests` — GNU Bash 5.3 official test suite runner (67 suites)

## Commands (`make`)

```sh
make help                    # Show available targets
make                         # Build release binary (./bbshell)
make dev                     # Build debug binary
make install                 # Install to ~/.local/bin/bbshell (and ~/.local/share/bbshell/completions)
make uninstall               # Remove installed binary and completions
make run                     # Build and launch interactive REPL
make fmt                     # Format sources (zig fmt)
make fmt-check               # Check source formatting
make check                   # Formatting and syntax check
make unit                    # Run unit tests
make test                    # Full regression suite (check + unit + build + diff + pty + fuzz)
make test-diff               # Run tests/diff_test.sh (GNU Bash & self-hosted ./bbshell)
make test-pty                # Run interactive PTY regression tests
make test-fuzz               # Run differential fuzzer (FUZZ_COUNT=400 FUZZ_SEED=42)
make test-spec               # Run Oils Spec suite (single: make test-spec SPEC=arith)
make test-bash               # Run GNU Bash 5.3 official suites (single: make test-bash SUITE=parser)
make test-all                # Regression suite + Oils Spec + GNU Bash official compatibility reports
make clean                   # Remove built binary (./bbshell)
```

## Verification Results

- `make check` & `make unit`: **100% PASS** (21/21 unit tests)
- `tests/diff_test.sh`: **178/178 PASS** (both GNU Bash 5.3 and self-hosted `./bbshell`)
- `tests/pty_test.py`: **11/11 PASS**
- `tests/fuzz_diff.py` (`--count 400 --seed 42`): **339/339 (100.0%)**
- `tests/spec_runner.py` (17 Oils Spec files): **481/516 (93.2%)**
