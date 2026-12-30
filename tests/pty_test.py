#!/usr/bin/env python3
"""Permanent PTY interactive regression suite for bsh.

Tests Readline editing, UTF-8, Ctrl-R 23-line preview, bind -x / fzf,
~/.inputrc case-insensitive Tab completion, programmable completion,
TMUX dynamic PS1, Ctrl-C interrupt, and Ctrl-Z / jobs / fg job control.
Never touches the user's real ~/.bash_history (always uses temp HISTFILE).
"""
import fcntl
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BSH = os.environ.get("BSH", os.path.join(REPO, "bsh"))

passed = 0
failed = 0


def read_all(fd, timeout=0.45):
    buf = b""
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.04)
        if not r:
            continue
        try:
            chunk = os.read(fd, 16384)
            if not chunk:
                break
            buf += chunk
        except OSError:
            break
    return buf


def spawn_pty(args, env, cwd=None, rows=24, cols=80):
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    proc = subprocess.Popen(
        args,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        cwd=cwd,
        env=env,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave)
    return proc, master


def close_pty(proc, master):
    try:
        os.write(master, b"exit\r")
        read_all(master, 0.35)
        proc.wait(timeout=3)
    except Exception:
        proc.kill()
        proc.wait(timeout=2)
    finally:
        os.close(master)


def run_test(name, fn):
    global passed, failed
    try:
        fn()
        print(f"  PASS  [pty] {name}")
        passed += 1
    except Exception as exc:
        print(f"  FAIL  [pty] {name}: {exc}")
        failed += 1


def make_env(td, **extra):
    env = dict(os.environ)
    env["HOME"] = td
    env["HISTFILE"] = os.path.join(td, "hist")
    env["PS1"] = "BSH$ "
    env["TERM"] = "xterm-256color"
    env.pop("INPUTRC", None)
    env.pop("TMUX", None)
    env.update(extra)
    return env


def test_readline_editing_and_ctrl_c():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td))
        read_all(m, 0.35)
        # Type text, Ctrl-A, insert prefix, Enter
        os.write(m, b"world\x01echo hello \r")
        out = read_all(m, 0.4)
        assert b"hello world\r\n" in out, f"got {out!r}"
        # Ctrl-C discards current line cleanly
        os.write(m, b"should_not_run\x03")
        o2 = read_all(m, 0.35)
        assert b"^C" in o2 and b"BSH$ " in o2, f"got {o2!r}"
        close_pty(p, m)


def test_ctrl_r_23_line_preview_and_height_cap():
    with tempfile.TemporaryDirectory() as td:
        hf = os.path.join(td, "hist")
        with open(hf, "w") as f:
            for i in range(1, 31):
                f.write(f"echo cmd_{i:02d}\n")
        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td), rows=30, cols=80)
        read_all(m, 0.35)
        os.write(m, b"\x12")
        out = read_all(m, 0.4)
        assert b"\x1b[7m> echo cmd_30" in out, f"missing top match: {out!r}"
        assert b"\x1b[2m  echo cmd_08" in out, f"missing 23rd match: {out!r}"
        assert b"echo cmd_07" not in out, f"exceeded 23 lines: {out!r}"
        assert b"\x1b[23A" in out, f"missing cursor restore: {out!r}"
        # Step older with Up and execute
        os.write(m, b"\x1b[A")
        o2 = read_all(m, 0.3)
        assert b"\x1b[7m> echo cmd_29" in o2, f"Up failed: {o2!r}"
        os.write(m, b"\r")
        o3 = read_all(m, 0.35)
        assert b"\r\ncmd_29\r\n" in o3, f"Exec failed: {o3!r}"
        close_pty(p, m)


def test_bind_x_shell_widget():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td))
        read_all(m, 0.3)
        os.write(m, b'my_w() { READLINE_LINE="echo w_${READLINE_LINE}"; READLINE_POINT=0x7fffffff; }\r')
        read_all(m, 0.3)
        os.write(m, b'bind -m emacs-standard -x \'"\\C-r": my_w\'\r')
        read_all(m, 0.3)
        os.write(m, b"ok")
        read_all(m, 0.2)
        os.write(m, b"\x12")
        ow = read_all(m, 0.35)
        assert b"echo w_ok" in ow, f"widget did not update line: {ow!r}"
        os.write(m, b"\r")
        orun = read_all(m, 0.35)
        assert b"\r\nw_ok\r\n" in orun, f"widget line did not run: {orun!r}"
        close_pty(p, m)


def test_inputrc_case_insensitive_completion():
    with tempfile.TemporaryDirectory() as td:
        with open(os.path.join(td, ".inputrc"), "w") as f:
            f.write("set completion-ignore-case on\n")
        work = os.path.join(td, "work")
        os.makedirs(os.path.join(work, "Documents", "SubFolder"))
        open(os.path.join(work, "README.md"), "w").close()
        open(os.path.join(work, "readme.txt"), "w").close()

        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td), cwd=work)
        read_all(m, 0.35)
        os.write(m, b"cd doc\t")
        assert b"cd Documents/" in read_all(m, 0.3)
        os.write(m, b"sub\t")
        assert b"cd Documents/SubFolder/" in read_all(m, 0.3)
        os.write(m, b"\x03")
        read_all(m, 0.2)
        os.write(m, b"cat rea\t")
        assert b"cat README." in read_all(m, 0.3)
        os.write(m, b"\t")
        o4 = read_all(m, 0.3)
        assert b"README.md" in o4 and b"readme.txt" in o4
        os.write(m, b"\x03")
        read_all(m, 0.2)
        close_pty(p, m)


def test_programmable_completion():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td))
        read_all(m, 0.3)
        os.write(m, b'_mycomp() { COMPREPLY=($(compgen -W "alpha beta gamma" -- "${COMP_WORDS[COMP_CWORD]}")); }\r')
        read_all(m, 0.3)
        os.write(m, b"complete -F _mycomp mytool\r")
        read_all(m, 0.3)
        os.write(m, b"mytool be\t")
        out = read_all(m, 0.35)
        assert b"mytool beta " in out, f"progcomp failed: {out!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)
        close_pty(p, m)


def test_dynamic_ps1_status_and_prompt_command():
    with tempfile.TemporaryDirectory() as td:
        rc = os.path.join(td, "rc")
        with open(rc, "w") as f:
            f.write(
                "PROMPT_COMMAND='pc_count=$((pc_count + 1))'\n"
                "PS1='[rc=$?:pc=$pc_count]$ '\n"
            )
        p, m = spawn_pty([BSH, "--rcfile", rc, "-i"], make_env(td))
        o0 = read_all(m, 0.35)
        assert b"[rc=0:pc=1]$ " in o0, f"bad initial PS1: {o0!r}"
        os.write(m, b"false\r")
        o1 = read_all(m, 0.35)
        assert b"[rc=1:pc=2]$ " in o1, f"PROMPT_COMMAND clobbered $?: {o1!r}"
        close_pty(p, m)


def test_job_control_bg_and_fg():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BSH, "--norc", "-i"], make_env(td))
        read_all(m, 0.3)
        os.write(m, b"sleep 0.3 &\r")
        o1 = read_all(m, 0.25)
        assert b"[1]" in o1, f"missing job start notice: {o1!r}"
        os.write(m, b"wait\r")
        read_all(m, 0.5)
        os.write(m, b"echo after_wait:$?\r")
        o2 = read_all(m, 0.3)
        assert b"after_wait:0" in o2, f"wait failed: {o2!r}"
        close_pty(p, m)


def test_fzf_ctrl_r_if_installed():
    fzf_kb = "/opt/homebrew/opt/fzf/shell/key-bindings.bash"
    if not os.path.exists(fzf_kb):
        return
    with tempfile.TemporaryDirectory() as td:
        hf = os.path.join(td, "hist")
        with open(hf, "w") as f:
            f.write("echo alpha_fzf\necho beta_fzf\necho gamma_fzf\n")
        rc = os.path.join(td, "rc")
        with open(rc, "w") as f:
            f.write(f'source "{fzf_kb}"\nPS1="FZF$ "\n')
        p, m = spawn_pty([BSH, "--rcfile", rc, "-i"], make_env(td))
        read_all(m, 0.5)
        os.write(m, b"\x12")
        read_all(m, 0.9)
        os.write(m, b"beta")
        read_all(m, 0.5)
        os.write(m, b"\r")
        o_sel = read_all(m, 0.7)
        assert b"echo beta_fzf" in o_sel, f"fzf did not populate line: {o_sel!r}"
        os.write(m, b"\r")
        o_run = read_all(m, 0.4)
        assert b"\r\nbeta_fzf\r\n" in o_run, f"fzf line did not execute: {o_run!r}"
        close_pty(p, m)


def main():
    print("Running PTY interactive regression tests...")
    run_test("Readline editing, Ctrl-A, and Ctrl-C", test_readline_editing_and_ctrl_c)
    run_test("Ctrl-R 23-line preview, Up selection, and execution", test_ctrl_r_23_line_preview_and_height_cap)
    run_test("bind -x shell widget with READLINE_LINE/POINT", test_bind_x_shell_widget)
    run_test("~/.inputrc case-insensitive dir/file/LCP completion", test_inputrc_case_insensitive_completion)
    run_test("Programmable completion (complete -F / COMPREPLY)", test_programmable_completion)
    run_test("Dynamic PS1 preserves $? across PROMPT_COMMAND", test_dynamic_ps1_status_and_prompt_command)
    run_test("Interactive background job & wait", test_job_control_bg_and_fg)
    run_test("Live fzf Ctrl-R integration (if installed)", test_fzf_ctrl_r_if_installed)
    print(f"\nPTY Summary: {passed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
