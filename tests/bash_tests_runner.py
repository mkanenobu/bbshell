#!/usr/bin/env python3
"""Official GNU Bash 5.3 test suite runner comparing bbshell vs GNU Bash 5.3.

Runs the GNU Bash `tests/*.tests` scripts corresponding to features implemented
in bbshell, executing each script in an isolated copy of the test directory with
`recho`, `zecho`, and `THIS_SH` configured, and comparing stdout + exit status
against GNU Bash 5.3.

Usage:
  python3 tests/bash_tests_runner.py [tests/bash_tests/arith-for.tests ...] [--show-diff 10]
"""
import argparse
import difflib
import glob
import os
import shutil
import stat
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BBSHELL = os.environ.get("BBSHELL", os.path.join(REPO, "bbshell"))
BASH = os.environ.get("BASH_REF", "/opt/homebrew/bin/bash")
if not os.path.exists(BASH):
    BASH = "/bin/bash"
TESTS_DIR = os.path.join(REPO, "tests", "bash_tests")

RECHO_SRC = r"""#!/usr/bin/env python3
import sys

def fmt(s: bytes) -> str:
    out = []
    for b in s:
        if 1 <= b <= 31:
            out.append("^" + chr(b + 64))
        elif b == 127:
            out.append("^?")
        elif b < 128:
            out.append(chr(b))
        else:
            out.append(f"\\{b:03o}")
    return "".join(out)

for i, raw in enumerate(sys.argv[1:], 1):
    b = os.fsencode(raw) if "os" in globals() else raw.encode("utf-8", "surrogateescape")
    sys.stdout.write(f"argv[{i}] = <{fmt(b)}>\n")
"""

ZECHO_SRC = """#!/usr/bin/env python3
import sys
sys.stdout.write(" ".join(sys.argv[1:]) + "\\n")
"""


def make_helpers(bindir):
    os.makedirs(bindir, exist_ok=True)
    for name, src in [("recho", RECHO_SRC), ("zecho", ZECHO_SRC)]:
        p = os.path.join(bindir, name)
        with open(p, "w") as f:
            f.write(src)
        os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)


def run_suite(shell_bin, test_name, workdir, bindir, tmpdir, timeout=6.0):
    env = {
        "PATH": f"{bindir}:.:/opt/homebrew/bin:/usr/bin:/bin",
        "THIS_SH": shell_bin,
        "TMPDIR": tmpdir,
        "HOME": tmpdir,
        "LC_ALL": "C",
        "LANG": "C",
        "TERM": "dumb",
    }
    try:
        p = subprocess.Popen(
            [shell_bin, "--norc", "--noprofile", f"./{test_name}"],
            cwd=workdir,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        try:
            out, err = p.communicate(timeout=timeout)
            return p.returncode, out, err
        except subprocess.TimeoutExpired:
            try:
                os.killpg(p.pid, 9)
            except OSError:
                p.kill()
            p.wait(timeout=2)
            return -999, b"", b"TIMEOUT"
    except Exception as exc:
        return -998, b"", str(exc).encode()


def line_match_ratio(a_bytes, b_bytes):
    a_lines = a_bytes.decode("utf-8", "replace").splitlines()
    b_lines = b_bytes.decode("utf-8", "replace").splitlines()
    if not a_lines and not b_lines:
        return 100.0
    sm = difflib.SequenceMatcher(None, a_lines, b_lines)
    return 100.0 * sm.ratio()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="*", help="Specific .tests files to run")
    ap.add_argument("--show-diff", type=int, default=8, help="Max failing suites to show diffs for")
    ap.add_argument("--timeout", type=float, default=6.0, help="Per-test timeout in seconds")
    args = ap.parse_args()

    files = args.files
    if not files:
        files = sorted(glob.glob(os.path.join(TESTS_DIR, "*.tests")))
    if not files:
        print(f"No .tests files found in {TESTS_DIR}", file=sys.stderr)
        return 1

    exact_pass = 0
    total_suites = 0
    ratios = []
    diffs = []

    with tempfile.TemporaryDirectory() as root:
        bindir = os.path.join(root, "_bin")
        make_helpers(bindir)

        print(f"GNU Bash 5.3 Official Test Suite Comparison (bbshell vs {BASH})")
        print("=" * 78)
        print(f"{'Test Suite':<24} {'BashRC':>6} {'BbbshellellRC':>6} {'Status':>8} {'LineSim':>9}  Notes")
        print("-" * 78)

        for path in files:
            tname = os.path.basename(path)
            total_suites += 1
            with tempfile.TemporaryDirectory() as d_bash, tempfile.TemporaryDirectory() as d_bbshell:
                w_bash = os.path.join(d_bash, "t")
                w_bbshell = os.path.join(d_bbshell, "t")
                shutil.copytree(TESTS_DIR, w_bash)
                shutil.copytree(TESTS_DIR, w_bbshell)
                t_bash = os.path.join(d_bash, "tmp")
                t_bbshell = os.path.join(d_bbshell, "tmp")
                os.makedirs(t_bash)
                os.makedirs(t_bbshell)

                b_rc, b_out, b_err = run_suite(BASH, tname, w_bash, bindir, t_bash, args.timeout)
                s_rc, s_out, s_err = run_suite(BBSHELL, tname, w_bbshell, bindir, t_bbshell, args.timeout)

                b_norm = b_out.replace(d_bash.encode(), b"<TMP>").replace(BASH.encode(), b"<SH>")
                s_norm = s_out.replace(d_bbshell.encode(), b"<TMP>").replace(BBSHELL.encode(), b"<SH>")

                sim = line_match_ratio(b_norm, s_norm)
                ratios.append(sim)

                ok = (b_rc != -999) and (s_rc != -999) and (b_rc == s_rc) and (b_norm == s_norm)
                if ok:
                    exact_pass += 1
                    status = "PASS"
                    note = ""
                else:
                    if b_rc == -999 and s_rc == -999:
                        status = "BOTH_TO"
                    elif s_rc == -999:
                        status = "TIMEOUT"
                    elif b_rc == -999:
                        status = "BASH_TO"
                    else:
                        status = "DIFF"
                    note = f"bash_lines={len(b_norm.splitlines())} bbshell_lines={len(s_norm.splitlines())}"
                    if b"panic:" in s_err or b"Segmentation fault" in s_err:
                        note += " TRAP!"
                    diffs.append((tname, b_rc, s_rc, b_norm, s_norm, s_err))

                print(f"{tname:<24} {b_rc:6d} {s_rc:6d} {status:>8} {sim:8.1f}%  {note}")

    avg_sim = (sum(ratios) / len(ratios)) if ratios else 0.0
    print("-" * 78)
    print(f"EXACT PASS: {exact_pass}/{total_suites} ({100.0 * exact_pass / total_suites:.1f}%)   AVG LINE SIMILARITY: {avg_sim:.1f}%")

    if diffs and args.show_diff > 0:
        print(f"\nFirst {min(len(diffs), args.show_diff)} diffs (first 12 lines each):")
        for tname, b_rc, s_rc, b_norm, s_norm, s_err in diffs[: args.show_diff]:
            print(f"\n=== {tname} (bash rc={b_rc}, bbshell rc={s_rc}) ===")
            u = list(difflib.unified_diff(
                b_norm.decode("utf-8", "replace").splitlines(),
                s_norm.decode("utf-8", "replace").splitlines(),
                fromfile="bash",
                tofile="bbshell",
                lineterm="",
                n=1,
            ))
            for ln in u[:16]:
                print("  " + ln)
            if b"panic:" in s_err or b"Segmentation fault" in s_err:
                print("  TRAP STDERR:", s_err.decode("utf-8", "replace")[:300])

    return 0 if exact_pass == total_suites else 1


if __name__ == "__main__":
    sys.exit(main())
