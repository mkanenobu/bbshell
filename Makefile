ZIG        ?= zig
ZIG_TARGET ?= aarch64-macos.15.0
ZIG_FLAGS  ?= -target $(ZIG_TARGET) -lc
BASH_REF   ?= $(shell [ -x /opt/homebrew/bin/bash ] && echo /opt/homebrew/bin/bash || echo /bin/bash)
PYTHON     ?= python3
BIN        ?= $(CURDIR)/bbshell
PREFIX     ?= $(HOME)/.local
BINDIR     ?= $(PREFIX)/bin
DATADIR    ?= $(PREFIX)/share/bbshell

SRCS       := src/main.zig
FUZZ_COUNT ?= 400
FUZZ_SEED  ?= 42
TIMEOUT    ?= 5.0

.DEFAULT_GOAL := build

.PHONY: help build dev install uninstall fmt fmt-check check unit test test-diff test-pty test-fuzz test-spec test-bash test-all run clean

help: ## Show available targets
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

build: ## Build release binary (./bbshell)
	$(ZIG) build-exe $(ZIG_FLAGS) -O ReleaseFast $(SRCS) -femit-bin=$(BIN)

dev: ## Build debug binary (./bbshell)
	$(ZIG) build-exe $(ZIG_FLAGS) -O Debug $(SRCS) -femit-bin=$(BIN)

install: build ## Install binary to ~/.local/bin/bbshell and completions to ~/.local/share/bbshell
	mkdir -p $(BINDIR) $(DATADIR)/completions
	install -m 755 $(BIN) $(BINDIR)/bbshell
	install -m 644 completions/*.sh $(DATADIR)/completions/

uninstall: ## Remove installed binary and completions
	rm -f $(BINDIR)/bbshell
	rm -rf $(DATADIR)/completions

fmt: ## Format Zig sources in place (zig fmt)
	$(ZIG) fmt src

fmt-check: ## Check Zig source formatting
	$(ZIG) fmt --check src

check: fmt-check ## Check formatting and syntax of Zig sources
	@for f in src/*.zig; do $(ZIG) ast-check "$$f" || exit 1; done

unit: ## Run Zig unit tests
	$(ZIG) test $(ZIG_FLAGS) src/tests.zig

test-diff: build ## Run POSIX & Bash differential tests (GNU Bash + self-hosted bbshell)
	$(BASH_REF) tests/diff_test.sh
	$(BIN) tests/diff_test.sh

test-pty: build ## Run interactive PTY regression tests (Readline, Ctrl-R, fzf, inputrc)
	BBSHELL=$(BIN) $(PYTHON) tests/pty_test.py

test-fuzz: build ## Run differential fuzzer (FUZZ_COUNT=400 FUZZ_SEED=42)
	BBSHELL=$(BIN) BASH_REF=$(BASH_REF) $(PYTHON) tests/fuzz_diff.py --count $(FUZZ_COUNT) --seed $(FUZZ_SEED)

test-spec: build ## Run Oils (OSH) spec suite (optional: SPEC=arith)
ifdef SPEC
	BBSHELL=$(BIN) BASH_REF=$(BASH_REF) $(PYTHON) tests/spec_runner.py tests/spec/$(SPEC).test.sh $(SPEC_ARGS)
else
	BBSHELL=$(BIN) BASH_REF=$(BASH_REF) $(PYTHON) tests/spec_runner.py $(SPEC_ARGS)
endif

test-bash: build ## Run GNU Bash 5.3 official suites (optional: SUITE=parser TIMEOUT=5.0)
ifdef SUITE
	BBSHELL=$(BIN) BASH_REF=$(BASH_REF) $(PYTHON) tests/bash_tests_runner.py tests/bash_tests/$(SUITE).tests --timeout $(TIMEOUT) $(BASH_TEST_ARGS)
else
	BBSHELL=$(BIN) BASH_REF=$(BASH_REF) $(PYTHON) tests/bash_tests_runner.py --timeout $(TIMEOUT) $(BASH_TEST_ARGS)
endif

test: check unit build test-diff test-pty test-fuzz ## Run full regression suite (must pass 100%)

test-all: test ## Run regression suite plus Oils spec & GNU Bash official compatibility reports
	-$(MAKE) test-spec
	-$(MAKE) test-bash

run: build ## Build and launch interactive bbshell
	$(BIN)

clean: ## Remove built binary
	rm -f $(BIN)
