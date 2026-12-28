#!/usr/bin/env python3
"""Persistent zero-spawn Unix-socket client for safari-ctld.

Speaks the exact binary framing protocol of src/ctl-client.c over a single
keep-alive AF_UNIX socket, eliminating ~2.3 ms CLI fork+exec overhead per call.
Zero external dependencies (Python stdlib only).
"""

from __future__ import annotations

import errno
import fcntl
import hashlib
import json
import os
import select
import shutil
import socket
import stat
import struct
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

MAX_FRAME_BYTES = 32 * 1024 * 1024
REPLY_OK = 0
REPLY_STALE = 1

_SPAWNED_PIDS_LOCK = threading.Lock()
_SPAWNED_DAEMON_PIDS: set[int] = set()


def _reap_spawned_pids() -> None:
    with _SPAWNED_PIDS_LOCK:
        for pid in list(_SPAWNED_DAEMON_PIDS):
            try:
                wpid, _status = os.waitpid(pid, os.WNOHANG)
                if wpid == pid:
                    _SPAWNED_DAEMON_PIDS.discard(pid)
            except ChildProcessError:
                _SPAWNED_DAEMON_PIDS.discard(pid)
            except OSError:
                pass


def _exit_code_from_wait_status(status: int) -> int:
    if hasattr(os, "waitstatus_to_exitcode"):
        return os.waitstatus_to_exitcode(status)
    if os.WIFEXITED(status):
        return os.WEXITSTATUS(status)
    if os.WIFSIGNALED(status):
        return -os.WTERMSIG(status)
    return status

_READONLY_CMDS = frozenset({
    "tabs", "list", "read", "text", "read-all", "snapshot", "snapshot-all",
    "wait-download", "doctor", "--help", "-h", "help", "--version", "-v", "version",
})
_LONG_TIMEOUT_CMDS = frozenset({
    "wait", "wait-download", "fetch", "batch", "parallel", "screenshot",
})


@dataclass
class CtlReply:
    returncode: int
    stdout: str
    stderr: str

    def json(self) -> Any:
        if self.returncode != 0:
            raise SafariCtlError(self.stderr.strip() or self.stdout.strip() or f"exit {self.returncode}", self.returncode)
        return json.loads(self.stdout)


class SafariCtlError(RuntimeError):
    def __init__(self, message: str, returncode: int = 1):
        super().__init__(message)
        self.returncode = returncode


class _PreSendError(OSError):
    """Raised ONLY before any request bytes were written to a live socket."""

    def __init__(self, message: str, *, already_started: bool = False):
        super().__init__(message)
        self.already_started = already_started


def _pack_str(s: str) -> bytes:
    b = s.encode("utf-8")
    return struct.pack("!I", len(b)) + b


def _recv_exact(sock: socket.socket, n: int) -> bytes:
    if n == 0:
        return b""
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        r = sock.recv_into(view[got:], n - got)
        if r == 0:
            raise EOFError("safari-ctld closed socket")
        got += r
    return bytes(buf)


def _is_daemon_status_or_stop(args: tuple[str, ...]) -> bool:
    if len(args) >= 1 and args[0] == "daemon":
        return len(args) == 1 or args[1] in ("status", "stop")
    return False


def _command_timeout_sec(args: tuple[str, ...], default_timeout: float | None) -> float:
    explicit_flag: float | None = None
    i = 1
    while i + 1 < len(args):
        if args[i] == "--":
            break
        if args[i] == "--timeout":
            try:
                req = float(args[i + 1])
                if 0.0 < req <= 3600.0:
                    explicit_flag = max(explicit_flag or 0.0, req + 30.0)
            except ValueError:
                pass
            i += 2
            continue
        i += 1
    if default_timeout is not None:
        return max(default_timeout, explicit_flag) if explicit_flag is not None else default_timeout
    if not args:
        return 30.0
    base = 180.0 if args[0] in _LONG_TIMEOUT_CMDS else 60.0
    return max(base, explicit_flag) if explicit_flag is not None else base


def _is_readonly(args: tuple[str, ...]) -> bool:
    if not args:
        return True
    if "--diff" in args:
        return False
    cmd = args[0]
    if cmd in _READONLY_CMDS:
        return True
    if cmd == "net":
        pos: list[str] = []
        has_win = False
        has_tab = False
        clear_after = False
        after_dd = False
        i = 1
        while i < len(args):
            a = args[i]
            if not after_dd and a == "--":
                after_dd = True
                i += 1
                continue
            if not after_dd and a in ("--max", "--filter", "--window", "--tab"):
                if a == "--window":
                    has_win = True
                elif a == "--tab":
                    has_tab = True
                i += 2
                continue
            if not after_dd and a == "--clear":
                clear_after = True
                i += 1
                continue
            if not after_dd and a == "--capture-bodies":
                i += 1
                continue
            if not after_dd and a.startswith("-"):
                return False
            pos.append(a)
            i += 1
        if clear_after:
            return False
        action = pos[0] if ((has_win or has_tab) and len(pos) >= 1) else (pos[1] if len(pos) >= 2 else "")
        return action == "read"
    return False


class SafariCtlClient:
    """Keep-alive Unix-socket client for safari-ctld."""

    def __init__(
        self,
        sock_dir: str | Path | None = None,
        cli_bin: str | Path | None = None,
        daemon_bin: str | Path | None = None,
        runtime_path: str | Path | None = None,
        timeout: float | None = None,
    ):
        env_dir = os.environ.get("SAFARI_CTL_SOCK_DIR")
        if sock_dir is not None:
            self.sock_dir = Path(sock_dir)
        elif env_dir:
            self.sock_dir = Path(env_dir)
        else:
            self.sock_dir = Path(f"/tmp/safari-ctl-{os.getuid()}")
        self.sock_path = self.sock_dir / "bridge.sock"
        self.cli_bin = str(cli_bin or shutil.which("safari-ctl") or Path.home() / ".local/bin/safari-ctl")
        env_share = os.environ.get("MAC_USE_SHARE_DIR")
        module_dir = Path(__file__).resolve().parent
        if env_share:
            share_dir = Path(env_share)
        elif (module_dir / "safari-ctld").exists():
            share_dir = module_dir
        else:
            share_dir = Path.home() / ".local/share/mac-use"
        self.daemon_bin = Path(daemon_bin) if daemon_bin else (share_dir / "safari-ctld")
        self.runtime_path = Path(runtime_path) if runtime_path else Path(
            os.environ.get("SAFARI_CTL_RUNTIME") or (share_dir / "safari-runtime.js")
        )
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._version_stamp: str | None = None
        self.connect_count = 0

    def __enter__(self) -> SafariCtlClient:
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        _reap_spawned_pids()

    def _compute_version_stamp(self) -> str:
        if self._version_stamp is not None:
            return self._version_stamp
        try:
            dpath = self.daemon_bin.resolve()
            st = dpath.stat()
            rhash = "0000000000000000"
            if self.runtime_path.is_file():
                rhash = hashlib.sha256(self.runtime_path.read_bytes()).hexdigest()[:16]
            self._version_stamp = f"v3-{st.st_mtime_ns // 1_000_000_000}:{st.st_size}-h{rhash}-{dpath}"
        except OSError:
            self._version_stamp = ""
        return self._version_stamp

    def _verify_socket_dir(self, *, require_sock: bool = False) -> None:
        uid = os.getuid()
        try:
            st_dir = os.lstat(self.sock_dir)
        except FileNotFoundError:
            if require_sock:
                raise
            return
        if not stat.S_ISDIR(st_dir.st_mode):
            raise SafariCtlError(f"Refusing non-directory socket dir: {self.sock_dir}", 2)
        if st_dir.st_uid != uid:
            raise SafariCtlError(f"Refusing socket dir owned by uid {st_dir.st_uid}: {self.sock_dir}", 2)
        if (st_dir.st_mode & 0o077) != 0:
            raise SafariCtlError(f"Refusing overly permissive socket dir mode {oct(st_dir.st_mode & 0o777)}: {self.sock_dir}", 2)
        if require_sock:
            st_sock = os.lstat(self.sock_path)
            if not stat.S_ISSOCK(st_sock.st_mode):
                raise SafariCtlError(f"Refusing non-socket path: {self.sock_path}", 2)
            if st_sock.st_uid != uid:
                raise SafariCtlError(f"Refusing socket owned by uid {st_sock.st_uid}: {self.sock_path}", 2)

    @staticmethod
    def _verify_peer_uid(sock: socket.socket) -> None:
        if sys.platform != "darwin":
            return
        # macOS SOL_LOCAL (0) / LOCAL_PEERCRED (0x001) returns struct xucred (76 bytes): cr_version (u32), cr_uid (u32), ...
        raw = sock.getsockopt(0, 0x001, 76)
        if len(raw) < 8:
            raise SafariCtlError("Short LOCAL_PEERCRED reply", 2)
        cr_version, cr_uid = struct.unpack_from("=II", raw, 0)
        if cr_version != 0 or cr_uid != os.getuid():
            raise SafariCtlError(f"Refusing safari-ctld peer uid {cr_uid} (ver {cr_version})", 2)

    def _is_daemon_lock_held(self) -> bool:
        lock_path = self.sock_dir / "daemon.lock"
        try:
            fd = os.open(str(lock_path), os.O_RDWR | getattr(os, "O_NOFOLLOW", 0))
        except OSError:
            return False
        held = False
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError as exc:
            if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                held = True
        finally:
            os.close(fd)
        return held

    def _probe_socket_ready(self) -> bool:
        try:
            self._verify_socket_dir(require_sock=True)
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                probe.settimeout(1.0)
                probe.connect(str(self.sock_path))
                self._verify_peer_uid(probe)
                return True
        except OSError:
            return False

    def _start_daemon(self) -> None:
        _reap_spawned_pids()
        self._verify_socket_dir(require_sock=False)
        env = os.environ.copy()
        env["SAFARI_CTL_SOCK_DIR"] = str(self.sock_dir)
        if self.runtime_path.is_file():
            env["SAFARI_CTL_RUNTIME"] = str(self.runtime_path)
        spawned_pid: int | None = None
        reaped_in_loop = False
        if self.daemon_bin.is_file():
            argv = [str(self.daemon_bin), "--daemon"]
            for spawn_try in range(3):
                file_actions: list[Any] = [
                    (os.POSIX_SPAWN_OPEN, 0, os.devnull, os.O_RDONLY, 0),
                    (os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0),
                    (os.POSIX_SPAWN_OPEN, 2, os.devnull, os.O_WRONLY, 0),
                ]
                # Close any open inheritable file descriptors > 2 so the long-lived daemon never holds caller pipes open (C19/G22).
                try:
                    for fd_name in os.listdir("/dev/fd"):
                        try:
                            fd_num = int(fd_name)
                        except ValueError:
                            continue
                        if fd_num > 2:
                            try:
                                if os.get_inheritable(fd_num):
                                    file_actions.append((os.POSIX_SPAWN_CLOSE, fd_num))
                            except OSError:
                                pass
                except OSError:
                    pass
                try:
                    try:
                        spawned_pid = os.posix_spawn(str(self.daemon_bin), argv, env, file_actions=file_actions, setsid=True)
                    except (TypeError, NotImplementedError):
                        spawned_pid = os.posix_spawn(str(self.daemon_bin), argv, env, file_actions=file_actions, setpgroup=0)
                    break
                except OSError as exc:
                    # Retry up to 3x if another thread closed an inheritable fd between /dev/fd scan and posix_spawn (N-R4-3).
                    if exc.errno == errno.EBADF and len(file_actions) > 3 and spawn_try < 2:
                        continue
                    raise _PreSendError(f"Failed to spawn safari-ctld ({self.daemon_bin}): {exc}", already_started=True) from exc
        else:
            subprocess.run(
                [self.cli_bin, "--version"],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=10,
                check=False,
            )
        # Wait 3.0s normally, or up to 13.5s while a stopping daemon holds daemon.lock draining an OS action,
        # plus 1.0s handoff grace after lock release so the replacement daemon has time to acquire it and bind.
        # Register spawned_pid in _SPAWNED_DAEMON_PIDS only on exit from this method (N-R3-6) so another thread
        # calling _reap_spawned_pids() cannot steal its exit status while we are polling startup.
        start = time.monotonic()
        max_deadline = start + 13.5
        saw_lock = False
        free_since: float | None = None
        try:
            while time.monotonic() < max_deadline:
                if self._probe_socket_ready():
                    return
                if spawned_pid is not None:
                    try:
                        wpid, status = os.waitpid(spawned_pid, os.WNOHANG)
                    except ChildProcessError:
                        wpid, status = spawned_pid, 0
                    if wpid == spawned_pid:
                        reaped_in_loop = True
                        if self._probe_socket_ready():
                            return
                        rc = _exit_code_from_wait_status(status)
                        raise _PreSendError(
                            f"safari-ctld exited with code {rc} before listening on {self.sock_path}",
                            already_started=True,
                        )
                elapsed = time.monotonic() - start
                if elapsed >= 2.8:
                    if self._is_daemon_lock_held():
                        saw_lock = True
                        free_since = None
                    elif elapsed >= 3.0:
                        if not saw_lock:
                            break
                        if free_since is None:
                            free_since = time.monotonic()
                        elif time.monotonic() - free_since >= 1.0:
                            break
                time.sleep(0.005)
            waited = time.monotonic() - start
            raise _PreSendError(
                f"safari-ctld did not start listening on {self.sock_path} within {waited:.1f}s",
                already_started=True,
            )
        finally:
            if spawned_pid is not None and not reaped_in_loop:
                with _SPAWNED_PIDS_LOCK:
                    _SPAWNED_DAEMON_PIDS.add(spawned_pid)
            _reap_spawned_pids()

    def _wait_daemon_down(self, max_wait: float = 15.0) -> bool:
        lock_path = self.sock_dir / "daemon.lock"
        deadline = time.monotonic() + max_wait
        while time.monotonic() < deadline:
            _reap_spawned_pids()
            sock_up = False
            try:
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
                    probe.settimeout(0.5)
                    probe.connect(str(self.sock_path))
                    sock_up = True
            except OSError:
                sock_up = False
            if sock_up:
                time.sleep(0.005)
                continue
            try:
                fd = os.open(str(lock_path), os.O_RDWR | getattr(os, "O_NOFOLLOW", 0))
            except FileNotFoundError:
                _reap_spawned_pids()
                return True
            except OSError:
                time.sleep(0.005)
                continue
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
                _reap_spawned_pids()
                return True
            except OSError as exc:
                if exc.errno not in (errno.EWOULDBLOCK, errno.EAGAIN):
                    time.sleep(0.005)
            finally:
                os.close(fd)
            time.sleep(0.005)
        _reap_spawned_pids()
        return False

    def _send_daemon_stop_best_effort(self, cwd: str) -> None:
        try:
            self._verify_socket_dir(require_sock=True)
            parts = [_pack_str(""), _pack_str(cwd), _pack_str(""), struct.pack("!I", 2), _pack_str("daemon"), _pack_str("stop")]
            body = b"".join(parts)
            frame = struct.pack("!I", len(body)) + body
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.settimeout(5.0)
                s.connect(str(self.sock_path))
                self._verify_peer_uid(s)
                s.sendall(frame)
                _recv_exact(s, 16)
        except (OSError, EOFError, SafariCtlError):
            pass

    def _restart_daemon(self, cwd: str) -> None:
        self.close()
        self._version_stamp = None
        self._send_daemon_stop_best_effort(cwd)
        if not self._wait_daemon_down():
            raise SafariCtlError("Timed out waiting for previous daemon to drain and release lock", 2)
        try:
            self._start_daemon()
        except _PreSendError as exc:
            raise SafariCtlError(str(exc), 2) from exc

    def _ensure_connected(self, *, auto_start: bool = True) -> socket.socket:
        if self._sock is not None:
            # Pre-send check: if an idle keep-alive socket is already readable, daemon closed it (EOF/FIN).
            # Use select.poll() instead of select.select() so fileno >= 1024 (FD_SETSIZE) never raises ValueError.
            try:
                poller = select.poll()
                poller.register(self._sock.fileno(), select.POLLIN | select.POLLHUP | select.POLLERR)
                if poller.poll(0):
                    self.close()
            except OSError:
                self.close()
        if self._sock is not None:
            return self._sock
        last_err: OSError | None = None
        max_attempts = 2 if auto_start else 1
        for attempt in range(max_attempts):
            try:
                self._verify_socket_dir(require_sock=False)
            except OSError as exc:
                raise _PreSendError(f"Socket dir check failed: {exc}") from exc
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(self.timeout if self.timeout is not None else 60.0)
            try:
                self._verify_socket_dir(require_sock=True)
                s.connect(str(self.sock_path))
                self._verify_peer_uid(s)
                self._sock = s
                self.connect_count += 1
                return s
            except OSError as exc:
                s.close()
                last_err = exc
                if attempt == 0 and auto_start:
                    try:
                        self._start_daemon()
                    except _PreSendError:
                        raise
                    except OSError as start_exc:
                        last_err = start_exc
            except SafariCtlError:
                s.close()
                raise
        raise _PreSendError(f"Cannot connect to safari-ctld at {self.sock_path}: {last_err}")

    def _exchange(self, args: tuple[str, ...], stdin_data: str, cwd: str, *, auto_start: bool = True) -> tuple[int, int, str, str]:
        stamp = self._compute_version_stamp()
        parts = [_pack_str(stamp), _pack_str(cwd), _pack_str(stdin_data), struct.pack("!I", len(args))]
        parts.extend(_pack_str(str(a)) for a in args)
        body = b"".join(parts)
        if len(body) > MAX_FRAME_BYTES:
            raise SafariCtlError("Request exceeds 32 MiB frame limit", 1)
        frame = struct.pack("!I", len(body)) + body

        sock = self._ensure_connected(auto_start=auto_start)
        eff_timeout = _command_timeout_sec(args, self.timeout)
        try:
            sock.settimeout(eff_timeout)
        except OSError as exc:
            self.close()
            raise _PreSendError(f"Failed to configure socket timeout: {exc}") from exc
        sock.sendall(frame)
        hdr = _recv_exact(sock, 16)
        status, exit_code, out_len, err_len = struct.unpack("!IiII", hdr)
        if out_len > MAX_FRAME_BYTES or err_len > MAX_FRAME_BYTES:
            self.close()
            raise SafariCtlError("Reply exceeds 32 MiB frame limit", 2)
        out_b = _recv_exact(sock, out_len)
        err_b = _recv_exact(sock, err_len)
        return status, exit_code, out_b.decode("utf-8", errors="replace"), err_b.decode("utf-8", errors="replace")

    def call(self, *args: str, stdin_data: str = "", cwd: str | None = None) -> CtlReply:
        cwd_str = cwd if cwd is not None else os.getcwd()
        if len(args) >= 1 and args[0] == "daemon":
            if len(args) > 2:
                return CtlReply(1, "", '{"ok":false,"error":"Unknown flag or extra argument for daemon"}\n')
            if len(args) == 2 and args[1] == "restart":
                self._restart_daemon(cwd_str)
                reply = self.call("daemon", "status", cwd=cwd_str)
                try:
                    st_obj = reply.json()
                except Exception as exc:
                    raise SafariCtlError(f"Daemon restart did not produce running status: {exc}", 2) from exc
                if not isinstance(st_obj, dict) or not st_obj.get("running"):
                    raise SafariCtlError(f"Daemon failed to restart on {self.sock_path}", 2)
                return reply
        auto_start = not _is_daemon_status_or_stop(args)
        readonly = _is_readonly(args)
        for attempt in range(2):
            try:
                status, rc, out, err = self._exchange(args, stdin_data, cwd_str, auto_start=auto_start)
            except _PreSendError as exc:
                self.close()
                if not auto_start:
                    if len(args) >= 2 and args[1] == "stop":
                        return CtlReply(0, json.dumps({"ok": True, "stopped": False}) + "\n", "")
                    return CtlReply(0, json.dumps({"ok": True, "running": False, "socket": str(self.sock_path)}) + "\n", "")
                if attempt == 0 and not exc.already_started:
                    continue
                raise SafariCtlError(str(exc), 2) from exc
            except (EOFError, BrokenPipeError, ConnectionResetError, OSError) as exc:
                self.close()
                # H1: NEVER replay a mutating command after bytes may have been written to daemon!
                # On read-only drop, retry via _exchange -> _ensure_connected (which starts daemon & wraps _PreSendError as SafariCtlError).
                if attempt == 0 and readonly:
                    continue
                raise SafariCtlError(
                    "Daemon connection lost after request was sent; refusing to replay non-idempotent command"
                    if not readonly else f"Socket I/O failed: {exc}",
                    2,
                ) from exc

            if status == REPLY_STALE:
                self.close()
                self._version_stamp = None
                if attempt == 0:
                    self._restart_daemon(cwd_str)
                    continue
                raise SafariCtlError("Daemon remained stale after restart", 2)

            if args and args[0] == "daemon" and len(args) >= 2 and args[1] in ("stop", "restart"):
                self.close()
            return CtlReply(rc, out, err)
        raise SafariCtlError("Unreachable retry exhaustion", 2)

    def call_json(self, *args: str, stdin_data: str = "", cwd: str | None = None) -> Any:
        return self.call(*args, stdin_data=stdin_data, cwd=cwd).json()

    # Ergonomic helpers
    def daemon_status(self) -> dict[str, Any]:
        return self.call_json("daemon", "status")

    def tabs(self, needle: str = "", *, urls: bool = False, tsv: bool = False) -> Any:
        a = ["tabs"]
        if needle:
            a.append(needle)
        if urls:
            a.append("--urls")
        if tsv:
            a.append("--tsv")
            r = self.call(*a)
            if r.returncode != 0:
                raise SafariCtlError(r.stderr.strip() or r.stdout.strip() or f"exit {r.returncode}", r.returncode)
            return r.stdout
        return self.call_json(*a)

    def read(self, target: str = "active", *, max_chars: int = 12000, links: bool = False, forms: bool = False, buttons: bool = False) -> dict[str, Any]:
        a = ["read", target, "--max", str(max_chars)]
        if links:
            a.append("--links")
        if forms:
            a.append("--forms")
        if buttons:
            a.append("--buttons")
        return self.call_json(*a)

    def read_all(self, needle: str = "", *, max_chars: int = 4000) -> dict[str, Any]:
        a = ["read-all"]
        if needle:
            a.append(needle)
        a.extend(["--max", str(max_chars)])
        return self.call_json(*a)

    def snapshot(self, target: str = "active", *, interactive: bool = False, max_chars: int | None = None, max_refs: int | None = None) -> dict[str, Any]:
        a = ["snapshot", target]
        if interactive:
            a.append("--interactive-only")
        if max_chars is not None:
            a.extend(["--max-text", str(max_chars)])
        if max_refs is not None:
            a.extend(["--max-refs", str(max_refs)])
        return self.call_json(*a)

    def click(self, target: str, query: str, *, css: bool = False, text: bool = False, allow_submit: bool = False, wait_expr: str | None = None, timeout: float | None = None, snapshot: bool = False) -> dict[str, Any]:
        a = ["click", target, query]
        if snapshot:
            a.append("--snapshot")
        if css:
            a.append("--css")
        if text:
            a.append("--text")
        if allow_submit:
            a.append("--allow-submit")
        if wait_expr:
            a.extend(["--wait-expr", wait_expr])
        if timeout is not None:
            a.extend(["--timeout", str(timeout)])
        return self.call_json(*a)

    def batch(self, target: str, ops: list[dict[str, Any]], *, allow_submit: bool = False, timeout: float | None = None) -> dict[str, Any]:
        a = ["batch", target, "-"]
        if allow_submit:
            a.append("--allow-submit")
        if timeout is not None:
            a.extend(["--timeout", str(timeout)])
        return self.call_json(*a, stdin_data=json.dumps(ops))

    def eval(self, target: str, js: str, *, timeout: float | None = None) -> str:
        a = ["eval", target, "-"]
        if timeout is not None:
            a.extend(["--timeout", str(timeout)])
        r = self.call(*a, stdin_data=js)
        if r.returncode != 0:
            raise SafariCtlError(r.stderr.strip() or f"eval failed ({r.returncode})", r.returncode)
        return r.stdout

    def navigate(self, target: str, url: str, *, wait: bool = False, wait_expr: str | None = None, timeout: float | None = None) -> dict[str, Any]:
        a = ["navigate", target, url]
        if wait:
            a.append("--wait")
        if wait_expr:
            a.extend(["--wait-expr", wait_expr])
        if timeout is not None:
            a.extend(["--timeout", str(timeout)])
        return self.call_json(*a)
