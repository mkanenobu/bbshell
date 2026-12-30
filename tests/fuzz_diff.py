#!/usr/bin/env python3
"""Grammar-based Differential Fuzzer comparing bbshell against GNU Bash 5.x.

Generates randomized tricky shell snippets across:
  - quoting, escaping, ANSI-C $'...', and IFS word splitting
  - parameter expansion (${v:-}, ${v:+}, ${v#}, ${v%}, ${v//}, ${v:o:l}, ${v^})
  - indexed & associative arrays, slicing, and "${a[@]}" expansion
  - arithmetic (( )) and $(( )) (ternary, short-circuit, bitwise, base#num)
  - [[ ]] conditionals (glob, regex, numeric, logical)
  - pipelines, subshells, redirections, heredocs, and set -e / pipefail
  - functions, local dynamic scoping, and case patterns

Usage:
  python3 tests/fuzz_diff.py [--count 300] [--seed 42] [--category all]
"""
import argparse
import os
import random
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BBSHELL = os.environ.get("BBSHELL", os.path.join(REPO, "bbshell"))
BASH = os.environ.get("BASH_REF", "/opt/homebrew/bin/bash")
if not os.path.exists(BASH):
    BASH = "/bin/bash"


def run_shell(shell_bin, script, timeout=2.0):
    try:
        p = subprocess.run(
            [shell_bin, "--norc", "--noprofile", "-c", script],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
            env={"PATH": "/usr/bin:/bin:/opt/homebrew/bin", "LC_ALL": "C"},
        )
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -999, b"", b"TIMEOUT"


def gen_param_expansion(rng):
    vals = [
        "", "hello", "a b c", "foo:bar:baz", "a/b/c.tar.gz", "  lead  trail  ",
        "AbCdEf", "123_abc_456", "x*y?z", "a-b_c",
    ]
    v1 = rng.choice(vals)
    v2 = rng.choice(vals)
    set_v1 = rng.choice([True, True, False])
    setup = []
    if set_v1:
        setup.append(f"v1='{v1}'")
    else:
        setup.append("unset v1")
    setup.append(f"v2='{v2}'")

    ops = [
        '${v1:-fallback}', '${v1-fallback}', '${v1:-"a b"}',
        '${v1:+alt}', '${v1+alt}', '${v1:+$v2}',
        '${#v1}', '${v1#*:}', '${v1##*:}', '${v1%:*}', '${v1%%:*}',
        '${v1#a*}', '${v1##*a}', '${v1%/*}', '${v1%%/*}',
        '${v1/a/X}', '${v1//a/X}', '${v1/#a/X}', '${v1/%z/X}',
        '${v1:1:3}', '${v1: -3}', '${v1:1:-1}', '${v1:2}',
        '${v1^}', '${v1^^}', '${v1,}', '${v1,,}',
        '${v1@Q}',
    ]
    op = rng.choice(ops)
    quoted = rng.choice([True, False])
    ifs_choice = rng.choice([None, ":", " :", ""])
    if ifs_choice is not None:
        setup.append(f"IFS='{ifs_choice}'")
    expr = f'"{op}"' if quoted else op
    setup.append(f'printf "<%s>" {expr}; echo')
    return "; ".join(setup)


def gen_quoting_and_ifs(rng):
    ifs = rng.choice([" ", ":", " :", ",:", ""])
    pieces = [
        "'a b'", '"c  d"', 'e\\ f', "$'g\\th'", '""', "''",
        '"$x"', '$x', '"pre_${x}_suf"', 'pre_${x}_suf',
    ]
    xval = rng.choice(["", " ", "1:2::3", " p  q ", "::a::b::", "x"])
    chosen = [rng.choice(pieces) for _ in range(rng.randint(2, 4))]
    joined = rng.choice([" ", ""]) .join(chosen)
    return f"IFS='{ifs}'; x='{xval}'; printf '<%s>' {joined}; echo"


def gen_arrays(rng):
    elems = ["'a b'", "'c'", "''", "'d:e'", "'foo_1'", "'bar_2'"]
    arr_items = " ".join(rng.choice(elems) for _ in range(rng.randint(0, 4)))
    ops = [
        'printf "<%s>" "${a[@]}"; echo',
        'printf "<%s>" "${a[*]}"; echo',
        'printf "<%s>" "pre_${a[@]}_suf"; echo',
        'printf "<%s>" "${a[@]:1:2}"; echo',
        'printf "<%s>" "${a[@]#*_}"; echo',
        'printf "<%s>" "${a[@]/a/Z}"; echo',
        'echo "${#a[@]}:${!a[*]}"',
        'a+=(extra "two words"); printf "<%s>" "${a[@]}"; echo',
        'unset "a[1]"; printf "<%s>" "${!a[@]}" "${a[@]}"; echo',
    ]
    ifs = rng.choice([" ", ":", ""])
    return f"IFS='{ifs}'; a=({arr_items}); {rng.choice(ops)}"


def gen_arith(rng):
    a = rng.randint(-10, 20)
    b = rng.randint(1, 10)
    c = rng.randint(-5, 15)
    exprs = [
        f"a + b * c",
        f"(a << 2) ^ (b | 3) & 31",
        f"a > b ? a - b : b - a",
        f"0 && (a = 99) || (b = 77)",
        f"1 || (a = 1 / 0)",
        f"a++, ++b, a + b",
        f"a += b, b *= 2, a - b",
        f"16#1f + 8#10 + 2#101",
        f"2 ** 3 ** 2",
        f"~a + !0 + !a",
    ]
    e = rng.choice(exprs)
    return f"a={a}; b={b}; c={c}; echo $(( {e} )) \"a=$a b=$b\""


def gen_cond_and_case(rng):
    s = rng.choice(["hello123", "FooBar", "a/b/c", "", "10", "2", "abc_def"])
    pats = ["h*3", "*Bar", "a/*/c", "foo*", "[a-z]*[0-9]", "[[:alpha:]]*", ""]
    pat = rng.choice(pats)
    nocase = rng.choice([True, False])
    nc_cmd = "shopt -s nocasematch; " if nocase else ""
    kind = rng.choice(["glob", "regex", "case", "cmp"])
    if kind == "glob":
        return f"{nc_cmd}s='{s}'; [[ $s == {pat} ]]; echo $?"
    if kind == "regex":
        re_pat = rng.choice(["^[a-z]+([0-9]+)$", "([A-Z][a-z]+)", "^[[:alpha:]]+_[[:alpha:]]+$", "foo|foobar", "^$"])
        return f"{nc_cmd}s='{s}'; [[ $s =~ {re_pat} ]]; echo \"$?:${{BASH_REMATCH[0]}}:${{BASH_REMATCH[1]}}\""
    if kind == "case":
        return f"{nc_cmd}s='{s}'; case \"$s\" in {pat}) echo hit ;; *) echo miss ;; esac"
    s2 = rng.choice(["hello123", "FooBar", "2", "10", ""])
    op = rng.choice(["<", ">", "==", "!="])
    return f"s='{s}'; s2='{s2}'; [[ $s {op} $s2 ]]; echo $?"


def gen_control_and_subshell(rng):
    forms = [
        lambda: "set -e; (false) || echo caught; echo after:$?",
        lambda: "set -e; if false; then echo no; else echo yes; fi; echo ok",
        lambda: "set -e; ! false; echo ok:$?",
        lambda: "set -o pipefail; (exit 3) | (exit 0) | true; echo \"$?:${PIPESTATUS[*]}\"",
        lambda: "x=1; f() { local x=2; echo in:$x; g; }; g() { echo g:$x; x=3; }; f; echo out:$x",
        lambda: "for i in 1 2 3 4; do if ((i==2)); then continue; fi; if ((i==4)); then break; fi; echo $i; done",
        lambda: "x=orig; f() { echo in:$x; }; x=temp f; echo out:$x",
        lambda: "f() { local -; set -f; [[ $- == *f* ]] && echo in_f; }; f; [[ $- != *f* ]] && echo restored",
        lambda: "printf 'a b\\nc d\\n' | while IFS=' ' read -r k v; do echo \"$v:$k\"; done",
        lambda: "exec 3>&1; out=$(echo to_fd3 >&3; echo to_cap); exec 3>&-; echo \"cap=$out\"",
    ]
    return rng.choice(forms)()


GENERATORS = {
    "param": gen_param_expansion,
    "quoting": gen_quoting_and_ifs,
    "arrays": gen_arrays,
    "arith": gen_arith,
    "cond": gen_cond_and_case,
    "control": gen_control_and_subshell,
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=300, help="Total test cases to generate")
    ap.add_argument("--seed", type=int, default=42, help="Random seed")
    ap.add_argument("--category", default="all", choices=["all"] + list(GENERATORS.keys()))
    ap.add_argument("--max-show", type=int, default=20, help="Max mismatches to print")
    args = ap.parse_args()

    rng = random.Random(args.seed)
    cats = list(GENERATORS.keys()) if args.category == "all" else [args.category]

    stats = {c: [0, 0] for c in cats}  # [pass, fail]
    failures = []
    seen_scripts = set()

    for i in range(args.count):
        cat = cats[i % len(cats)]
        script = GENERATORS[cat](rng)
        if script in seen_scripts:
            continue
        seen_scripts.add(script)

        b_rc, b_out, b_err = run_shell(BASH, script)
        s_rc, s_out, s_err = run_shell(BBSHELL, script)

        if b_rc == s_rc and b_out == s_out:
            stats[cat][0] += 1
        else:
            stats[cat][1] += 1
            failures.append((cat, script, (b_rc, b_out, b_err), (s_rc, s_out, s_err)))

    total_p = sum(v[0] for v in stats.values())
    total_f = sum(v[1] for v in stats.values())
    print(f"Differential Fuzzer (seed={args.seed}, unique={total_p + total_f}, ref={BASH})")
    print("-" * 64)
    for cat in cats:
        p, f = stats[cat]
        tot = p + f
        pct = (100.0 * p / tot) if tot else 100.0
        print(f"  {cat:<10} {p:4d}/{tot:<4d} ({pct:5.1f}%)")
    print("-" * 64)
    tot_all = total_p + total_f
    pct_all = (100.0 * total_p / tot_all) if tot_all else 100.0
    print(f"  TOTAL      {total_p:4d}/{tot_all:<4d} ({pct_all:5.1f}%)  failures={total_f}")

    if failures:
        print(f"\nFirst {min(len(failures), args.max_show)} mismatches:")
        for idx, (cat, script, bref, sref) in enumerate(failures[: args.max_show], 1):
            print(f"\n[{idx}] ({cat}) script:")
            print(f"  {script}")
            print(f"  bash: rc={bref[0]} stdout={bref[1]!r}")
            print(f"  bbshell : rc={sref[0]} stdout={sref[1]!r}")
            if sref[2]:
                print(f"  bbshell stderr: {sref[2]!r}")

    return 0 if total_f == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
