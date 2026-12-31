#!/usr/bin/env bash
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
BBSHELL="$ROOT_DIR/bbshell"

if [ ! -x "$BBSHELL" ]; then
    echo "Building bbshell..."
    (cd "$ROOT_DIR" && make build) || exit 1
fi

pass=0
fail=0

run_case() {
    local name="$1"
    local code="$2"

    local bash_out bbshell_out bash_rc bbshell_rc
    bash_out=$(bash --posix -c "$code" 2>&1)
    bash_rc=$?
    bbshell_out=$("$BBSHELL" --posix -c "$code" 2>&1)
    bbshell_rc=$?

    if [ "$bash_out" = "$bbshell_out" ] && [ "$bash_rc" -eq "$bbshell_rc" ]; then
        printf "  PASS  %s\n" "$name"
        pass=$((pass + 1))
    else
        printf "  FAIL  %s\n" "$name"
        printf "    code:     %s\n" "$code"
        printf "    bash(%d): %q\n" "$bash_rc" "$bash_out"
        printf "    bbshell (%d): %q\n" "$bbshell_rc" "$bbshell_out"
        fail=$((fail + 1))
    fi
}

echo "Running differential tests (bbshell vs bash --posix)..."

run_case "simple echo" "echo hello world"
run_case "single and double quotes" "X=42; echo '\$X' \"\$X\" \"a   b\""
run_case "pipeline" "printf '3\n1\n2\n' | sort | tr '\n' ' '"
run_case "negated pipeline" "! true; echo \$?; ! false; echo \$?"
run_case "and-or short circuit" "true && echo ok || echo ng; false && echo ng || echo fallback"
run_case "subshell isolation" "A=1; (A=2; echo \$A); echo \$A"
run_case "brace group shares state" "A=1; { A=2; echo \$A; }; echo \$A"
run_case "redirection write/append/read" "f=/tmp/bbshell_diff_test_$$; echo a > \$f; echo b >> \$f; cat < \$f; rm -f \$f"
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

# Phase 2 POSIX features
run_case "case basic wildcard and alternation" "for x in foo.c bar.rs baz.txt; do case \$x in *.c|*.h) echo C ;; *.rs) echo Rust ;; *) echo Other ;; esac; done"
run_case "case quoted literal star" "x='*'; case \$x in '*') echo literal ;; *) echo any ;; esac"
run_case "case optional leading paren" "case 42 in (4[0-9]) echo forty ;; esac"
run_case "heredoc with expansion" $'X=world\ncat <<EOF\nhello $X\n$((2 + 3))\nEOF'
run_case "heredoc single-quoted literal" $'X=world\ncat <<\'EOF\'\nhello $X\n$((2 + 3))\nEOF'
run_case "heredoc strip tabs <<-" $'cat <<-EOF\n\tline1\n\t\tline2\n\tEOF'
run_case "heredoc with pipeline" $'cat <<EOF | wc -l | tr -d " "\na\nb\nc\nEOF'
run_case "param trim prefix/suffix" 'p="/usr/local/bin/bbshell"; echo "${p#*/}" "${p##*/}" "${p%/*}" "${p%%/*}"'
run_case "set -e aborts on failure" "set -e; echo before; false; echo after"
run_case "set -e exempts if/and-or/negation" "set -e; if false; then echo no; fi; false || echo recovered; ! false; echo done"
run_case "set -u allows defaults" "set -u; echo \${UNSET_ABC:-ok}; X=hi; echo \$X"
run_case "trap EXIT runs on exit" "trap 'echo cleanup' EXIT; echo work; exit 3"
run_case "trap - EXIT removes trap" "trap 'echo no' EXIT; trap - EXIT; echo ok"
run_case "read splits fields by IFS" "printf 'one two three four\n' | { read a b rest; echo \"[\$a][\$b][\$rest]\"; }"
run_case "read -r preserves backslash" "printf 'a\\\\b\n' | { read -r x; echo \"\$x\"; }"
run_case "printf formatting and reuse" "printf '%s=%03d %x\n' a 7 255 b 42 16"

# Phase 3 Interactive & Job Control features
run_case "background & and wait exit status" "(exit 7) & p=\$!; wait \$p; echo \$?"
run_case "multiple background jobs and wait all" "f=/tmp/bbshell_bg_$$; (echo a >> \$f) & (echo b >> \$f) & wait; sort \$f; rm -f \$f"
run_case "alias and unalias via eval" "alias hi='echo hello_alias'; eval 'hi'; unalias hi; alias hi 2>/dev/null; echo \$?"

run_bash_case() {
    local name="$1"
    local code="$2"

    local bash_out bbshell_out bash_rc bbshell_rc
    bash_out=$(bash -c "$code" 2>&1)
    bash_rc=$?
    bbshell_out=$("$BBSHELL" -c "$code" 2>&1)
    bbshell_rc=$?

    if [ "$bash_out" = "$bbshell_out" ] && [ "$bash_rc" -eq "$bbshell_rc" ]; then
        printf "  PASS  [bash] %s\n" "$name"
        pass=$((pass + 1))
    else
        printf "  FAIL  [bash] %s\n" "$name"
        printf "    code:     %s\n" "$code"
        printf "    bash(%d): %q\n" "$bash_rc" "$bash_out"
        printf "    bbshell (%d): %q\n" "$bbshell_rc" "$bbshell_out"
        fail=$((fail + 1))
    fi
}

echo ""
echo "Running bash-extension differential tests (bbshell vs bash)..."

run_bash_case "(( )) arithmetic command and exit codes" 'x=0; (( x++ )); echo $?; (( x == 1 )); echo $?; (( x == 2 )); echo $?'
run_bash_case "C-style for (( init; cond; step ))" 'sum=0; for ((i=1; i<=5; i++)); do if ((i == 3)); then continue; fi; ((sum += i)); done; echo $sum'
run_bash_case "[[ ]] glob and literal equality" 's="hello.blood"; [[ $s == *.blood ]] && echo glob_ok; [[ $s == "*.blood" ]] || echo lit_ok'
run_bash_case "[[ ]] logical && || ! () and < >" '[[ ( "abc" < "abd" && 10 -gt 2 ) || ! -d /tmp ]] && echo ok'
run_bash_case "[[ ]] file test -d and -e" '[[ -d /tmp && ! -e /nonexistent_bbshell_xyz ]] && echo file_ok'
run_bash_case "[[ ]] regex =~ and BASH_REMATCH" 's="item-123"; [[ $s =~ ^(item|box)-([0-9]+)$ ]] && echo "matched:$BASH_REMATCH"'
run_bash_case "ANSI-C quoting \$'...'" "printf '%s' \$'a\\tb\\nc\\x21'"
run_bash_case "brace expansion comma and nested" 'echo pre{a,b{1,2}}post'
run_bash_case "brace expansion numeric and char ranges" 'echo {1..7..2} {01..03} {a..d}'
run_bash_case "here-string <<<" 'x=world; cat <<< "hello $x"'
run_bash_case "process substitution <()" 'paste -d: <(printf "a\nb\n") <(printf "1\n2\n")'

# Step 3B: Arrays, associative arrays, local/declare/readonly, bash param expansions
run_bash_case "indexed array literal, spaces, length, negative index" 'arr=(alpha "beta gamma" delta); printf "[%s]" "${arr[@]}"; echo " len=${#arr[@]} last=${arr[-1]}"'
run_bash_case "indexed array append, sparse indices, unset elem" 'a=(x y); a+=(z); a[5]=five; unset "a[1]"; echo "${!a[@]}" "=>" "${a[@]}"'
run_bash_case "arithmetic on array elements" 'a=(10 20 30); (( a[1] += 5 )); (( a[0]++ )); echo "${a[0]} ${a[1]} $((a[0] + a[2]))"'
run_bash_case "associative array declare -A" 'declare -A m=([foo]=1 [bar]=2); k=baz; m[$k]=3; m[k$k]=4; echo "${m[foo]} ${m[bar]} ${m[baz]} ${m[kbaz]} len=${#m[@]}"'
run_bash_case "BASH_REMATCH capture groups" 's="item-123"; [[ $s =~ ^(item|box)-([0-9]+)$ ]] && echo "${#BASH_REMATCH[@]}:${BASH_REMATCH[0]}:${BASH_REMATCH[1]}:${BASH_REMATCH[2]}"'
run_bash_case "local dynamic scoping and recursion" 'x=global; inner() { echo "in:$x"; x=modified; }; outer() { local x=local_val; inner; echo "out:$x"; }; outer; echo "top:$x"'
run_bash_case "local array inside function" 'f() { local -a a=(1 2 3); echo "${a[@]}"; }; a=global; f; echo "$a"'
run_bash_case "readonly blocks reassignment" 'readonly R=42; (R=99) 2>/dev/null; echo "$?:$R"'
run_bash_case "string and array slicing" 's="abcdefg"; arr=(a b c d e); echo "${s:2:3}" "${s: -3}" "${s:1:-1}" "${arr[@]:1:3}"'
run_bash_case "pattern substitution / and //" 's="foo-bar-foo"; echo "${s/foo/baz}" "${s//foo/baz}" "${s/#foo/HEAD}" "${s/%foo/TAIL}"'
run_bash_case "case modification ^ ^^ , ,," 's="hello World"; echo "${s^}" "${s^^}" "${s,}" "${s,,}"'
run_bash_case "indirect expansion \${!ref}" 'target=hello_indirect; ref=target; echo "${!ref}"'
run_bash_case "scalar += append" 's=hello; s+=" world"; echo "$s"'

# Step 4: Practical bash compatibility
run_bash_case "PIPESTATUS array and set -o pipefail" 'set -o pipefail; (exit 2) | true | (exit 5); echo "rc=$? ps=${PIPESTATUS[@]}"'
run_bash_case "shopt -s nullglob" 'shopt -s nullglob; set -- /nonexistent_bbshell_glob_*; echo "count=$#"'
run_bash_case "shopt -s nocasematch in case and [[ ]]" 'shopt -s nocasematch; [[ "Hello" == hello ]] && echo eq_ok; [[ "HeLLo" =~ ^hello$ ]] && echo re_ok; case "FOO" in foo) echo case_ok ;; esac'
run_bash_case "shopt -s lastpipe sets vars in parent" 'shopt -s lastpipe; echo "alpha beta" | read a b; echo "$a:$b"'
run_bash_case "shopt -q exit status" 'shopt -q nullglob; echo $?; shopt -s nullglob; shopt -q nullglob; echo $?'
run_bash_case "declare -n nameref read/write/array/unset -n" 'x=10; declare -n r=x; r=25; echo "$x:$r"; a=(p q); declare -n ar=a; ar[1]=Z; echo "${a[@]}"; unset -n r; echo "${r:-unset}:$x"'
run_bash_case "source / . with args and return" 'f=/tmp/bbshell_src_$$.sh; printf "S_VAR=from_src:\$1\nreturn 7\nS_VAR=unreachable\n" > "$f"; source "$f" arg1; echo "$?:$S_VAR"; rm -f "$f"'
run_bash_case "mapfile -t with -s and -n" 'mapfile -t -s 1 -n 2 lines <<< $'"'"'zero\none\ntwo\nthree'"'"'; echo "${#lines[@]}:${lines[0]}:${lines[1]}"'
run_bash_case "command and builtin bypass functions" 'echo() { builtin echo "wrapped:$*"; }; echo hi; command echo raw; builtin echo direct'
run_bash_case "type -t classifies alias/keyword/function/builtin/file" 'shopt -s expand_aliases; f() { :; }; alias mya=ls; type -t mya if f echo sh'
run_bash_case "FUNCNAME call stack" 'inner() { echo "${FUNCNAME[0]}<-${FUNCNAME[1]}"; }; outer() { inner; }; outer'
run_bash_case "compgen -W word completion" 'compgen -W "start stop status restart" st | sort | tr "\n" ","'

# Step 5: Deep bash compatibility
run_bash_case "&> and &>> redirect stdout and stderr" 'f=/tmp/bbshell_both_$$; { echo out1; echo err1 >&2; } &> "$f"; { echo out2; echo err2 >&2; } &>> "$f"; sort "$f"; rm -f "$f"'
run_bash_case "|& pipes stdout and stderr" '{ echo out; echo err >&2; } |& sort'
run_bash_case "function keyword syntax" 'function f1 { echo "a:$1"; }; function f2() { echo "b:$1"; }; f1 hi; f2 bye'
run_bash_case "extglob in [[ == ]], case, and param replace" $'shopt -s extglob\n[[ "foo.c" == @(foo|bar).c ]] && echo eq1; [[ "hello.tmp" == !(*.tmp) ]] || echo eq2; case "abbaz" in +(a|b)z) echo case_ok ;; esac; s="xaaaby"; echo "${s//+(a|b)/_}"'
run_bash_case "trap ERR and set -E errtrace" 'trap "echo err_caught" ERR; if false; then :; fi; false; echo after; set -E; f() { false; }; f'
run_bash_case "trap RETURN on sourced script and set -T func" 'set -T; trap "echo ret_hit" RETURN; f() { echo in_f; }; f; echo done'
run_bash_case "trap DEBUG runs before each command" 'n=0; trap "((n++))" DEBUG; echo a; echo b; echo "count=$n"'
run_bash_case "getopts bundled flags, args, and silent errors" 'set -- -ab -f hello -fworld -x -- rest; while getopts ":abf:" opt; do echo "$opt:${OPTARG:-}"; done; shift $((OPTIND - 1)); echo "rem:$*"'
run_bash_case "LINENO tracks source line numbers" $'echo $LINENO\necho $LINENO\necho $LINENO'
run_bash_case "BASH_SOURCE inside sourced script" 'f=/tmp/bbshell_src2_test.sh; echo "echo \${BASH_SOURCE[0]}" > "$f"; source "$f"; rm -f "$f"'
run_bash_case "exec permanent fd redirection" 'f=/tmp/bbshell_execfd_$$; exec 3>"$f"; echo line1 >&3; echo line2 >&3; exec 3>&-; cat "$f"; rm -f "$f"'

# Step 6: Practical real-world shell essentials
run_bash_case "set -euo pipefail combined flags" 'set -euo pipefail; (exit 3) | true; echo unreachable'
run_bash_case "echo -e, -ne, and \\c stop" 'echo -e "a\tb\nc"; echo -ne "x\cy"; echo done'
run_bash_case "test -v, -t, -a, and -o" 'X=1; [ -v X -a ! -v UNSET_V ] && echo v_ok; [[ -v X && ! -t 99 ]] && echo tt_ok; [ 1 -eq 2 -o 3 -eq 3 ] && echo or_ok'
run_bash_case "read -r -d '' NUL-delimited records" 'printf "a b\0c d\0" | { while IFS= read -r -d "" item; do echo "[$item]"; done; }'
run_bash_case "read -a array and read -n count" 'printf "alpha beta gamma\n" | { read -a arr; echo "${#arr[@]}:${arr[1]}"; }; printf "abcdef" | { read -n 3 head; echo "$head"; }'
run_bash_case "declare -i, -l, -u attributes" 'declare -i n=2+3; n+=4*2; declare -l lo="HeLLo"; declare -u up="HeLLo"; echo "$n:$lo:$up"'
run_bash_case "declare -p prints scalar and array" 'x="hi"; a=(one two); declare -p x a'
run_bash_case "param transform \${v@Q}, @U, @L" "v=\"it's ok\"; echo \"\${v@Q}\" \"\${v@U}\" \"\${v@L}\""
run_bash_case "shopt -s dotglob and nocaseglob" 'd=/tmp/bbshell_glob_test_dir; rm -rf "$d"; mkdir -p "$d"; touch "$d/.hid" "$d/Foo.TXT"; shopt -s dotglob nocaseglob; echo "$d"/*.txt "$d"/.*; rm -rf "$d"'
run_bash_case "pushd, popd, and dirs" 'orig=$(pwd); pushd /tmp >/dev/null; p1=$(pwd); popd >/dev/null; p2=$(pwd); [ "$p1" != "$p2" -a "$p2" = "$orig" ] && echo dir_ok'
run_bash_case "kill background job by %1" 'sleep 10 & kill -TERM %1; wait %1 2>/dev/null; [ $? -ne 0 ] && echo killed_ok'
run_bash_case "umask set and query" 'umask 0027; umask'
run_bash_case "hash command check" 'hash sh && echo found; hash nonexistent_bbshell_cmd_xyz 2>/dev/null; echo $?'
run_bash_case "case ;& fallthrough and ;;& continue-test" 'case "ab" in a*) echo hit1 ;& z*) echo hit2 ;;& *b) echo hit3 ;; esac'
run_bash_case "UID and EUID match" 'echo "$UID:$EUID"'

# Step 7: Real-world bash script compatibility (90% use cases)
run_bash_case "hyphenated function names" 'my-util.func() { echo "hi:$1"; }; function foo-bar() { echo "fb:$1"; }; my-util.func 1; foo-bar 2'
run_bash_case "non-colon param ops +, =, ?" 'E=""; echo "e:${E+set}:${U+set}"; echo "eq:${E=def}:${U=def}:$U"; echo "q:${E?err}"'
run_bash_case "whole-array + operator empty vs non-empty" 'a=(); b=(""); c=(x y); echo "[${a[*]+y}][${b[*]+y}][${c[*]+y}]"'
run_bash_case "elementwise array trim, replace, case mod" 'arr=(foo_1 bar_2); echo "${arr[@]/_/=}" "${arr[@]#*_}" "${arr[@]^^}"'
run_bash_case "prefix variable name expansion \${!pre@}" 'BBSHELL_PRE_A=1; BBSHELL_PRE_B=2; echo "${!BBSHELL_PRE_@}"'
run_bash_case "deferred bad substitution in untaken branch" 'if false; then echo ${(M)${(k)parameters[@]}}; fi; echo ok'
run_bash_case "set -C noclobber and >| clobber override" 'f=/tmp/bbshell_nocl_$$; rm -f "$f"; set -C; echo first > "$f"; { echo second > "$f"; } 2>/dev/null; echo rc1=$?; echo override >| "$f"; cat "$f"; echo ok > /dev/null && echo devnull_ok; rm -f "$f"'
run_bash_case "set -f noglob disables pathname expansion" 'set -f; echo /tmp/*; set +f'
run_bash_case "cd -P, cd -L, cd --, pwd -P" 'orig=$(pwd -P); cd -P /tmp && cd -L -- "$orig" && [ "$(pwd -P)" = "$orig" ] && echo cd_ok'
run_bash_case "shopt standard names and shopt -o" 'shopt -s histappend checkwinsize; shopt -q histappend && echo ha_ok; shopt -oq posix || echo not_posix; shopt -so pipefail; shopt -oq pipefail && echo pf_ok'
run_bash_case "printf --, -v var, and %q" 'printf -- " (%s)\n" main; printf -v out "%s=%03d" key 7; echo "$out"; printf "%q\n" "a b"'
run_bash_case "\$- active flags include e, u, C, f" 'set -euCf; [[ $- == *e* && $- == *u* && $- == *C* && $- == *f* ]] && echo flags_ok'
run_bash_case "shopt -s globstar ** recursive glob" 'd=/tmp/bbshell_gs_$$; rm -rf "$d"; mkdir -p "$d/a/b"; touch "$d/top.txt" "$d/a/mid.txt" "$d/a/b/deep.txt"; shopt -s globstar; (cd "$d" && printf "%s\n" **/*.txt | sort); rm -rf "$d"'
run_bash_case "shopt -s globstar **/ dir-only glob" 'd=/tmp/bbshell_gsd_$$; rm -rf "$d"; mkdir -p "$d/x/y"; touch "$d/f.txt"; shopt -s globstar; (cd "$d" && printf "%s\n" **/ | sort); rm -rf "$d"'
run_bash_case "shopt -s failglob errors on unmatched glob" 'shopt -s failglob; out=$({ echo /tmp/bbshell_definitely_no_match_xyz_*; } 2>/dev/null); echo "rc=$?:out=$out"'
run_bash_case "sparse indexed array literals and += append" 'a=([2]=two [5]=five six); a+=([10]=ten eleven [2]+=!); echo "k=(${!a[@]}) v=(${a[@]})"'
run_bash_case "associative array += append and [k]+=v" 'declare -A m=([k1]=v1); m+=([k2]=v2 [k1]+=_x); echo "${m[k1]}:${m[k2]}"'
run_bash_case "read -t timeout and -u fd" 'read -t 0.05 x < <(sleep 0.25); echo "to=$?"; exec 3<<<"from_fd3"; read -r -u 3 v; exec 3<&-; echo "u=$v"'
run_bash_case "coproc default COPROC and named coproc" 'coproc { read -r a; echo "def:$a"; }; echo "hi" >&${COPROC[1]}; read -r -u ${COPROC[0]} r1; wait "$COPROC_PID"; coproc MYCP { read -r b; echo "named:$b"; }; echo "yo" >&${MYCP[1]}; read -r -u ${MYCP[0]} r2; wait "$MYCP_PID"; echo "$r1|$r2"'
run_bash_case "declare -F checks and lists functions" 'my_fn_a() { :; }; my_fn_b() { :; }; declare -F my_fn_a; declare -F no_such_fn_xyz; echo rc=$?; declare -F | grep -E "my_fn_[ab]$" | sort'
run_bash_case "compgen -P -S -A function and complete -o" 'my_c_fn() { :; }; compgen -P "pre_" -S "_suf" -W "alpha beta" -- a; compgen -A function my_c_; complete -o default -o nospace -F my_c_fn mycmd; complete -p mycmd | grep -q "my_c_fn" && echo comp_ok; compopt -o nospace 2>/dev/null || true'
run_bash_case "param expansion inside for (( )) and (( ))" 'arr=(x y z); out=""; for ((i=0; i < ${#arr[@]}; i++)); do out+="${arr[i]}"; done; (( ${#arr[@]} == 3 )) && echo "$out:${#arr[@]}"'
run_bash_case "IFS non-whitespace delimiter splitting and read" 'IFS=, read -r a b c <<< "1,,3"; echo "read:[$a][$b][$c]"; IFS=:; x="a::b:"; set -- $x; echo "split:$#:$1:$2:$3"'
run_bash_case "unset -f removes functions and unset -v removes vars" 'f() { echo fn; }; f=var; unset -v f; echo "after_v:${f:-gone}:$(f)"; unset -f f; declare -F f; echo "after_f:$?"'
run_bash_case "case modification with pattern \${s^^[eo]} and \${s@a}" 's="hello"; echo "${s^^[eo]}:${s^[h]}:${s,,[A-Z]}"; declare -irx N=42; echo "${N@a}"'
run_bash_case "\$\$ stays constant while BASHPID and BASH_SUBSHELL change" 'p=$$; echo "top:$BASH_SUBSHELL"; ( echo "sub:$BASH_SUBSHELL:$([ "$$" = "$p" ] && echo same):$([ "$BASHPID" != "$p" ] && echo diff)" )'
run_bash_case "exec {fd}>file automatic FD allocation >= 10" 'f=/tmp/bbshell_autofd_$$; exec {myfd}>"$f"; [ "$myfd" -ge 10 ] && echo "ge10"; echo "auto_ok" >&$myfd; exec {myfd}>&-; cat "$f"; rm -f "$f"'
run_bash_case "select menu loop with REPLY and break" 'printf "2\n" | { select opt in alpha beta gamma; do echo "picked:$opt:$REPLY"; break; done; } 2>/dev/null'
run_bash_case "caller and BASH_LINENO inside nested functions" $'inner() { read -r ln fn _ <<< "$(caller 0)"; echo "c0:$ln:$fn"; caller 1 >/dev/null; echo "c1rc:$?:bl:${#BASH_LINENO[@]}"; }\nouter() { inner; }\nouter'
run_bash_case "ulimit -n queries open file limit" 'n=$(ulimit -n); [ -n "$n" ] && echo "ulimit_ok"'
run_bash_case "tilde ~+ and ~- expansion" 'orig=$(pwd); cd /tmp >/dev/null; [ ~+ = "$(pwd)" ] && [ ~- = "$orig" ] && echo tilde_ok'
run_bash_case "arith base#num, ** power, bitwise compound, and let" 'echo $((16#ff + 2#1010 + 8#10 + 0x10 + 010)) $((2**10)) $((2**3**2)); a=1; ((a <<= 3, a |= 2, a ^= 1, a &= 15)); let "b=3+4" "c=b*2"; echo "$a:$b:$c"'
run_bash_case "\${arr[*]} joins with first char of IFS" 'IFS=:; a=(x y z); echo "${a[*]}"; IFS=""; echo "${a[*]}"'
run_bash_case "[[ -v arr[1] ]] and [[ -v map[k] ]]" 'a=(x y); declare -A m=([k]=v); [[ -v a[1] && ! -v a[9] && -v m[k] && ! -v m[z] ]] && [ -v "a[0]" ] && echo elem_v_ok'
run_bash_case "printf precision, float, charcode, *, and %o" 'printf "%.3s|%.2f|%d|%*s|%o|\n" abcdef 3.14159 "\"A" 5 hi 64; printf "%d\n" "'"'"'A"'
run_bash_case "test -nt, -ot, -ef file comparisons" 'f1=/tmp/bbshell_nt1_$$; f2=/tmp/bbshell_nt2_$$; touch -t 202001010000 "$f1"; touch -t 202101010000 "$f2"; [ "$f2" -nt "$f1" ] && [ "$f1" -ot "$f2" ] && [[ "$f1" -ef "$f1" ]] && echo filecmp_ok; rm -f "$f1" "$f2"'
run_bash_case "special vars OSTYPE, HOSTNAME, EPOCHSECONDS, EPOCHREALTIME" '[ -n "$OSTYPE" ] && [ -n "$HOSTNAME" ] && [ "$EPOCHSECONDS" -gt 1700000000 ] && [[ "$EPOCHREALTIME" == *.* ]] && echo spec_ok'
run_bash_case "temporary prefix assignment on shell function" 'X=orig; f() { echo "in:$X"; }; X=tmp f; echo "out:$X"'
run_bash_case "quoted pre_\${a[@]}_suf and empty array preservation" 'a=(x y z); printf "<%s>" "pre_${a[@]}_suf"; echo; b=(); printf "<%s>" "${b[@]}" "p_${b[@]}_s"; echo'
run_bash_case "local - saves and restores shell options" 'f() { local -; set -f; [[ $- == *f* ]] && echo in_f; }; f; [[ $- != *f* ]] && echo out_ok'
run_bash_case "set +o saves and restores shell options via eval" 'saved=$(set +o); set -f; eval "$saved"; [[ $- != *f* ]] && echo restored_ok'
run_bash_case "trap -p prints registered trap" 'trap "echo bye" EXIT; trap -p EXIT; trap - EXIT'
run_bash_case "export -n unexports variable while keeping value" 'export EV=hello; export -n EV; echo "shell:$EV env:$(printenv EV || echo unset)"'
run_bash_case "set -a allexport automatically exports assigned vars" 'set -a; ALLEXP=yes; set +a; NOEXP=no; echo "$(printenv ALLEXP):$(printenv NOEXP || echo unset)"'
run_bash_case "declare +u removes variable attributes" 'declare -u V=abc; echo "$V"; declare +u V; V=def; echo "$V"'
run_bash_case "arith prefix ++arr[i] and postfix arr[i]++" 'a=(10 20); echo $((a[0]++)) $((++a[1])) "${a[0]}:${a[1]}"'
run_bash_case "type -P resolves external PATH executable" 'type -P echo | grep -q "/echo$" && echo type_p_ok'
run_bash_case "unquoted \${var:-\"a b\"} preserves inner double quotes" 'printf "<%s>" ${UNSET_X:-"a b"}; echo'
run_bash_case "positional slicing \${@:off:len}, \${*:off}, and \${@: -2}" 'set -- a b c d e; printf "<%s>" "${@:2:2}"; echo "|${*:3}|${@: -2}|${@:1:2}"'
run_bash_case "positional elementwise pattern ops \${@%_*}" 'set -- foo_1 bar_2; printf "<%s>" "${@%_*}"; echo'
run_bash_case "POSIX character classes [[:digit:]] and [[:upper:]]" 's="a1b2"; shopt -s extglob; [[ "123" == +([[:digit:]]) ]] && echo re_ok; echo "${s//[[:digit:]]/X}"; case "Z" in [[:upper:]]) echo up_ok ;; esac'
run_bash_case "arith short-circuit &&, ||, ?: avoids side effects and div-by-0" 'x=0; echo $(( 0 && (x=1) )) $(( 1 || (x=2) )) $(( 0 && 1/0 )) $(( 1 ? 10 : 1/0 )) "x=$x"'
run_bash_case "CDPATH directory search" 'd=/tmp/bbshell_cdp_$$; rm -rf "$d"; mkdir -p "$d/sub"; CDPATH="$d" cd sub >/dev/null && [[ "$(pwd)" == */sub ]] && echo cdp_ok; rm -rf "$d"'
run_bash_case "wait -n waits for first finishing background job" 'sleep 0.04 & (sleep 0.2; exit 3) & wait -n; echo "first:$?"; wait; echo "done"'
run_bash_case "mapfile -t -d '' NUL-delimited and -O origin" 'mapfile -t -d "" -O 2 arr < <(printf "a\0b\0"); echo "${#arr[@]}:${!arr[*]}:${arr[2]}:${arr[3]}"'
run_bash_case "history -s, fc -lnr, and history -d match GNU Bash" 'history -c; history -s "alpha one"; history -s "beta two"; history -s "gamma three"; fc -lnr -2147483648; history -d 2; echo "---"; fc -ln -2147483648'
run_bash_case "temp prefix assignment exports to command builtin child" 'last_hist=42 command env | grep "^last_hist=42$"; echo "after:${last_hist:-unset}"'
run_bash_case "bind -x and bind -X shell command bindings" 'bind -m emacs-standard -x "\"\C-r\": __test_hist__" 2>/dev/null; bind -X 2>/dev/null | grep -q "__test_hist__" && echo bind_x_ok'
run_bash_case "bind set completion-ignore-case on/off and bind -v" 'bind "set completion-ignore-case on" 2>/dev/null; bind -v 2>/dev/null | grep "^set completion-ignore-case "; bind "set completion-ignore-case off" 2>/dev/null; bind -v 2>/dev/null | grep "^set completion-ignore-case "'
run_bash_case "built-in globbing (relative, absolute, ./, escaped space)" 'd="/tmp/bbshell_g_$$"; rm -rf "$d"; mkdir -p "$d/a b"; touch "$d/a b/x1.txt" "$d/a b/x2.txt" "$d/top.txt"; (cd "$d" && printf "<%s>" ./*.txt "a b"/*.txt); echo; rm -rf "$d"'
run_bash_case "built-in ERE regex (captures, {m,n}, POSIX classes, bad regex)" '[[ "2026-12-30" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]] && echo "${BASH_REMATCH[0]}|${BASH_REMATCH[1]}|${BASH_REMATCH[2]}|${BASH_REMATCH[3]}"; [[ "ab_12" =~ ^[[:alpha:]]+_[[:digit:]]{2}$ ]] && echo cls_ok; [[ "abc" =~ "[unclosed" ]]; echo "bad:$?"'
run_bash_case "built-in printf %f/%e/%E/%g/%G flags and rounding" 'printf "%08.2f|%+7.2f|%-7.2f|%.2e|%.2E|%g|%g\n" -3.5 3.5 3.5 1234.5 0.00456 3.1400 0.000012'
run_bash_case "large (>64KB) heredoc and here-string without pipe deadlock" 's=$(printf "%100000s" ""); n1=$(cat <<EOF | wc -c
$s
EOF
); n2=$(wc -c <<< "$s"); echo $((n1)) $((n2))'
run_bash_case "assoc array subscript expansion inside arithmetic (( ))" 'declare -A m=(); for ((i=0; i<5; i++)); do m[k$i]=$i; done; s=0; for ((i=0; i<5; i++)); do ((s += m[k$i])); done; echo "$s"'
run_bash_case "cmd subst pure builtins and subshell isolation" 'x=1; a=$(echo hi); b=$(printf "%s:%d" ok 7); c=$(printf -v x 99; echo "$x"); d=$(echo "${x:=55}"); echo "$a|$b|$c|$d|$x"'
run_bash_case "buffered read rewinds seekable fd for subsequent commands and IFS prefix isolation" 'f="/tmp/bbshell_rbuf_$$"; printf "a:b:c\nsecond line\nthird line\n" > "$f"; { IFS=: read -r x y z; rest=$(cat); } < "$f"; IFS=: read -r IFS <<< "p:q"; echo "$x|$y|$z|${rest//$'\''\n'\''/,}|${IFS:+set}"; rm -f "$f"'
run_bash_case "set -e aborts on compound command redirect failure (group/while/if/for/case)" '(set -e; { echo ok; } < /nonexistent_bbshell_e_1; echo bad1) 2>/dev/null; echo "g:$?"; (set -e; while read l; do :; done < /nonexistent_bbshell_e_2; echo bad2) 2>/dev/null; echo "w:$?"; (set -e; if true; then :; fi < /nonexistent_bbshell_e_3; echo bad3) 2>/dev/null; echo "i:$?"; (set -e; for x in 1; do :; done < /nonexistent_bbshell_e_4; echo bad4) 2>/dev/null; echo "f:$?"; (set -e; case a in a) : ;; esac < /nonexistent_bbshell_e_5; echo bad5) 2>/dev/null; echo "c:$?"; (set -e; { echo ok; } < /nonexistent_bbshell_e_6 || echo suppressed; echo after) 2>/dev/null'
run_bash_case "set -o posix inherits errexit in command substitution" 'z=$(set -o posix; set -e; x=$(false; echo posix_no); echo "x=$x"); echo "$z"'

# CLI flag checks (-euo pipefail -c, -s with args, -n noexec)
cli_bash=$(bash -euo pipefail -c 'false | true; echo no' 2>&1); cli_brc=$?
cli_bbshell=$("$BBSHELL" -euo pipefail -c 'false | true; echo no' 2>&1); cli_rc=$?
if [ "$cli_bash" = "$cli_bbshell" ] && [ "$cli_brc" -eq "$cli_rc" ]; then
    printf "  PASS  [cli]  -euo pipefail -c\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  -euo pipefail -c\n"; fail=$((fail + 1))
fi

st_bash=$(printf 'echo "$#:$1:$2"\n' | bash -s foo bar)
st_bbshell=$(printf 'echo "$#:$1:$2"\n' | "$BBSHELL" -s foo bar)
if [ "$st_bash" = "$st_bbshell" ]; then
    printf "  PASS  [cli]  -s with positional args\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  -s with positional args\n"; fail=$((fail + 1))
fi

ne_bbshell=$("$BBSHELL" -n -c 'echo should_not_run' 2>&1); ne_rc=$?
if [ -z "$ne_bbshell" ] && [ "$ne_rc" -eq 0 ]; then
    printf "  PASS  [cli]  -n noexec skips execution\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  -n noexec skips execution\n"; fail=$((fail + 1))
fi

# Startup & shutdown files (.bashrc, .bash_profile, .bash_logout, --norc, --noprofile, --rcfile, BASH_ENV)
rc_tmp="/tmp/bbshell_rc_test_$$"
rm -rf "$rc_tmp" && mkdir -p "$rc_tmp"
printf 'FROM_RC=bashrc_loaded\n' > "$rc_tmp/.bashrc"
printf 'FROM_PROF=profile_loaded\n' > "$rc_tmp/.bash_profile"
printf 'echo logout_ran\n' > "$rc_tmp/.bash_logout"
printf 'FROM_CUSTOM=custom_rc\n' > "$rc_tmp/custom.rc"
printf 'FROM_ENV=bash_env_loaded\n' > "$rc_tmp/env.sh"

rc_out=$(HOME="$rc_tmp" "$BBSHELL" -i -c 'echo "$FROM_RC:${PS1:+has_ps1}"' 2>/dev/null)
if [ "$rc_out" = "bashrc_loaded:has_ps1" ]; then
    printf "  PASS  [cli]  auto-load ~/.bashrc on interactive -i\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  auto-load ~/.bashrc on interactive -i (got: %s)\n" "$rc_out"; fail=$((fail + 1))
fi

norc_out=$(HOME="$rc_tmp" "$BBSHELL" --norc -i -c 'echo "${FROM_RC:-none}"' 2>/dev/null)
if [ "$norc_out" = "none" ]; then
    printf "  PASS  [cli]  --norc skips ~/.bashrc\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  --norc skips ~/.bashrc (got: %s)\n" "$norc_out"; fail=$((fail + 1))
fi

cust_out=$(HOME="$rc_tmp" "$BBSHELL" --rcfile "$rc_tmp/custom.rc" -i -c 'echo "${FROM_RC:-none}:$FROM_CUSTOM"' 2>/dev/null)
if [ "$cust_out" = "none:custom_rc" ]; then
    printf "  PASS  [cli]  --rcfile overrides ~/.bashrc\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  --rcfile overrides ~/.bashrc (got: %s)\n" "$cust_out"; fail=$((fail + 1))
fi

login_out=$(HOME="$rc_tmp" "$BBSHELL" -l -c 'shopt -q login_shell && echo "$FROM_PROF:login_on"' 2>/dev/null)
if [ "$login_out" = "$(printf 'profile_loaded:login_on\nlogout_ran')" ]; then
    printf "  PASS  [cli]  -l loads ~/.bash_profile and runs ~/.bash_logout\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  -l loads ~/.bash_profile and runs ~/.bash_logout (got: %s)\n" "$login_out"; fail=$((fail + 1))
fi

noprof_out=$(HOME="$rc_tmp" "$BBSHELL" -l --noprofile -c 'echo "${FROM_PROF:-none}"' 2>/dev/null)
if [ "$noprof_out" = "none" ]; then
    printf "  PASS  [cli]  --noprofile skips ~/.bash_profile and ~/.bash_logout\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  --noprofile skips ~/.bash_profile and ~/.bash_logout (got: %s)\n" "$noprof_out"; fail=$((fail + 1))
fi

benv_out=$(BASH_ENV="$rc_tmp/env.sh" "$BBSHELL" -c 'echo "$FROM_ENV"' 2>/dev/null)
if [ "$benv_out" = "bash_env_loaded" ]; then
    printf "  PASS  [cli]  BASH_ENV loaded for non-interactive shell\n"; pass=$((pass + 1))
else
    printf "  FAIL  [cli]  BASH_ENV loaded for non-interactive shell (got: %s)\n" "$benv_out"; fail=$((fail + 1))
fi
rm -rf "$rc_tmp"

echo ""
echo "Summary: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
