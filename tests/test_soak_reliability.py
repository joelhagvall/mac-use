#!/usr/bin/env python3
"""Long-running autonomous reliability & soak test for mac-use.

Drives sustained operations across Chrome CDP pipe (DOM, UI drift --heal,
unexpected modal dismiss, canvas screenshot + Vision OCR + click-xy),
isolated mac-ax-ctld, and isolated safari-ctld (zero live Safari mutation).

Asserts:
  - 100% operation success rate across all sustained cycles
  - Bounded daemon/pipe RSS delta (no memory leak)
  - Bounded open FD count (no socket/file descriptor leak)
  - Bounded daemon cache sizes (states, tabCache, runtimeLoadedTabs)
  - Clean automatic daemon recovery after mid-soak SIGKILL injection

Usage:
  python3 tests/test_soak_reliability.py                  # ~1s default (60 cycles)
  python3 tests/test_soak_reliability.py --cycles 2000    # extended endurance run
  python3 tests/test_soak_reliability.py --duration 3600  # 1-hour continuous soak
"""

from __future__ import annotations

import argparse
import http.server
import json
import math
import os
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
sys.path.insert(0, str(REPO / "tests"))
from _bench_common import CHROME_APP, PipeSession, free_port, wait_cdp_ready  # noqa: E402


SOAK_HTML = b"""<!doctype html>
<html><head><title>Soak Autonomous App</title><style>
  body { font-family: -apple-system, sans-serif; margin: 16px; }
  .cookie-banner { position: fixed; bottom: 0; left: 0; right: 0; height: 80px; background: #222; color: #fff; padding: 12px; z-index: 500; }
  canvas { border: 1px solid #333; display: block; margin-top: 12px; }
</style></head><body>
  <h1>Soak Workspace</h1>
  <div id="wrap"><button id="act-btn" type="button" onclick="window._act=(window._act||0)+1;document.getElementById('cnt').textContent='act:'+window._act">Run Cycle</button></div>
  <span id="cnt">act:0</span>
  <div id="banner-host"></div>
  <canvas id="board" width="320" height="100"></canvas>
  <span id="canvas-state">canvas:0</span>
  <script>
    const cv = document.getElementById('board');
    const ctx = cv.getContext('2d');
    function paintCanvas() {
      ctx.fillStyle = '#ffffff';
      ctx.fillRect(0, 0, cv.width, cv.height);
      ctx.fillStyle = '#111111';
      ctx.fillRect(20, 20, 120, 56);
      ctx.fillStyle = '#ffffff';
      ctx.font = 'bold 20px -apple-system, sans-serif';
      ctx.fillText('APPLY', 44, 55);
    }
    paintCanvas();
    window._canvasHits = 0;
    cv.addEventListener('click', (e) => {
      const r = cv.getBoundingClientRect();
      const x = e.clientX - r.left, y = e.clientY - r.top;
      if (x >= 20 && x <= 140 && y >= 20 && y <= 76) {
        window._canvasHits++;
        document.getElementById('canvas-state').textContent = 'canvas:' + window._canvasHits;
      }
    });
    window.churnButton = () => {
      const w = document.getElementById('wrap');
      const old = w.querySelector('button');
      if (old) old.remove();
      const nb = document.createElement('button');
      nb.type = 'button';
      nb.textContent = 'Run Cycle';
      nb.onclick = () => { window._act = (window._act || 0) + 1; document.getElementById('cnt').textContent = 'act:' + window._act; };
      w.appendChild(nb);
    };
    window.spawnBanner = () => {
      const h = document.getElementById('banner-host');
      h.innerHTML = '<div id="ck" class="cookie-banner" role="dialog" aria-modal="false"><span>Cookies notice</span> <button type="button" onclick="this.closest(\\'.cookie-banner\\').remove()">Dismiss</button></div>';
    };
  </script>
</body></html>
"""


def rss_kb(pid: int) -> int:
    rss = int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True))
    assert rss > 0, f"Missing RSS for pid {pid}"
    return rss


def start_soak_server() -> tuple[http.server.ThreadingHTTPServer, int]:
    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(SOAK_HTML)))
            self.end_headers()
            self.wfile.write(SOAK_HTML)

        def log_message(self, fmt: str, *args: Any) -> None:
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, port


def run_cmd(cmd: list[str], env: dict[str, str], timeout: float = 35.0) -> dict[str, Any]:
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)
    if p.returncode != 0:
        raise RuntimeError(f"Command failed rc={p.returncode}: {cmd}\nstdout={p.stdout}\nstderr={p.stderr}")
    return json.loads(p.stdout)


def main() -> int:
    ap = argparse.ArgumentParser(description="Long-running autonomous reliability soak test")
    ap.add_argument("--cycles", type=int, default=60, help="Soak cycles including warmup and crash recovery (min 14, default 60)")
    ap.add_argument("--duration", type=float, default=0.0, help="Optional target duration in seconds (overrides --cycles when > 0)")
    ap.add_argument("--max-rss-growth-kb", type=int, default=32768, help="Max allowed steady-state RSS growth in KB (default 32 MB)")
    ap.add_argument("--max-fd-growth", type=int, default=4, help="Max allowed open FD growth (default 4)")
    ap.add_argument("--checkpoint-interval", type=float, default=300.0, help="Write periodic JSON checkpoint every N seconds during long runs (default 300, 0 disables)")
    ap.add_argument("--out", type=str, default="", help="Optional JSON output path (also updated on checkpoints)")
    args = ap.parse_args()
    if not __debug__:
        ap.error("Run with assertions enabled")
    if not math.isfinite(args.duration) or args.duration < 0:
        ap.error("--duration must be finite and nonnegative")
    if not args.duration and args.cycles < 14:
        ap.error("--cycles must reach 14 to exercise warmup, daemon recovery and a post-crash cycle")
    if not math.isfinite(args.checkpoint_interval) or args.checkpoint_interval < 0:
        ap.error("--checkpoint-interval must be finite and nonnegative")
    kill_cycle = max(12, args.cycles // 2) if not args.duration else 15

    chrome_bin = str(BUILD / "chrome-ctl")
    ax_bin = str(BUILD / "mac-ax-ctl")
    safari_bin = str(BUILD / "safari-ctl")
    for b in (chrome_bin, ax_bin, safari_bin):
        if not os.path.exists(b):
            print(f"Missing binary {b}; run ./build.sh first", file=sys.stderr)
            return 2

    srv, hport = start_soak_server()
    cport = free_port()
    with tempfile.TemporaryDirectory(prefix="macuse-soak-") as td:
        sock_ax = os.path.join(td, "ax-sock")
        sock_saf = os.path.join(td, "saf-sock")
        prof = os.path.join(td, "chrome-prof")
        os.makedirs(sock_ax, exist_ok=True)
        os.makedirs(sock_saf, exist_ok=True)
        env = dict(os.environ)
        env["MAC_AX_CTL_SOCK_DIR"] = sock_ax
        env["SAFARI_CTL_SOCK_DIR"] = sock_saf
        env["MAC_USE_SHARE_DIR"] = str(BUILD)
        env["SAFARI_CTL_RUNTIME"] = str(REPO / "src" / "safari-runtime.js")

        ch = subprocess.Popen(
            [
                CHROME_APP,
                f"--remote-debugging-port={cport}",
                f"--user-data-dir={prof}",
                "--headless=new",
                "--disable-gpu",
                "--no-first-run",
                "--no-default-browser-check",
                "about:blank",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        pipe = None
        t_start = time.monotonic()
        last_checkpoint = t_start
        baseline_captured = False
        base_metrics: dict[str, int] = {}
        checkpoints: list[dict[str, Any]] = []
        ops_ok = 0
        heals_ok = 0
        dismisses_ok = 0
        ocr_clicks_ok = 0
        sigkills_recovered = 0
        cold_ocr_ms = []
        max_warm_ocr_ms = 0
        cycle = 0

        def write_checkpoint(status: str = "running", error_msg: str | None = None) -> None:
            if not args.out:
                return
            snap_m: dict[str, Any] = {
                "elapsed_sec": round(time.monotonic() - t_start, 1),
                "cycles": cycle,
                "ops_ok": ops_ok,
                "pipe_rss_kb": rss_kb(pipe.proc.pid) if pipe is not None else 0,
            }
            try:
                ax_cur = run_cmd([ax_bin, "daemon", "status"], env)
                saf_cur = run_cmd([safari_bin, "daemon", "status"], env)
                snap_m.update({
                    "ax_rss_kb": int(ax_cur["rssKb"]),
                    "ax_fds": int(ax_cur["openFds"]),
                    "saf_rss_kb": int(saf_cur["rssKb"]),
                    "saf_fds": int(saf_cur["openFds"]),
                    "saf_tab_cache": int(saf_cur.get("tabCacheSize", 0)),
                    "saf_rt_loaded": int(saf_cur.get("runtimeLoadedTabsSize", 0)),
                    "ax_states": int(ax_cur.get("states", 0)),
                })
            except Exception:
                pass
            checkpoints.append(snap_m)
            if len(checkpoints) > 200:
                del checkpoints[:-200]
            payload: dict[str, Any] = {
                "ok": False if status == "failed" else None,
                "status": status,
                "cycles": cycle,
                "ops_ok": ops_ok,
                "heals_ok": heals_ok,
                "dismisses_ok": dismisses_ok,
                "ocr_clicks_ok": ocr_clicks_ok,
                "cold_ocr_ms": cold_ocr_ms,
                "max_warm_ocr_ms": max_warm_ocr_ms,
                "sigkills_recovered": sigkills_recovered,
                "wall_sec": round(time.monotonic() - t_start, 2),
                "baseline": base_metrics,
                "latest": snap_m,
                "checkpoints": checkpoints,
            }
            if error_msg is not None:
                payload["error"] = error_msg
            p_out = Path(args.out)
            p_out.parent.mkdir(parents=True, exist_ok=True)
            tmp_out = p_out.with_suffix(p_out.suffix + ".tmp")
            tmp_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
            os.replace(tmp_out, p_out)

        try:
            wait_cdp_ready(cport, timeout_s=12.0)
            pipe = PipeSession(chrome_bin, cport)

            r_open = pipe.call(["open", f"http://127.0.0.1:{hport}/soak", "--wait"])
            assert r_open["exit"] == 0, r_open

            # Warm up both isolated daemons (daemon status is side-effect-free by design)
            assert run_cmd([ax_bin, "doctor"], env).get("ok") is True
            saf_tabs = run_cmd([safari_bin, "tabs"], env)
            assert isinstance(saf_tabs, list)
            saf_live_needle = ""
            for t in saf_tabs:
                u = str(t.get("url", "")) if isinstance(t, dict) else ""
                if u.startswith("http://") or u.startswith("https://"):
                    host = u.split("://", 1)[1].split("/", 1)[0]
                    if host:
                        saf_live_needle = host
                        break
            ax_st0 = run_cmd([ax_bin, "daemon", "status"], env)
            saf_st0 = run_cmd([safari_bin, "daemon", "status"], env)
            assert ax_st0.get("ok") and ax_st0.get("running"), ax_st0
            assert saf_st0.get("ok") and saf_st0.get("running"), saf_st0
            assert "rssKb" in ax_st0 and "openFds" in ax_st0, ax_st0
            assert "rssKb" in saf_st0 and "openFds" in saf_st0, saf_st0

            canvas_png = os.path.join(td, "canvas.png")

            def read_canvas(*, cold: bool):
                nonlocal max_warm_ocr_ms
                # The first Vision request in each daemon can load models.
                # Match test_all's cold deadline and keep the warm deadline strict.
                started = time.monotonic()
                result = run_cmd([ax_bin, "ocr", "--image", canvas_png, "--query", "APPLY"],
                                 env, timeout=60 if cold else 35)
                ms = round(1000 * (time.monotonic() - started), 1)
                if cold:
                    cold_ocr_ms.append(ms)
                else:
                    max_warm_ocr_ms = max(max_warm_ocr_ms, ms)
                assert result.get("ok") and result["count"] == 1, result
                return result["matches"][0]

            t_start = time.monotonic()
            last_checkpoint = t_start

            while True:
                if args.duration > 0:
                    if time.monotonic() - t_start >= args.duration and cycle >= kill_cycle + 2:
                        break
                elif cycle >= args.cycles:
                    break

                # 1. Snapshot + DOM drift + --heal self-recovery
                r_snap = pipe.call(["snapshot", "/soak", "--interactive", "--compact"])
                assert r_snap["exit"] == 0, r_snap
                m_ref = None
                for ln in r_snap["stdout"].splitlines():
                    if "Run Cycle" in ln and ln.startswith("@e"):
                        m_ref = ln.split()[0]
                        break
                assert m_ref, r_snap["stdout"]
                assert pipe.call(["eval", "/soak", "window.churnButton(); 'churned'"])["exit"] == 0
                r_heal = pipe.call(["click", "/soak", m_ref, "--heal"])
                assert r_heal["exit"] == 0, r_heal
                heal_obj = json.loads(r_heal["stdout"])
                assert heal_obj.get("ok") and heal_obj.get("healed") is True, heal_obj
                heals_ok += 1
                ops_ok += 3

                # 2. Unexpected banner injection + obstacles + dismiss
                assert pipe.call(["eval", "/soak", "window.spawnBanner(); 'banner'"])["exit"] == 0
                r_obs = pipe.call(["obstacles", "/soak"])
                assert r_obs["exit"] == 0 and json.loads(r_obs["stdout"])["count"] >= 1, r_obs
                r_dis = pipe.call(["dismiss", "/soak"])
                assert r_dis["exit"] == 0 and json.loads(r_dis["stdout"]).get("dismissed") is True, r_dis
                dismisses_ok += 1
                ops_ok += 3

                # 3. Every 5th cycle: keep isolated safari-ctld active & exercise gTabCache + gRuntimeLoadedTabs strictly read-only (G14/G29).
                # Using `read --links` injects the runtime into gRuntimeLoadedTabs without touching window.__sctlRefs on live tabs.
                if cycle % 5 == 0:
                    assert isinstance(run_cmd([safari_bin, "tabs"], env), list)
                    ops_ok += 1
                    if saf_live_needle:
                        r_sr = run_cmd([safari_bin, "read", saf_live_needle, "--links", "--max", "200"], env, timeout=15.0)
                        assert r_sr.get("ok") is True, r_sr
                        ops_ok += 1

                # 4. Every 10th cycle: canvas screenshot + Vision OCR + click-xy
                if cycle % 10 == 0:
                    r_sc = pipe.call(["screenshot", "/soak", canvas_png, "--selector", "#board"])
                    assert r_sc["exit"] == 0 and os.path.getsize(canvas_png) > 200, r_sc
                    hit = read_canvas(cold=cycle == 0)
                    r_xy = pipe.call(["click-xy", "/soak", str(hit["cx"]), str(hit["cy"]), "--selector", "#board"])
                    assert r_xy["exit"] == 0 and json.loads(r_xy["stdout"]).get("ok") is True, r_xy
                    ocr_clicks_ok += 1
                    ops_ok += 3

                # 5. Mid-soak SIGKILL injection against BOTH isolated daemons (test watchdog recovery)
                # Verify pre-crash lifetime growth first, then reset daemon baselines for the post-crash PID lifetime (G14).
                if cycle == kill_cycle:
                    ax_pre = run_cmd([ax_bin, "daemon", "status"], env)
                    saf_pre = run_cmd([safari_bin, "daemon", "status"], env)
                    if baseline_captured:
                        assert int(ax_pre["rssKb"]) - base_metrics["ax_rss_kb"] <= args.max_rss_growth_kb
                        assert int(saf_pre["rssKb"]) - base_metrics["saf_rss_kb"] <= args.max_rss_growth_kb
                        assert int(ax_pre["openFds"]) - base_metrics["ax_fds"] <= args.max_fd_growth
                        assert int(saf_pre["openFds"]) - base_metrics["saf_fds"] <= args.max_fd_growth
                    for before, current in ((ax_st0, ax_pre), (saf_st0, saf_pre)):
                        assert current["running"] and current["pid"] == before["pid"] and int(current["pid"]) > 1
                    os.kill(int(ax_pre["pid"]), signal.SIGKILL)
                    os.kill(int(saf_pre["pid"]), signal.SIGKILL)
                    # Trigger automatic crash-recovery via normal read-only commands
                    assert run_cmd([ax_bin, "doctor"], env).get("ok") is True
                    assert isinstance(run_cmd([safari_bin, "tabs"], env), list)
                    ax_post = run_cmd([ax_bin, "daemon", "status"], env)
                    saf_post = run_cmd([safari_bin, "daemon", "status"], env)
                    assert ax_post["pid"] != ax_pre["pid"] and ax_post.get("running"), (ax_pre, ax_post)
                    assert saf_post["pid"] != saf_pre["pid"] and saf_post.get("running"), (saf_pre, saf_post)
                    # Warm one Vision OCR call on the restarted mac-ax-ctld and one read --links on safari-ctld before post-crash baseline (G14)
                    r_sc_w = pipe.call(["screenshot", "/soak", canvas_png, "--selector", "#board"])
                    assert r_sc_w["exit"] == 0, r_sc_w
                    read_canvas(cold=True)
                    if saf_live_needle:
                        r_sr_w = run_cmd([safari_bin, "read", saf_live_needle, "--links", "--max", "200"], env, timeout=15.0)
                        assert r_sr_w.get("ok") is True, r_sr_w
                    ax_post_warm = run_cmd([ax_bin, "daemon", "status"], env)
                    saf_post_warm = run_cmd([safari_bin, "daemon", "status"], env)
                    if baseline_captured:
                        base_metrics["ax_rss_kb"] = int(ax_post_warm["rssKb"])
                        base_metrics["ax_fds"] = int(ax_post_warm["openFds"])
                        base_metrics["saf_rss_kb"] = int(saf_post_warm["rssKb"])
                        base_metrics["saf_fds"] = int(saf_post_warm["openFds"])
                    sigkills_recovered += 2
                    ops_ok += 3

                # Capture steady-state baseline after warmup (cycle 8)
                if not baseline_captured and cycle == 8:
                    ax_b = run_cmd([ax_bin, "daemon", "status"], env)
                    saf_b = run_cmd([safari_bin, "daemon", "status"], env)
                    base_metrics = {
                        "pipe_rss_kb": rss_kb(pipe.proc.pid),
                        "ax_rss_kb": int(ax_b["rssKb"]),
                        "ax_fds": int(ax_b["openFds"]),
                        "saf_rss_kb": int(saf_b["rssKb"]),
                        "saf_fds": int(saf_b["openFds"]),
                    }
                    baseline_captured = True

                cycle += 1

                if args.out and args.checkpoint_interval > 0 and (time.monotonic() - last_checkpoint) >= args.checkpoint_interval:
                    write_checkpoint("running")
                    last_checkpoint = time.monotonic()

            # Verify final DOM & canvas state matched exact cycle counts
            assert cycle == heals_ok == dismisses_ok and cycle > 0
            assert ocr_clicks_ok == (cycle + 9) // 10
            assert baseline_captured and sigkills_recovered == 2 and len(cold_ocr_ms) == 2
            if not args.duration:
                assert cycle == args.cycles
            r_cnt = pipe.call(["eval", "/soak", "document.getElementById('cnt').textContent"])
            r_cv = pipe.call(["eval", "/soak", "document.getElementById('canvas-state').textContent"])
            assert r_cnt["stdout"].strip() == f"act:{heals_ok}", (r_cnt, heals_ok)
            assert r_cv["stdout"].strip() == f"canvas:{ocr_clicks_ok}", (r_cv, ocr_clicks_ok)

            ax_end = run_cmd([ax_bin, "daemon", "status"], env)
            saf_end = run_cmd([safari_bin, "daemon", "status"], env)
            end_metrics = {
                "pipe_rss_kb": rss_kb(pipe.proc.pid),
                "ax_rss_kb": int(ax_end["rssKb"]),
                "ax_fds": int(ax_end["openFds"]),
                "saf_rss_kb": int(saf_end["rssKb"]),
                "saf_fds": int(saf_end["openFds"]),
                "saf_tab_cache": int(saf_end.get("tabCacheSize", 0)),
                "saf_rt_loaded": int(saf_end.get("runtimeLoadedTabsSize", 0)),
                "ax_states": int(ax_end.get("states", 0)),
            }

            if baseline_captured:
                pipe_rss_delta = end_metrics["pipe_rss_kb"] - base_metrics["pipe_rss_kb"]
                ax_rss_delta = end_metrics["ax_rss_kb"] - base_metrics["ax_rss_kb"]
                saf_rss_delta = end_metrics["saf_rss_kb"] - base_metrics["saf_rss_kb"]
                ax_fd_delta = end_metrics["ax_fds"] - base_metrics["ax_fds"]
                saf_fd_delta = end_metrics["saf_fds"] - base_metrics["saf_fds"]
                assert pipe_rss_delta <= args.max_rss_growth_kb, f"pipe RSS grew {pipe_rss_delta} KB"
                assert ax_rss_delta <= args.max_rss_growth_kb, f"ax RSS grew {ax_rss_delta} KB"
                assert saf_rss_delta <= args.max_rss_growth_kb, f"safari RSS grew {saf_rss_delta} KB"
                assert ax_fd_delta <= args.max_fd_growth, f"ax FDs grew {ax_fd_delta}"
                assert saf_fd_delta <= args.max_fd_growth, f"safari FDs grew {saf_fd_delta}"
            assert end_metrics["saf_tab_cache"] <= 256, end_metrics
            assert end_metrics["saf_rt_loaded"] <= 256, end_metrics
            if saf_live_needle:
                assert end_metrics["saf_tab_cache"] >= 1, f"Expected Safari gTabCache to be exercised for {saf_live_needle}: {end_metrics}"
                assert end_metrics["saf_rt_loaded"] >= 1, f"Expected Safari gRuntimeLoadedTabs to be exercised for {saf_live_needle}: {end_metrics}"
            assert end_metrics["ax_states"] <= 64, end_metrics

            wall_s = round(time.monotonic() - t_start, 2)
            summary = {
                "ok": True,
                "status": "completed",
                "cycles": cycle,
                "ops_ok": ops_ok,
                "heals_ok": heals_ok,
                "dismisses_ok": dismisses_ok,
                "ocr_clicks_ok": ocr_clicks_ok,
                "cold_ocr_ms": cold_ocr_ms,
                "max_warm_ocr_ms": max_warm_ocr_ms,
                "sigkills_recovered": sigkills_recovered,
                "wall_sec": wall_s,
                "baseline": base_metrics,
                "end": end_metrics,
                "checkpoints": checkpoints,
            }
            if args.out:
                p_out = Path(args.out)
                p_out.parent.mkdir(parents=True, exist_ok=True)
                tmp_out = p_out.with_suffix(p_out.suffix + ".tmp")
                tmp_out.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
                os.replace(tmp_out, p_out)
            print(json.dumps(summary, indent=2))
            return 0
        except Exception as exc:
            try:
                if args.out:
                    write_checkpoint("failed", f"{type(exc).__name__}: {exc}")
            except Exception:
                pass
            raise
        finally:
            if pipe is not None:
                try:
                    pipe.close()
                except Exception:
                    pass
            for b in (ax_bin, safari_bin):
                subprocess.run([b, "daemon", "stop"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            ch.terminate()
            try:
                ch.wait(timeout=5)
            except subprocess.TimeoutExpired:
                ch.kill()
                ch.wait()
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    raise SystemExit(main())
