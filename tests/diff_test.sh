#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BSH="$ROOT_DIR/bsh"

if [ ! -x "$BSH" ]; then
    echo "Building bsh..."
    (cd "$ROOT_DIR" && blood build bsh.main -o ./bsh) || exit 1
fi

pass=0
fail=0

run_case() {
    local name="$1"
    local code="$2"

    local bash_out bsh_out bash_rc bsh_rc
    bash_out=$(bash --posix -c "$code" 2>&1)
    bash_rc=$?
    bsh_out=$("$BSH" -c "$code" 2>&1)
    bsh_rc=$?

    if [ "$bash_out" = "$bsh_out" ] && [ "$bash_rc" -eq "$bsh_rc" ]; then
        printf "  PASS  %s\n" "$name"
        pass=$((pass + 1))
    else
        printf "  FAIL  %s\n" "$name"
        printf "    code:     %s\n" "$code"
        printf "    bash(%d): %q\n" "$bash_rc" "$bash_out"
        printf "    bsh (%d): %q\n" "$bsh_rc" "$bsh_out"
        fail=$((fail + 1))
    fi
}

echo "Running differential tests (bsh vs bash --posix)..."

run_case "simple echo" "echo hello world"
run_case "single and double quotes" "X=42; echo '\$X' \"\$X\" \"a   b\""
run_case "pipeline" "printf '3\n1\n2\n' | sort | tr '\n' ' '"
run_case "negated pipeline" "! true; echo \$?; ! false; echo \$?"
run_case "and-or short circuit" "true && echo ok || echo ng; false && echo ng || echo fallback"
run_case "subshell isolation" "A=1; (A=2; echo \$A); echo \$A"
run_case "brace group shares state" "A=1; { A=2; echo \$A; }; echo \$A"
run_case "redirection write/append/read" "f=/tmp/bsh_diff_test_$$; echo a > \$f; echo b >> \$f; cat < \$f; rm -f \$f"
run_case "fd dup 2>&1" "sh -c 'echo out; echo err >&2' 2>&1 | sort"
run_case "command substitution nested" "echo \"\$(echo \"hello \$(echo world)\")\""
run_case "arithmetic expansion" "a=6; b=7; echo \$((a * b)) \$((a += 4)) \$a"
run_case "parameter expansion defaults" "U=''; echo \"\${U:-def}\" \"\${U-def}\" \"\${UNSET:-def}\" \"\${UNSET-def}\""
run_case "parameter expansion length/alt/assign" "S=hello; echo \"\${#S}\" \"\${S:+yes}\" \"\${EMPTY:=init}\" \"\$EMPTY\""
run_case "if/elif/else" "x=2; if [ \$x -eq 1 ]; then echo one; elif [ \$x -eq 2 ]; then echo two; else echo other; fi"
run_case "while loop with break/continue" "i=0; while [ \$i -lt 5 ]; do i=\$((i + 1)); if [ \$i -eq 2 ]; then continue; fi; if [ \$i -eq 4 ]; then break; fi; echo \$i; done"
run_case "for loop" "for w in alpha beta gamma; do echo \"[\$w]\"; done"
run_case "shell function and positional params" "f() { echo \"\$#:\$1:\$2\"; return 7; }; f foo bar; echo \$?"
run_case "set positional and shift" "set -- a b c; shift; echo \"\$#:\$@\""
run_case "temp env assignment" "FOO=bar env | grep '^FOO='; echo \"after:\${FOO:-unset}\""
run_case "exit code propagation" "exit 42"

echo ""
echo "Summary: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
