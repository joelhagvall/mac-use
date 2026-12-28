#!/usr/bin/env python3
"""Persistent zero-spawn Unix-socket client for safari-ctld.

Speaks the exact binary framing protocol of src/ctl-client.c over a single
keep-alive AF_UNIX socket, eliminating ~2.3 ms CLI fork+exec overhead per call.
Zero external dependencies (Python stdlib only).
"""

from __future__ import annotations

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
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

MAX_FRAME_BYTES = 32 * 1024 * 1024
REPLY_OK = 0
REPLY_STALE = 1

_READONLY_CMDS = frozenset({
    "tabs", "list", "read", "text", "read-all", "snapshot", "wait",
    "screenshot", "cookies", "wait-download", "daemon", "--help", "-h",
    "help", "--version", "-v", "version",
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


def _is_readonly(args: tuple[str, ...]) -> bool:
    if not args:
        return True
    if "--diff" in args:
        return False
    cmd = args[0]
    if cmd in _READONLY_CMDS:
        if cmd == "daemon" and len(args) >= 2 and args[1] != "status":
            return False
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
        timeout: float = 30.0,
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

    def _compute_version_stamp(self) -> str:
        if self._version_stamp is not None:
            return self._version_stamp
        try:
            dpath = self.daemon_bin.resolve()
            st = dpath.stat()
            rhash = "0000000000000000"
            if self.runtime_path.is_file():
                rhash = hashlib.sha256(self.runtime_path.read_bytes()).hexdigest()[:16]
            self._version_stamp = f"v3-{int(st.st_mtime)}:{st.st_size}-h{rhash}-{dpath}"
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

    def _start_daemon(self) -> None:
        self._verify_socket_dir(require_sock=False)
        env = os.environ.copy()
        env["SAFARI_CTL_SOCK_DIR"] = str(self.sock_dir)
        if self.runtime_path.is_file():
            env["SAFARI_CTL_RUNTIME"] = str(self.runtime_path)
        if self.daemon_bin.is_file():
            subprocess.Popen(
                [str(self.daemon_bin), "--daemon"],
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
                close_fds=True,
            )
        else:
            subprocess.run(
                [self.cli_bin, "--version"],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=10,
                check=False,
            )
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            if self.sock_path.exists():
                self._verify_socket_dir(require_sock=True)
                probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                try:
                    probe.connect(str(self.sock_path))
                    self._verify_peer_uid(probe)
                    probe.close()
                    return
                except OSError:
                    probe.close()
            time.sleep(0.005)

    def _ensure_connected(self) -> socket.socket:
        if self._sock is not None:
            # Pre-send check: if an idle keep-alive socket is already readable, daemon closed it (EOF/FIN).
            # Drop it cleanly BEFORE writing any bytes so mutating commands never suffer post-send I/O ambiguity!
            try:
                rlist, _, xlist = select.select([self._sock], [], [self._sock], 0.0)
                if rlist or xlist:
                    self.close()
            except OSError:
                self.close()
        if self._sock is not None:
            return self._sock
        last_err: OSError | None = None
        for attempt in range(2):
            self._verify_socket_dir(require_sock=False)
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(self.timeout)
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
                if attempt == 0:
                    self._start_daemon()
            except SafariCtlError:
                s.close()
                raise
        raise SafariCtlError(f"Cannot connect to safari-ctld at {self.sock_path}: {last_err}", 2)

    def _exchange(self, args: tuple[str, ...], stdin_data: str, cwd: str) -> tuple[int, int, str, str]:
        stamp = self._compute_version_stamp()
        parts = [_pack_str(stamp), _pack_str(cwd), _pack_str(stdin_data), struct.pack("!I", len(args))]
        parts.extend(_pack_str(str(a)) for a in args)
        body = b"".join(parts)
        if len(body) > MAX_FRAME_BYTES:
            raise SafariCtlError("Request exceeds 32 MiB frame limit", 1)
        frame = struct.pack("!I", len(body)) + body

        sock = self._ensure_connected()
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
        readonly = _is_readonly(args)
        for attempt in range(2):
            try:
                status, rc, out, err = self._exchange(args, stdin_data, cwd_str)
            except (EOFError, BrokenPipeError, ConnectionResetError, OSError) as exc:
                self.close()
                # H1: NEVER replay a mutating command after bytes may have been written to daemon!
                if attempt == 0 and readonly:
                    if not self.sock_path.exists():
                        self._start_daemon()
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
                    env = os.environ.copy()
                    env["SAFARI_CTL_SOCK_DIR"] = str(self.sock_dir)
                    subprocess.run(
                        [self.cli_bin, "daemon", "restart"],
                        env=env,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        timeout=10,
                        check=False,
                    )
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
            return self.call(*a).stdout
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
