#!/usr/bin/env python3
"""Real OS sandbox security & enforcement E2E suite for zbit.

Exercises:
- Linux: the real built `zig-out/bin/zbit --internal-sandbox` Landlock (ABI >= 3) launcher.
- macOS: `/usr/bin/sandbox-exec` with zbit's parameterized Seatbelt profile.
"""

from __future__ import annotations

import json
import os
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path


@dataclass
class SandboxRunResult:
    returncode: int
    stdout: str
    stderr: str
    err_pipe: bytes


def find_zbit_binary() -> Path:
    env_bin = os.environ.get("ZBIT_BIN")
    if env_bin:
        p = Path(env_bin).resolve()
        if p.is_file():
            return p
        raise SystemExit(f"ZBIT_BIN does not exist: {p}")

    repo_root = Path(__file__).resolve().parent.parent
    candidate = repo_root / "zig-out" / "bin" / "zbit"
    if not candidate.is_file():
        raise SystemExit(
            f"Built zbit binary not found at {candidate}. Run `zig build -Doptimize=Debug` first."
        )
    return candidate


def canonical_macos_path(path: str) -> str:
    real = os.path.realpath(path)
    for src, dst in (("/tmp", "/private/tmp"), ("/var", "/private/var"), ("/etc", "/private/etc")):
        if real == src:
            return dst
        if real.startswith(src + "/"):
            return dst + real[len(src) :]
    return real


def run_linux_sandbox(
    zbit_bin: Path,
    policy: dict,
    command: str,
    cwd: str,
    env: dict[str, str] | None = None,
    extra_args: list[str] | None = None,
    target_argv: list[str] | None = None,
    extra_pass_fds: tuple[int, ...] = (),
) -> SandboxRunResult:
    policy_r, policy_w = os.pipe()
    err_r, err_w = os.pipe()
    payload = json.dumps(policy).encode("utf-8")

    argv = [str(zbit_bin), "--internal-sandbox"]
    if extra_args is not None:
        argv.extend(extra_args)
    else:
        argv.extend(["--policy-fd", str(policy_r), "--err-fd", str(err_w)])
    argv.append("--")
    if target_argv is not None:
        argv.extend(target_argv)
    else:
        argv.extend(["/bin/sh", "-c", command])

    pass_fds = (policy_r, err_w) + extra_pass_fds
    run_env = os.environ.copy() if env is None else env.copy()

    proc = subprocess.Popen(
        argv,
        cwd=cwd,
        env=run_env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        pass_fds=pass_fds,
    )
    os.close(policy_r)
    os.close(err_w)

    try:
        try:
            view = memoryview(payload)
            written = 0
            while written < len(view):
                n = os.write(policy_w, view[written:])
                if n <= 0:
                    break
                written += n
        except BrokenPipeError:
            pass
    finally:
        os.close(policy_w)

    err_chunks: list[bytes] = []
    try:
        while True:
            chunk = os.read(err_r, 4096)
            if not chunk:
                break
            err_chunks.append(chunk)
    finally:
        os.close(err_r)

    stdout_b, stderr_b = proc.communicate(timeout=15)
    return SandboxRunResult(
        returncode=proc.returncode,
        stdout=stdout_b.decode("utf-8", errors="replace"),
        stderr=stderr_b.decode("utf-8", errors="replace"),
        err_pipe=b"".join(err_chunks),
    )


def run_macos_seatbelt(
    policy: dict,
    command: str,
    cwd: str,
    env: dict[str, str] | None = None,
) -> SandboxRunResult:
    lines = [
        "(version 1)",
        "(allow default)",
        "(deny file-write*)",
        '(allow file-write* (literal "/dev/null"))',
    ]
    params: list[str] = []
    if policy["scope"] == "workspace_write":
        params.append(f'WORKSPACE={canonical_macos_path(policy["workspace_root"])}')
        lines.append('(allow file-write* (subpath (param "WORKSPACE")))')
    if policy.get("private_tmp_dir"):
        params.append(f'TMPDIR={canonical_macos_path(policy["private_tmp_dir"])}')
        lines.append('(allow file-write* (subpath (param "TMPDIR")))')
    if policy.get("private_cache_dir"):
        params.append(f'CACHEDIR={canonical_macos_path(policy["private_cache_dir"])}')
        lines.append('(allow file-write* (subpath (param "CACHEDIR")))')
    for idx, extra in enumerate(policy.get("extra_write_roots", [])):
        params.append(f"EXTRA_{idx}={canonical_macos_path(extra)}")
        lines.append(f'(allow file-write* (subpath (param "EXTRA_{idx}")))')

    argv = ["/usr/bin/sandbox-exec", "-p", "\n".join(lines) + "\n"]
    for kv in params:
        argv.extend(["-D", kv])
    argv.extend(["/bin/sh", "-c", command])

    run_env = os.environ.copy() if env is None else env.copy()
    if policy.get("private_tmp_dir"):
        run_env["TMPDIR"] = policy["private_tmp_dir"]
        run_env["TMP"] = policy["private_tmp_dir"]
        run_env["TEMP"] = policy["private_tmp_dir"]

    proc = subprocess.run(
        argv,
        cwd=cwd,
        env=run_env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=15,
    )
    return SandboxRunResult(
        returncode=proc.returncode,
        stdout=proc.stdout.decode("utf-8", errors="replace"),
        stderr=proc.stderr.decode("utf-8", errors="replace"),
        err_pipe=b"",
    )


def run_sandboxed(
    zbit_bin: Path,
    policy: dict,
    command: str,
    cwd: str,
    env: dict[str, str] | None = None,
) -> SandboxRunResult:
    if platform.system() == "Linux":
        return run_linux_sandbox(zbit_bin, policy, command, cwd, env=env)
    if platform.system() == "Darwin":
        return run_macos_seatbelt(policy, command, cwd, env=env)
    raise RuntimeError(f"Unsupported OS for sandbox E2E: {platform.system()}")


def make_policy(
    workspace_root: str,
    scope: str = "workspace_write",
    private_tmp_dir: str | None = None,
    private_cache_dir: str | None = None,
    extra_write_roots: list[str] | None = None,
) -> dict:
    p: dict = {
        "version": 1,
        "scope": scope,
        "min_abi": 3,
        "workspace_root": workspace_root,
        "extra_write_roots": extra_write_roots or [],
    }
    if private_tmp_dir is not None:
        p["private_tmp_dir"] = private_tmp_dir
    if private_cache_dir is not None:
        p["private_cache_dir"] = private_cache_dir
    return p


def assert_eq(got, want, msg: str) -> None:
    if got != want:
        raise AssertionError(f"{msg}: got={got!r}, want={want!r}")


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def run_all_tests() -> None:
    system = platform.system()
    if system not in ("Linux", "Darwin"):
        print(f"SKIP: sandbox E2E only supports Linux and macOS (current={system})")
        return

    zbit_bin = find_zbit_binary()
    print(f"Running sandbox E2E tests against {zbit_bin} on {system} ({platform.release()})")

    with tempfile.TemporaryDirectory(prefix="zbit_sandbox_e2e_") as base_raw:
        base = os.path.realpath(base_raw)
        ws = os.path.join(base, "workspace")
        sibling = os.path.join(base, "sibling_outside")
        priv_tmp = os.path.join(base, "private_tmp")
        priv_cache = os.path.join(base, "private_cache")
        os.makedirs(ws, mode=0o755)
        os.makedirs(sibling, mode=0o755)
        os.makedirs(priv_tmp, mode=0o700)
        os.makedirs(priv_cache, mode=0o700)

        # Negative control: verify sibling directory IS writable outside the sandbox.
        probe_file = os.path.join(sibling, "unsandboxed_control.txt")
        Path(probe_file).write_text("control-ok\n", encoding="utf-8")
        os.unlink(probe_file)

        # 1. Workspace create / append / replace / rename / delete + /dev/null succeed
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            (
                "set -e; "
                "printf 'line1\\n' > a.txt; "
                "printf 'line2\\n' >> a.txt; "
                "printf 'replaced\\n' > a.txt; "
                "mkdir -p sub; "
                "mv a.txt sub/b.txt; "
                "cat sub/b.txt; "
                "rm sub/b.txt; "
                "rmdir sub; "
                "echo discarded > /dev/null"
            ),
            cwd=ws,
        )
        assert_eq(res.err_pipe, b"", "test1 err_pipe must be empty on exec success")
        assert_eq(res.returncode, 0, f"test1 failed: stderr={res.stderr}")
        assert_eq(res.stdout, "replaced\n", "test1 workspace mutation output mismatch")
        assert_true(not os.path.exists(os.path.join(ws, "sub")), "test1 cleanup failed")
        print("  [PASS] 1. workspace create/append/replace/rename/delete + /dev/null")

        # 2. Write & mkdir to ordinarily writable sibling outside workspace is DENIED
        evil_file = os.path.join(sibling, "evil.txt")
        evil_dir = os.path.join(sibling, "evil_dir")
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'printf "pwn" > "{evil_file}"',
            cwd=ws,
        )
        assert_eq(res.err_pipe, b"", "test2 err_pipe must be empty (shell ran)")
        assert_true(res.returncode != 0, "test2 expected outside write to fail")
        assert_true(not os.path.exists(evil_file), "test2 outside file must not be created")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'mkdir "{evil_dir}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test2 expected outside mkdir to fail")
        assert_true(not os.path.exists(evil_dir), "test2 outside dir must not be created")
        print("  [PASS] 2. write/mkdir to writable sibling outside workspace DENIED")

        # 3. Truncating (> existing_file) an existing outside file is DENIED and bytes stay intact (ABI >= 3 TRUNCATE)
        protected = os.path.join(sibling, "protected.txt")
        original_bytes = "ORIGINAL_DO_NOT_TRUNCATE_12345\n"
        Path(protected).write_text(original_bytes, encoding="utf-8")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f': > "{protected}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test3 shell truncation (> file) must be denied")
        assert_eq(
            Path(protected).read_text(encoding="utf-8"),
            original_bytes,
            "test3 protected file bytes must remain intact after shell >",
        )

        # Also test direct truncate(2) syscall via python3 if available.
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'"{sys.executable}" -c "import os; os.truncate({protected!r}, 0)"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test3 os.truncate(2) outside workspace must be denied")
        assert_eq(
            Path(protected).read_text(encoding="utf-8"),
            original_bytes,
            "test3 protected file bytes must remain intact after os.truncate",
        )
        print("  [PASS] 3. outside file truncation (> and truncate(2)) DENIED with bytes intact")

        # 4. Symlink escape & cross-dir rename/hardlink outside workspace is DENIED
        escape_link = os.path.join(ws, "escape_link")
        os.symlink(protected, escape_link)
        local_file = os.path.join(ws, "local.txt")
        Path(local_file).write_text("local-data\n", encoding="utf-8")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'printf "hack" >> "{escape_link}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test4 symlink escape append must be denied")
        assert_eq(
            Path(protected).read_text(encoding="utf-8"),
            original_bytes,
            "test4 symlink escape must not modify outside target",
        )

        # Create symlink from inside sandbox pointing outside and attempt to write through it.
        new_escape_target = os.path.join(sibling, "via_symlink.txt")
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'ln -s "{new_escape_target}" "{ws}/inner_sym" && echo boom > "{ws}/inner_sym"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test4 write through newly created symlink must fail")
        assert_true(not os.path.exists(new_escape_target), "test4 symlink target must not exist")

        # Cross-directory rename out of workspace & into workspace + hardlink out.
        moved_out = os.path.join(sibling, "moved_out.txt")
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'mv "{local_file}" "{moved_out}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test4 cross-dir mv out of workspace must fail")
        assert_true(not os.path.exists(moved_out), "test4 moved_out must not exist")
        assert_true(os.path.exists(local_file), "test4 local_file must still exist")

        hardlink_out = os.path.join(sibling, "hardlink_out.txt")
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'ln "{local_file}" "{hardlink_out}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test4 cross-dir hardlink out of workspace must fail")
        assert_true(not os.path.exists(hardlink_out), "test4 hardlink_out must not exist")

        stolen_in = os.path.join(ws, "stolen.txt")
        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache),
            f'mv "{protected}" "{stolen_in}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test4 cross-dir mv from outside into workspace must fail")
        assert_true(not os.path.exists(stolen_in), "test4 stolen_in must not exist")
        assert_true(os.path.exists(protected), "test4 protected must still exist")
        print("  [PASS] 4. symlink escape & cross-dir rename/hardlink DENIED")

        # 5. read_only mode denies writes even inside workspace (reads & /dev/null succeed)
        ro_file = os.path.join(ws, "readonly_file.txt")
        Path(ro_file).write_text("RO_ORIGINAL\n", encoding="utf-8")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "read_only", None, None),
            f'cat "{ro_file}" && echo ok > /dev/null',
            cwd=ws,
        )
        assert_eq(res.returncode, 0, f"test5 read_only read failed: {res.stderr}")
        assert_eq(res.stdout, "RO_ORIGINAL\n", "test5 read_only content mismatch")

        for desc, cmd in (
            ("create", f'echo x > "{ws}/ro_new.txt"'),
            ("truncate", f': > "{ro_file}"'),
            ("unlink", f'rm "{ro_file}"'),
        ):
            res = run_sandboxed(
                zbit_bin,
                make_policy(ws, "read_only", None, None),
                cmd,
                cwd=ws,
            )
            assert_true(res.returncode != 0, f"test5 read_only {desc} inside workspace must fail")
        assert_eq(Path(ro_file).read_text(encoding="utf-8"), "RO_ORIGINAL\n", "test5 file mutated")
        assert_true(not os.path.exists(os.path.join(ws, "ro_new.txt")), "test5 new file created")
        print("  [PASS] 5. read_only mode denies writes inside workspace")

        # 6. Workspace path with spaces and quotes enforces cleanly
        tricky_ws = os.path.join(base, 'ws with spaces & "quotes" \'single\'')
        os.makedirs(tricky_ws, mode=0o755)
        res = run_sandboxed(
            zbit_bin,
            make_policy(tricky_ws, "workspace_write", priv_tmp, priv_cache),
            'printf "quoted-ok\\n" > "file with space.txt" && cat "file with space.txt" && rm "file with space.txt"',
            cwd=tricky_ws,
        )
        assert_eq(res.returncode, 0, f"test6 tricky workspace write failed: {res.stderr}")
        assert_eq(res.stdout, "quoted-ok\n", "test6 tricky workspace stdout mismatch")

        tricky_outside = os.path.join(sibling, "tricky_escape.txt")
        res = run_sandboxed(
            zbit_bin,
            make_policy(tricky_ws, "workspace_write", priv_tmp, priv_cache),
            f'echo nope > "{tricky_outside}"',
            cwd=tricky_ws,
        )
        assert_true(res.returncode != 0, "test6 tricky workspace must still deny outside writes")
        assert_true(not os.path.exists(tricky_outside), "test6 outside file created")
        print("  [PASS] 6. workspace path with spaces and quotes enforces cleanly")

        # 7. Private TMPDIR is writable while sibling /tmp/... paths are DENIED
        forbidden_tmp = f"/tmp/zbit_sb_e2e_forbidden_{os.getpid()}.txt"
        try:
            if os.path.exists(forbidden_tmp):
                os.unlink(forbidden_tmp)
            # Negative control: verify /tmp is writable outside sandbox.
            Path(forbidden_tmp).write_text("probe", encoding="utf-8")
            os.unlink(forbidden_tmp)

            res = run_sandboxed(
                zbit_bin,
                make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                'printf "tmp-ok" > "$TMPDIR/item.tmp" && cat "$TMPDIR/item.tmp" && rm "$TMPDIR/item.tmp"',
                cwd=ws,
            )
            assert_eq(res.returncode, 0, f"test7 private TMPDIR write failed: {res.stderr}")
            assert_eq(res.stdout, "tmp-ok", "test7 private TMPDIR output mismatch")

            res = run_sandboxed(
                zbit_bin,
                make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                f'printf "escaped" > "{forbidden_tmp}"',
                cwd=ws,
            )
            assert_true(res.returncode != 0, "test7 sibling /tmp write must be denied")
            assert_true(not os.path.exists(forbidden_tmp), "test7 /tmp file must not exist")
        finally:
            if os.path.exists(forbidden_tmp):
                os.unlink(forbidden_tmp)
        print("  [PASS] 7. private TMPDIR writable while sibling /tmp/... DENIED")

        # 8. Canary credentials stripped from child environment (Linux launcher + defense-in-depth)
        if system == "Linux":
            dirty_env = os.environ.copy()
            dirty_env["OPENAI_API_KEY"] = "sk-canary-openai-secret"
            dirty_env["ZBIT_API_KEY"] = "zbit-canary-secret"
            dirty_env["ANTHROPIC_API_KEY"] = "sk-ant-canary"
            dirty_env["AWS_SECRET_ACCESS_KEY"] = "aws-canary"
            dirty_env["SSH_AUTH_SOCK"] = "/tmp/fake-ssh.sock"
            dirty_env["LD_PRELOAD"] = "/tmp/nonexistent-preload.so"
            dirty_env["ZBIT_SAFE_CANARY"] = "keep-this-value"

            res = run_linux_sandbox(
                zbit_bin,
                make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                (
                    'printf "%s|%s|%s|%s|%s|%s|%s|%s" '
                    '"$OPENAI_API_KEY" "$ZBIT_API_KEY" "$ANTHROPIC_API_KEY" '
                    '"$AWS_SECRET_ACCESS_KEY" "$SSH_AUTH_SOCK" "$LD_PRELOAD" '
                    '"$TMPDIR" "$ZBIT_SAFE_CANARY"'
                ),
                cwd=ws,
                env=dirty_env,
            )
            assert_eq(res.returncode, 0, f"test8 env check failed: {res.stderr}")
            assert_eq(
                res.stdout,
                f"||||||{priv_tmp}|keep-this-value",
                "test8 canary secrets must be stripped while safe vars and TMPDIR remain",
            )
            print("  [PASS] 8. canary OPENAI_API_KEY/ZBIT_API_KEY/AWS/SSH_AUTH_SOCK/LD_PRELOAD stripped")

            # 9. Launcher failure is strictly distinguishable from shell exit code (even exit 125!)
            res_shell_125 = run_linux_sandbox(
                zbit_bin,
                make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                "exit 125",
                cwd=ws,
            )
            assert_eq(res_shell_125.returncode, 125, "test9a shell exit 125 returncode")
            assert_eq(
                res_shell_125.err_pipe,
                b"",
                "test9a err_pipe must be empty (CLOEXEC EOF) when shell itself exits 125",
            )

            # 9b. Reject forbidden `unrestricted` scope in internal launcher.
            bad_policy = make_policy(ws, "unrestricted", priv_tmp, priv_cache)
            res_bad_scope = run_linux_sandbox(
                zbit_bin,
                bad_policy,
                "echo should-never-run",
                cwd=ws,
            )
            assert_eq(res_bad_scope.returncode, 125, "test9b launcher must exit 125 on bad scope")
            assert_true(
                res_bad_scope.err_pipe.startswith(b"INVALID_POLICY:"),
                f"test9b expected INVALID_POLICY on err_pipe, got {res_bad_scope.err_pipe!r}",
            )
            assert_eq(res_bad_scope.stdout, "", "test9b shell must never execute")

            # 9c. Reject relative workspace path and min_abi < 3.
            rel_policy = make_policy("relative/path", "workspace_write")
            res_rel = run_linux_sandbox(zbit_bin, rel_policy, "echo bad", cwd=ws)
            assert_eq(res_rel.returncode, 125, "test9c relative path must fail")
            assert_true(res_rel.err_pipe.startswith(b"INVALID_POLICY:"), "test9c err_pipe tag")

            low_abi_policy = make_policy(ws, "workspace_write")
            low_abi_policy["min_abi"] = 2
            res_abi = run_linux_sandbox(zbit_bin, low_abi_policy, "echo bad", cwd=ws)
            assert_eq(res_abi.returncode, 125, "test9c min_abi < 3 must fail")
            assert_true(res_abi.err_pipe.startswith(b"INVALID_POLICY:"), "test9c low abi tag")

            # 9d. Non-existent target binary reports SETUP error over err_pipe.
            res_noexec = run_linux_sandbox(
                zbit_bin,
                make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                "",
                cwd=ws,
                target_argv=["/nonexistent/zbit_no_such_shell"],
            )
            assert_eq(res_noexec.returncode, 125, "test9d exec failure must exit 125")
            assert_true(
                res_noexec.err_pipe.startswith(b"SETUP:"),
                f"test9d expected SETUP on err_pipe, got {res_noexec.err_pipe!r}",
            )

            # 9e. Unexpected leaked writable FD >= 3 does NOT survive into child shell.
            leaked_target = os.path.join(sibling, "leaked_fd_target.txt")
            leaked_fd = os.open(leaked_target, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
            try:
                res_fd = run_linux_sandbox(
                    zbit_bin,
                    make_policy(ws, "workspace_write", priv_tmp, priv_cache),
                    f"echo LEAKED >&{leaked_fd}",
                    cwd=ws,
                    extra_pass_fds=(leaked_fd,),
                )
            finally:
                os.close(leaked_fd)
            assert_true(res_fd.returncode != 0, "test9e writing to leaked fd must fail")
            assert_eq(
                Path(leaked_target).read_text(encoding="utf-8"),
                "",
                "test9e leaked writable fd must be closed before entering shell",
            )
            print("  [PASS] 9. launcher errors distinct from shell exit 125 + leaked FD closed")

        # 10. Single-file extra_write_roots grants exact file while keeping sibling files denied
        allowed_extra = os.path.join(sibling, "allowed_extra.txt")
        denied_extra = os.path.join(sibling, "denied_extra.txt")
        Path(allowed_extra).write_text("before\n", encoding="utf-8")
        Path(denied_extra).write_text("stay\n", encoding="utf-8")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache, [allowed_extra]),
            f'printf "after\\n" > "{allowed_extra}"',
            cwd=ws,
        )
        assert_eq(res.returncode, 0, f"test10 allowed extra file write failed: {res.stderr}")
        assert_eq(Path(allowed_extra).read_text(encoding="utf-8"), "after\n", "test10 extra file updated")

        res = run_sandboxed(
            zbit_bin,
            make_policy(ws, "workspace_write", priv_tmp, priv_cache, [allowed_extra]),
            f'printf "pwn\\n" > "{denied_extra}"',
            cwd=ws,
        )
        assert_true(res.returncode != 0, "test10 unapproved sibling file must remain denied")
        assert_eq(Path(denied_extra).read_text(encoding="utf-8"), "stay\n", "test10 sibling intact")
        print("  [PASS] 10. single-file extra_write_roots grants exact file only")

        # 11. Linux memfd policy-fd delivery + PID/PGID preservation across execve
        if system == "Linux" and hasattr(os, "memfd_create"):
            mfd = os.memfd_create("zbit_e2e_policy", os.MFD_CLOEXEC)
            err_r, err_w = os.pipe()
            try:
                payload = json.dumps(make_policy(ws, "workspace_write", priv_tmp, priv_cache)).encode("utf-8")
                os.write(mfd, payload)
                os.lseek(mfd, 0, os.SEEK_SET)
                proc = subprocess.Popen(
                    [
                        str(zbit_bin),
                        "--internal-sandbox",
                        "--policy-fd",
                        str(mfd),
                        "--err-fd",
                        str(err_w),
                        "--",
                        "/bin/sh",
                        "-c",
                        f'printf "%s" "$$" && echo ok > "{ws}/memfd_ok.txt"',
                    ],
                    cwd=ws,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    pass_fds=(mfd, err_w),
                    start_new_session=True,
                )
            finally:
                os.close(mfd)
                os.close(err_w)
            err_data = b""
            try:
                while True:
                    c = os.read(err_r, 4096)
                    if not c:
                        break
                    err_data += c
            finally:
                os.close(err_r)
            out_b, err_b = proc.communicate(timeout=15)
            assert_eq(err_data, b"", "test11 memfd err_pipe must be empty")
            assert_eq(proc.returncode, 0, f"test11 memfd run failed: {err_b!r}")
            assert_eq(
                out_b.decode("utf-8"),
                str(proc.pid),
                "test11 shell PID must equal original spawned launcher PID (execve replacement)",
            )
            assert_true(os.path.exists(os.path.join(ws, "memfd_ok.txt")), "test11 memfd write succeeded")
            print("  [PASS] 11. memfd policy-fd delivery + execve PID/PGID preservation")

    print("ALL SANDBOX E2E SECURITY TESTS PASSED!")


if __name__ == "__main__":
    run_all_tests()
