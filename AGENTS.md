This is a pure-Zig project (`src/*.zig`, linking only system `-lc`).
After making any code changes:
1. Always run `make fmt` to format Zig sources, then run `make build` / `make test` (`fmt-check`, `ast-check`, unit tests, differential tests, PTY interactive tests, and differential fuzzing).
2. Always run an **adversarial review in a separate-context session** (e.g., launching a fresh isolated subagent with no shared implementation reasoning to critically inspect the diff, edge cases, POSIX/Bash compatibility pitfalls, memory/FD/signal safety, and test coverage) and address any valid findings before committing/finishing.
