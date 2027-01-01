"""Shared helpers for mac-use competitor & 10k real-world benchmarks."""

from __future__ import annotations

from fractions import Fraction
import http.server
import json
import math
import os
import random
import shutil
import socket
import subprocess
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
REACT_JSX = REPO / "tests" / "react_bench_app.jsx"
CHROME_APP = os.environ.get("CHROME_BIN") or "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

INSTALL_HINT = "./tests/setup_bench_env.sh"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def est_tokens(text: str) -> int:
    return math.ceil(len(text.encode("utf-8")) / 4)


def pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    rank = math.ceil(Fraction(str(p)) * len(s) / 100)
    idx = min(len(s) - 1, max(0, rank - 1))
    return s[idx]


def rss_kb(pid: int) -> int:
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        return int(out) if out else 0
    except Exception:
        return 0


def discover_bench_env(explicit: str, required_pkg: str = "playwright-core") -> Path:
    candidates: list[Path] = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    if os.environ.get("BENCH_ENV_DIR"):
        candidates.append(Path(os.environ["BENCH_ENV_DIR"]).expanduser())
    candidates.append(Path.home() / ".cache" / "mac-use-bench")
    for c in candidates:
        resolved = c.resolve()
        if (resolved / "node_modules" / required_pkg).exists():
            return resolved
    raise SystemExit(
        f"ERROR: bench-env containing {required_pkg} not found. Pass --bench-env DIR after running:\n"
        f"  {INSTALL_HINT}"
    )


def find_chrome_ctl() -> str:
    chrome_bin = str(BUILD / "chrome-ctl")
    if not os.path.exists(chrome_bin):
        chrome_bin = shutil.which("chrome-ctl") or ""
    if not chrome_bin or not os.path.exists(chrome_bin):
        raise SystemExit("ERROR: build/chrome-ctl not found; run ./build.sh first")
    return chrome_bin


def portable_bench_path(path: str | Path, env_dir: Path | None = None) -> str:
    p = Path(path).resolve()
    try:
        return str(p.relative_to(REPO.resolve()))
    except ValueError:
        pass
    if env_dir is not None:
        try:
            return "$BENCH_ENV_DIR/" + str(p.relative_to(env_dir.resolve()))
        except ValueError:
            pass
    s = str(p)
    if "/Users/" in s:
        return p.name
    return s


def bundle_react_app(env_dir: Path, out_path: Path) -> bytes:
    env = dict(os.environ, NODE_PATH=str(env_dir / "node_modules"))
    bun = shutil.which("bun")
    esbuild = env_dir / "node_modules" / ".bin" / "esbuild"
    if bun:
        cmd = [
            bun, "build", str(REACT_JSX),
            "--outfile", str(out_path),
            "--target=browser", "--minify",
            "--define", 'process.env.NODE_ENV="production"',
        ]
    elif esbuild.exists():
        cmd = [
            str(esbuild), str(REACT_JSX),
            "--bundle", f"--outfile={out_path}",
            "--platform=browser", "--minify",
            '--define:process.env.NODE_ENV="production"',
        ]
    else:
        raise SystemExit(
            "ERROR: bun or esbuild (in bench-env) is required to bundle tests/react_bench_app.jsx.\n"
            f"Run: {INSTALL_HINT}"
        )
    subprocess.run(cmd, check=True, capture_output=True, text=True, env=env)
    return out_path.read_bytes()


def wait_cdp_ready(port: int, timeout_s: float = 20.0) -> None:
    dl = time.perf_counter() + timeout_s
    while time.perf_counter() < dl:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/json/version", timeout=0.5) as r:
                if r.status == 200:
                    return
        except Exception:
            time.sleep(0.05)
    raise RuntimeError(f"Chrome CDP on port {port} did not become ready")


class PipeSession:
    def __init__(self, chrome_bin: str, port: int):
        self.proc = subprocess.Popen(
            [chrome_bin, "--port", str(port), "pipe"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )

    def call(self, args: list[str], stdin_text: str | None = None) -> dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        payload = {"args": args, "stdin": stdin_text} if stdin_text is not None else args
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("chrome-ctl pipe exited unexpectedly")
        return json.loads(line)

    def pid(self) -> int:
        return self.proc.pid

    def close(self) -> None:
        # Reap a hung child too. Popen's context manager closes both output
        # streams even if stdin already broke or the caller keeps the session.
        with self.proc:
            try:
                self.proc.stdin.close()
            except BrokenPipeError:
                pass
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()


def start_react_server(
    bundle_bytes: bytes,
    title_prefix: str = "React 19 Order Console",
    api_delay_s: float = 0.04,
    jitter_orders: bool = False,
) -> tuple[http.server.ThreadingHTTPServer, int]:
    html_tpl = (
        f'<!doctype html><html><head><meta charset="utf-8"><title>{title_prefix}{{sfx}}</title></head>'
        '<body><div id="root"></div><script src="/app.js"></script></body></html>'
    )
    seq = {"order": 10000, "wiz": 5000}
    seq_lock = threading.Lock()
    rng = random.Random(42)

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            path, _, qs = self.path.partition("?")
            if path == "/app.js":
                self.send_response(200)
                self.send_header("Content-Type", "application/javascript; charset=utf-8")
                self.send_header("Content-Length", str(len(bundle_bytes)))
                self.send_header("Cache-Control", "public, max-age=3600")
                self.end_headers()
                self.wfile.write(bundle_bytes)
                return
            if path == "/api/search":
                q = ""
                for kv in qs.split("&"):
                    if kv.startswith("q="):
                        q = urllib.request.unquote(kv.split("=", 1)[1]).lower()
                time.sleep(min(0.02, api_delay_s * 0.5))
                rows = [
                    {
                        "id": i + 1,
                        "sku": f"SKU-{1001 + i}",
                        "name": f"Widget {i + 1}",
                        "category": ("compute", "storage", "network")[i % 3],
                        "status": "active" if i % 4 == 0 else "queued",
                        "price": 19 + i * 3,
                    }
                    for i in range(40)
                ]
                if q:
                    rows = [r for r in rows if q in r["name"].lower() or q in r["category"].lower() or q in r["sku"].lower()]
                body = json.dumps({"rows": rows}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if path == "/api/approve":
                time.sleep(min(0.015, api_delay_s * 0.5))
                body = json.dumps({"status": "approved"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if path == "/api/check-email":
                email = ""
                for kv in qs.split("&"):
                    if kv.startswith("email="):
                        email = urllib.request.unquote(kv.split("=", 1)[1]).lower()
                time.sleep(min(0.015, api_delay_s * 0.5))
                avail = "taken@" not in email
                body = json.dumps({"available": avail}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            sfx = f" {path}" if path.startswith("/tab/") or path.startswith("/slow") else ""
            body = html_tpl.format(sfx=sfx).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self) -> None:
            n = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(n) or b"{}")
            if self.path == "/api/wizard":
                with seq_lock:
                    seq["wiz"] += 1
                    code = f"WIZ-{seq['wiz']}"
                time.sleep(min(0.015, api_delay_s * 0.5))
                out = json.dumps({"code": code, "name": req.get("name", ""), "tier": req.get("tier", "")}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)
                return
            with seq_lock:
                seq["order"] += 1
                oid = f"ORD-{seq['order']}"
                d1 = rng.uniform(0.012, 0.028) if jitter_orders else api_delay_s * 0.65
                d2 = 0.012 if jitter_orders else api_delay_s * 0.35
            time.sleep(d1)
            out = json.dumps({
                "orderId": oid,
                "name": req.get("name", ""),
                "plan": req.get("plan", ""),
                "shipping": req.get("shipping", ""),
                "poNumber": req.get("poNumber", ""),
                "total": 249 if req.get("plan") == "enterprise" else 99,
            }).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            mid = min(22, len(out))
            self.wfile.write(out[:mid])
            self.wfile.flush()
            time.sleep(d2)
            self.wfile.write(out[mid:])
            self.wfile.flush()

        def log_message(self, *args: object) -> None:
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, srv.server_address[1]
