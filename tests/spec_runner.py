#!/usr/bin/env python3
"""Oils (OSH) `.test.sh` compatible spec test runner comparing bbshell vs GNU Bash.

Parses standard Oils spec test files (`#### Case title` sections with
`## STDOUT:`, `## status:`, `## N-I bash`, etc.) and runs each case in an
isolated temp directory with an `argv.py` helper on PATH, comparing `bbshell`
directly against GNU Bash 5.x (stdout + exit code).

Usage:
  python3 tests/spec_runner.py [tests/spec/*.test.sh] [--show-fail 15]
"""
import argparse
import glob
import os
import stat
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BBSHELL = os.environ.get("BBSHELL", os.path.join(REPO, "bbshell"))
BASH = os.environ.get("BASH_REF", "/opt/homebrew/bin/bash")
if not os.path.exists(BASH):
    BASH = "/bin/bash"

ARGV_PY_SRC = """#!/usr/bin/env python3
import sys
print([a for a in sys.argv[1:]])
"""

PRINTENV_PY_SRC = """#!/usr/bin/env python3
import os, sys
for k in sys.argv[1:]:
    v = os.environ.get(k)
    print("None" if v is None else v)
"""


def parse_spec_file(path):
    """Parses an Oils `.test.sh` file into a list of (title, code, skip_reason)."""
    cases = []
    cur_title = None
    cur_lines = []
    in_meta_block = False
    skip_reason = None

    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if line.startswith("#### "):
                if cur_title is not None:
                    cases.append((cur_title, "\n".join(cur_lines).strip() + "\n", skip_reason))
                cur_title = line[5:].strip()
                cur_lines = []
                in_meta_block = False
                skip_reason = None
                continue
            if cur_title is None:
                continue
            if line.startswith("## END"):
                in_meta_block = False
                continue
            if line.startswith("## "):
                meta = line[3:].strip()
                if meta.startswith(("STDOUT:", "STDERR:", "OK ", "BUG ", "N-I ")):
                    if meta.endswith(":"):
                        in_meta_block = True
                    if meta.startswith("N-I ") and "bash" in meta.split():
                        skip_reason = "N-I bash"
                elif meta.startswith("compare_shells:"):
                    if "bash" not in meta:
                        skip_reason = "not for bash"
                continue
            if in_meta_block:
                continue
            cur_lines.append(line)

    if cur_title is not None:
        cases.append((cur_title, "\n".join(cur_lines).strip() + "\n", skip_reason))
    return cases


def make_helper_bin(tmpdir):
    bindir = os.path.join(tmpdir, "_spec_bin")
    os.makedirs(bindir, exist_ok=True)
    for name, src in [("argv.py", ARGV_PY_SRC), ("printenv.py", PRINTENV_PY_SRC)]:
        p = os.path.join(bindir, name)
        with open(p, "w") as f:
            f.write(src)
        os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)
    return bindir


def run_case(shell_bin, code, cwd, env, timeout=2.5):
    try:
        p = subprocess.run(
            [shell_bin, "--norc", "--noprofile", "-c", code],
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return -999, b"", b"TIMEOUT"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*", help="Spec .test.sh files")
    ap.add_argument("--show-fail", type=int, default=15, help="Max failure details to print")
    ap.add_argument("--filter", default="", help="Only run cases whose title contains substring")
    args = ap.parse_args()

    files = args.files
    if not files:
        files = sorted(glob.glob(os.path.join(REPO, "tests", "spec", "*.test.sh")))
    if not files:
        print("No spec files found in tests/spec/*.test.sh", file=sys.stderr)
        return 1

    grand_pass = 0
    grand_fail = 0
    grand_skip = 0
    all_failures = []

    with tempfile.TemporaryDirectory() as helper_root:
        bindir = make_helper_bin(helper_root)
        base_path = f"{bindir}:/opt/homebrew/bin:/usr/bin:/bin"

        print(f"Oils Spec Compatibility Matrix (bbshell vs {BASH})")
        print("=" * 72)
        print(f"{'Spec File':<30} {'Pass':>6} {'Fail':>6} {'Skip':>6} {'Rate':>8}")
        print("-" * 72)

        for path in files:
            fname = os.path.basename(path)
            cases = parse_spec_file(path)
            f_pass = 0
            f_fail = 0
            f_skip = 0

            for title, code, skip_reason in cases:
                if args.filter and args.filter.lower() not in title.lower():
                    continue
                if skip_reason or not code.strip():
                    f_skip += 1
                    continue
                # Skip tests referencing Oils-internal harness paths or $SH recursion
                if "$REPO_ROOT" in code or "$SH " in code or "osh " in code or "ysh " in code or "spec/testdata" in code:
                    f_skip += 1
                    continue

                with tempfile.TemporaryDirectory() as d_bash, tempfile.TemporaryDirectory() as d_bbshell:
                    env_bash = {"PATH": base_path, "HOME": d_bash, "TMP": d_bash, "LC_ALL": "C"}
                    env_bbshell = {"PATH": base_path, "HOME": d_bbshell, "TMP": d_bbshell, "LC_ALL": "C"}
                    b_rc, b_out, b_err = run_case(BASH, code, d_bash, env_bash)
                    s_rc, s_out, s_err = run_case(BBSHELL, code, d_bbshell, env_bbshell)

                    # Normalize temp dir paths in stdout when comparing
                    b_out_n = b_out.replace(d_bash.encode(), b"<TMP>")
                    s_out_n = s_out.replace(d_bbshell.encode(), b"<TMP>")

                    if b_rc == s_rc and b_out_n == s_out_n:
                        f_pass += 1
                    else:
                        f_fail += 1
                        all_failures.append((fname, title, code, (b_rc, b_out_n, b_err), (s_rc, s_out_n, s_err)))

            tot = f_pass + f_fail
            rate = (100.0 * f_pass / tot) if tot else 100.0
            print(f"{fname:<30} {f_pass:6d} {f_fail:6d} {f_skip:6d} {rate:7.1f}%")
            grand_pass += f_pass
            grand_fail += f_fail
            grand_skip += f_skip

    grand_tot = grand_pass + grand_fail
    grand_rate = (100.0 * grand_pass / grand_tot) if grand_tot else 100.0
    print("-" * 72)
    print(f"{'TOTAL':<30} {grand_pass:6d} {grand_fail:6d} {grand_skip:6d} {grand_rate:7.1f}%")

    if all_failures and args.show_fail > 0:
        print(f"\nFirst {min(len(all_failures), args.show_fail)} mismatches:")
        for idx, (fname, title, code, bref, sref) in enumerate(all_failures[: args.show_fail], 1):
            print(f"\n[{idx}] {fname} :: {title}")
            for ln in code.strip().splitlines()[:8]:
                print(f"    {ln}")
            print(f"  bash: rc={bref[0]} out={bref[1]!r}")
            print(f"  bbshell : rc={sref[0]} out={sref[1]!r}")
            if sref[2]:
                print(f"  bbshell stderr: {sref[2][:200]!r}")

    return 0 if grand_fail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
