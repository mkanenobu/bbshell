#!/usr/bin/env python3
"""Permanent PTY interactive regression suite for bbshell.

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
BBSHELL = os.environ.get("BBSHELL", os.path.join(REPO, "bbshell"))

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

    def _setup_ctty():
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    proc = subprocess.Popen(
        args,
        stdin=slave,
        stdout=slave,
        stderr=slave,
        cwd=cwd,
        env=env,
        preexec_fn=_setup_ctty,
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
    env["PS1"] = "BBSHELL$ "
    env["TERM"] = "xterm-256color"
    env.pop("INPUTRC", None)
    env.pop("TMUX", None)
    env.update(extra)
    return env


def test_readline_editing_and_ctrl_c():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td))
        read_all(m, 0.35)
        # Type text, Ctrl-A, insert prefix, Enter
        os.write(m, b"world\x01echo hello \r")
        out = read_all(m, 0.4)
        assert b"hello world\r\n" in out, f"got {out!r}"
        # Ctrl-C discards current line cleanly
        os.write(m, b"should_not_run\x03")
        o2 = read_all(m, 0.35)
        assert b"^C" in o2 and b"BBSHELL$ " in o2, f"got {o2!r}"
        close_pty(p, m)


def test_ctrl_r_23_line_preview_and_height_cap():
    with tempfile.TemporaryDirectory() as td:
        hf = os.path.join(td, "hist")
        with open(hf, "w") as f:
            for i in range(1, 31):
                f.write(f"echo cmd_{i:02d}\n")
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td), rows=30, cols=80)
        read_all(m, 0.35)
        # 1. Open Ctrl-R reverse picker: 23 candidates + 1 status line below query prompt
        os.write(m, b"\x12")
        out = read_all(m, 0.4)
        assert b"\x1b[7m> echo cmd_30" in out, f"missing top match: {out!r}"
        assert b"echo cmd_08" in out, f"missing 23rd match: {out!r}"
        assert b"echo cmd_07" not in out, f"exceeded 23 lines: {out!r}"
        assert b"30/30 (score)" in out, f"missing fzf-style status line: {out!r}"
        assert b"\x1b[24A" in out, f"missing cursor restore: {out!r}"
        # 2. Down moves selection downward in reverse layout, Enter pastes into line (no auto-exec)
        os.write(m, b"\x1b[B")
        o2 = read_all(m, 0.3)
        assert b"\x1b[7m> echo cmd_29" in o2, f"Down failed: {o2!r}"
        os.write(m, b"\r")
        o3 = read_all(m, 0.3)
        assert b"BBSHELL$ echo cmd_29" in o3, f"Enter did not paste into line: {o3!r}"
        assert b"\r\ncmd_29\r\n" not in o3, f"Enter should paste without auto-executing: {o3!r}"
        # 3. Second Enter executes the pasted line
        os.write(m, b"\r")
        o4 = read_all(m, 0.35)
        assert b"\r\ncmd_29\r\n" in o4, f"Exec after paste failed: {o4!r}"
        # 4. Pre-typed line is inherited as fuzzy query, and Esc restores original text
        os.write(m, b"ec 15\x12")
        o5 = read_all(m, 0.35)
        assert b"\x1b[7m> echo cmd_15" in o5, f"fuzzy query inheritance failed: {o5!r}"
        os.write(m, b"\x1b")
        o6 = read_all(m, 0.3)
        assert b"BBSHELL$ ec 15" in o6, f"Esc did not restore original line: {o6!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)
        close_pty(p, m)


def test_bind_x_shell_widget():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td))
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

        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td), cwd=work)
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
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td))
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
        p, m = spawn_pty([BBSHELL, "--rcfile", rc, "-i"], make_env(td))
        o0 = read_all(m, 0.35)
        assert b"[rc=0:pc=1]$ " in o0, f"bad initial PS1: {o0!r}"
        os.write(m, b"false\r")
        o1 = read_all(m, 0.35)
        assert b"[rc=1:pc=2]$ " in o1, f"PROMPT_COMMAND clobbered $?: {o1!r}"
        close_pty(p, m)


def test_job_control_bg_and_fg():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td))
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
        p, m = spawn_pty([BBSHELL, "--rcfile", rc, "-i"], make_env(td))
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


def test_pluggable_task_runner_completions():
    with tempfile.TemporaryDirectory() as td:
        proj = os.path.join(td, "proj")
        sub = os.path.join(proj, "src", "app")
        os.makedirs(sub)
        with open(os.path.join(proj, "Makefile"), "w") as f:
            f.write(
                ".PHONY: build deploy-prod test-unit\n"
                "CC := clang\n"
                "build:\n\t@echo build\n"
                "deploy-prod: build\n\t@echo deploy\n"
                "test-unit:\n\t@echo test\n"
            )
        with open(os.path.join(proj, "package.json"), "w") as f:
            f.write(
                '{\n'
                '  "name": "demo",\n'
                '  "scripts": {\n'
                '    "dev": "vite",\n'
                '    "build": "vite build",\n'
                '    "lint:fix": "eslint --fix ."\n'
                '  }\n'
                '}\n'
            )

        # Custom user completion directory with both a .sh plugin and an executable plugin
        custom_dir = os.path.join(td, "my_completions")
        os.makedirs(custom_dir)
        with open(os.path.join(custom_dir, "myrun.sh"), "w") as f:
            f.write(
                '_comp_myrun() {\n'
                '  COMPREPLY=( $(compgen -W "custom-task custom-other" -- "${COMP_WORDS[COMP_CWORD]}") )\n'
                '}\n'
                'complete -F _comp_myrun myrun\n'
            )
        exec_plugin = os.path.join(custom_dir, "exectool")
        with open(exec_plugin, "w") as f:
            f.write(
                "#!/bin/sh\n"
                "printf '%s\\n' deploy-staging deploy-prod\n"
            )
        os.chmod(exec_plugin, 0o755)

        env = make_env(td)
        env["BBSHELL_COMPLETION_DIRS"] = custom_dir

        # 1. Bundled make.sh plugin from project root
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], env, cwd=proj)
        read_all(m, 0.35)
        os.write(m, b"make dep\t")
        o_make = read_all(m, 0.4)
        assert b"make deploy-prod " in o_make, f"make target completion failed: {o_make!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        # 2. Bundled npm.sh & pnpm.sh walking up from nested subdirectory
        os.write(m, b"cd src/app\r")
        read_all(m, 0.25)
        os.write(m, b"npm run lin\t")
        o_npm = read_all(m, 0.4)
        assert b"npm run lint:fix " in o_npm, f"npm run completion failed: {o_npm!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        os.write(m, b"pnpm de\t")
        o_pnpm = read_all(m, 0.4)
        assert b"pnpm dev " in o_pnpm, f"pnpm script completion failed: {o_pnpm!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        # 3. Custom .sh plugin from BBSHELL_COMPLETION_DIRS
        os.write(m, b"myrun custom-t\t")
        o_sh = read_all(m, 0.4)
        assert b"myrun custom-task " in o_sh, f"custom .sh plugin failed: {o_sh!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        # 4. Custom executable plugin from BBSHELL_COMPLETION_DIRS
        os.write(m, b"exectool deploy-s\t")
        o_ex = read_all(m, 0.4)
        assert b"exectool deploy-staging " in o_ex, f"custom executable plugin failed: {o_ex!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        close_pty(p, m)


def test_interactive_pipeline_job_control():
    with tempfile.TemporaryDirectory() as td:
        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td))
        read_all(m, 0.35)

        # 1. Ctrl-Z suspends foreground pipeline and returns prompt
        os.write(m, b"sleep 10 | cat\r")
        read_all(m, 0.25)
        os.write(m, b"\x1a")
        o_stop = read_all(m, 0.45)
        assert b"Stopped" in o_stop, f"pipeline Ctrl-Z did not stop job: {o_stop!r}"
        assert b"BBSHELL$ " in o_stop, f"prompt did not return after pipeline Ctrl-Z: {o_stop!r}"

        # 2. jobs lists the stopped pipeline
        os.write(m, b"jobs\r")
        o_jobs = read_all(m, 0.35)
        assert b"[1]" in o_jobs and b"Stopped" in o_jobs, f"jobs missing stopped pipeline: {o_jobs!r}"

        # 3. fg resumes the pipeline, and Ctrl-C cleanly kills all stages and returns prompt
        os.write(m, b"fg\r")
        read_all(m, 0.25)
        os.write(m, b"\x03")
        o_int = read_all(m, 0.45)
        assert b"BBSHELL$ " in o_int, f"prompt did not return after fg + Ctrl-C: {o_int!r}"

        # 4. Direct Ctrl-C on foreground pipeline terminates immediately
        os.write(m, b"sleep 10 | cat\r")
        read_all(m, 0.25)
        os.write(m, b"\x03")
        o_int2 = read_all(m, 0.45)
        assert b"BBSHELL$ " in o_int2, f"prompt did not return after direct pipeline Ctrl-C: {o_int2!r}"

        os.write(m, b"echo pipe_jc_ok\r")
        o_ok = read_all(m, 0.35)
        assert b"pipe_jc_ok" in o_ok, f"shell unresponsive after pipeline job control: {o_ok!r}"
        close_pty(p, m)


def test_ctrl_r_shift_delete_and_pickers_and_history_sync():
    with tempfile.TemporaryDirectory() as td:
        hf = os.path.join(td, "hist")
        with open(hf, "w") as f:
            f.write("echo keep_a\necho remove_me\necho keep_b\n")
        os.makedirs(os.path.join(td, "sub dir"))
        with open(os.path.join(td, "sub dir", "note file.txt"), "w") as f:
            f.write("hi\n")

        p, m = spawn_pty([BBSHELL, "--norc", "-i"], make_env(td), rows=30, cols=80, cwd=td)
        read_all(m, 0.35)

        # 1. Ctrl-R + Down + Shift-Delete removes `echo remove_me`, persists to HISTFILE,
        #    and preserves concurrent writes appended by another tab before deletion.
        with open(hf, "a") as f:
            f.write("echo concurrent_before_del\n")
        os.write(m, b"\x12")
        read_all(m, 0.3)
        os.write(m, b"\x1b[B")  # select echo remove_me
        read_all(m, 0.25)
        os.write(m, b"\x1b[3;2~")  # Shift-Delete
        o_del = read_all(m, 0.3)
        assert b"2/2" in o_del and b"echo remove_me" not in o_del, f"Shift-Delete did not update picker: {o_del!r}"
        os.write(m, b"\x1b")  # close picker
        read_all(m, 0.25)
        with open(hf, "r") as f:
            hdata = f.read()
        assert (
            "echo remove_me" not in hdata
            and "echo keep_a" in hdata
            and "echo keep_b" in hdata
            and "echo concurrent_before_del" in hdata
        ), f"HISTFILE mismatch: {hdata!r}"

        # 2. Ctrl-T file picker inserts shell-escaped path at cursor
        os.write(m, b"ls \x14")
        o_ft = read_all(m, 0.35)
        assert b"files>" in o_ft and b"note file.txt" in o_ft, f"Ctrl-T picker failed: {o_ft!r}"
        os.write(m, b"note\r")
        o_fp = read_all(m, 0.3)
        assert b"sub\\ dir/note\\ file.txt" in o_fp, f"Ctrl-T did not insert escaped path: {o_fp!r}"
        os.write(m, b"\x03")
        read_all(m, 0.2)

        # 3. Alt-C dir picker runs `cd -- <dir>` immediately on Enter
        os.write(m, b"\x1bc")
        o_dc = read_all(m, 0.35)
        assert b"cd>" in o_dc and b"sub dir" in o_dc, f"Alt-C picker failed: {o_dc!r}"
        os.write(m, b"sub\r")
        read_all(m, 0.3)
        os.write(m, b"pwd\r")
        o_pwd = read_all(m, 0.3)
        assert b"sub dir" in o_pwd, f"Alt-C did not cd into sub dir: {o_pwd!r}"

        # 4. Concurrent multi-tab history -a followed by history -n imports external write without duplicating local_one
        os.write(m, b"echo local_one\r")
        read_all(m, 0.25)
        with open(hf, "a") as f:
            f.write("echo from_other_tab\n")
        os.write(m, b"history -a; history -n; history | tail -n 10\r")
        o_sync = read_all(m, 0.35)
        assert b"echo from_other_tab" in o_sync, f"history -a/-n skipped external tab write: {o_sync!r}"
        local_one_count = sum(1 for ln in o_sync.decode("utf-8", errors="replace").splitlines() if "echo local_one" in ln)
        assert local_one_count == 1, f"history -a/-n duplicated echo local_one ({local_one_count}x): {o_sync!r}"

        close_pty(p, m)


def main():
    print("Running PTY interactive regression tests...")
    run_test("Readline editing, Ctrl-A, and Ctrl-C", test_readline_editing_and_ctrl_c)
    run_test("Ctrl-R fzf-style reverse 23-line preview, fuzzy query, paste, and Esc restore", test_ctrl_r_23_line_preview_and_height_cap)
    run_test("Ctrl-R Shift-Delete, Ctrl-T files, Alt-C dirs, and concurrent history -a/-n", test_ctrl_r_shift_delete_and_pickers_and_history_sync)
    run_test("bind -x shell widget with READLINE_LINE/POINT", test_bind_x_shell_widget)
    run_test("~/.inputrc case-insensitive dir/file/LCP completion", test_inputrc_case_insensitive_completion)
    run_test("Programmable completion (complete -F / COMPREPLY)", test_programmable_completion)
    run_test("Pluggable task-runner completions (make, npm, pnpm, custom plugins)", test_pluggable_task_runner_completions)
    run_test("Dynamic PS1 preserves $? across PROMPT_COMMAND", test_dynamic_ps1_status_and_prompt_command)
    run_test("Interactive background job & wait", test_job_control_bg_and_fg)
    run_test("Interactive pipeline job control (Ctrl-Z, jobs, fg, Ctrl-C)", test_interactive_pipeline_job_control)
    run_test("Live fzf Ctrl-R integration (if installed)", test_fzf_ctrl_r_if_installed)
    print(f"\nPTY Summary: {passed} passed, {failed} failed")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
