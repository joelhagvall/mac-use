#!/usr/bin/env python3
"""1,000-workflow end-to-end reliability benchmark for mac-use.

Measures p50 / p95 / p99 / max latency (ms), output tokens, success rate (%),
and long-lived pipe RSS memory stability across 1,000 real browser & native AX
workflows (no mocks, real loopback HTTP server, real headless Chrome, real
AppKit AX fixture, and strictly read-only live Safari tabs).

Exits 0 iff overall success rate >= --min-success (default 100.0%).
"""

from __future__ import annotations

import argparse
import http.server
import json
import math
import os
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from collections import defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
AX_FIXTURE_SRC = REPO / "tests" / "ax-fixture.swift"
AX_FIXTURE_BIN = BUILD / "ax-fixture"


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
    idx = min(len(s) - 1, max(0, int(math.ceil(p / 100.0 * len(s))) - 1))
    return s[idx]


def rss_kb(pid: int) -> int:
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], text=True).strip()
        return int(out) if out else 0
    except Exception:
        return 0


def ensure_ax_fixture() -> None:
    if not AX_FIXTURE_BIN.exists() or AX_FIXTURE_BIN.stat().st_mtime < AX_FIXTURE_SRC.stat().st_mtime:
        BUILD.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["swiftc", "-O", "-framework", "AppKit", str(AX_FIXTURE_SRC), "-o", str(AX_FIXTURE_BIN)],
            check=True,
        )


def start_app_server() -> tuple[http.server.ThreadingHTTPServer, int]:
    spa_form_html = b"""<!doctype html><html><head><title>SPA Form</title></head><body>
<h1>Order Form</h1><p id="status">ready</p>
<form>
  <label for="name">Name</label><input id="name" name="name">
  <label for="email">Email</label><input id="email" name="email" type="email">
  <label for="plan">Plan</label>
  <select id="plan" name="plan"><option value="free">Free</option><option value="pro">Pro</option><option value="ent">Enterprise</option></select>
  <button type="button" id="sw" role="switch" aria-checked="false">Alerts</button>
  <button type="button" id="apply-sync" onclick="document.getElementById('status').textContent='sync:'+document.getElementById('name').value+':'+document.getElementById('plan').value">Apply Sync</button>
  <button type="button" id="apply-async" onclick="setTimeout(()=>{document.getElementById('status').textContent='async:'+document.getElementById('name').value+':'+document.getElementById('plan').value},35)">Apply Async</button>
  <button type="button" id="unch" onclick="document.getElementById('status').textContent='unch-hit'">Unchanged</button>
</form></body></html>"""

    fetch_app_html = b"""<!doctype html><html><head><title>Fetch App</title></head><body>
<h1>API Loader</h1><div id="out">empty</div>
<button type="button" id="load-btn" onclick="fetch('/api/items?tag='+encodeURIComponent(window.__tag||'a')).then(r=>r.json()).then(d=>{document.getElementById('out').textContent='loaded:'+d.tag+':'+d.count})">Load Items</button>
</body></html>"""

    nav_start_html = b"""<!doctype html><html><head><title>Nav Start</title></head><body>
<h1>Start</h1><a id="go-slow" href="/nav-dest">Go Destination</a><a id="go-hash" href="#sec">Jump Hash</a><div id="sec">HashSection</div>
</body></html>"""

    nav_dest_html = b"""<!doctype html><html><head><title>Nav Dest</title></head><body>
<h1 id="arr">Arrived Destination</h1><div id="spa-slot">pending</div>
<script>window.addEventListener('load',()=>{setTimeout(()=>{document.getElementById('spa-slot').textContent='hydrated-ok'},30);});</script>
</body></html>"""

    rerender_html = b"""<!doctype html><html><head><title>Rerender App</title></head><body>
<div id="rr-wrap"><button id="rr-btn">ReplaceMe</button></div>
<div id="dup-wrap"><button class="del">Delete</button><button class="del">Delete</button><button class="del">Delete</button></div>
<button id="sw" role="switch" aria-checked="false">Switch</button>
<input id="sec-inp" name="sec" value="PlainBefore">
</body></html>"""

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            path, _, qs = self.path.partition("?")
            if path == "/api/items":
                tag = "a"
                for kv in qs.split("&"):
                    if kv.startswith("tag="):
                        tag = kv.split("=", 1)[1]
                time.sleep(0.03)
                body = json.dumps({"tag": tag, "count": 42}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if path == "/nav-dest":
                time.sleep(0.035)
                body = nav_dest_html
            elif path == "/nav-start":
                body = nav_start_html
            elif path == "/fetch-app":
                body = fetch_app_html
            elif path == "/rerender":
                body = rerender_html
            elif path.startswith("/ptab/"):
                k = path.split("/")[-1]
                body = (
                    f"<!doctype html><html><head><title>PTab {k}</title></head><body>"
                    f"<p id='st'>idle-{k}</p><input id='nm' name='nm'>"
                    f"<button id='go' onclick=\"document.getElementById('st').textContent='p{k}:'+document.getElementById('nm').value\">Go</button>"
                    f"</body></html>"
                ).encode("utf-8")
            else:
                body = spa_form_html
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args: object) -> None:
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, srv.server_address[1]


class PipeSession:
    def __init__(self, cmd: list[str], env: dict[str, str]):
        self.proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1, env=env,
        )
        assert self.proc.stdin is not None and self.proc.stdout is not None

    def call(self, args: list[str], stdin_text: str | None = None) -> dict[str, object]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        payload = {"args": args, "stdin": stdin_text} if stdin_text is not None else args
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            raise RuntimeError("pipe process exited unexpectedly")
        return json.loads(line)

    def pid(self) -> int:
        return self.proc.pid

    def close(self) -> None:
        if self.proc.stdin:
            self.proc.stdin.close()
        self.proc.wait(timeout=10)


def main() -> int:
    ap = argparse.ArgumentParser(description="1,000-workflow reliability benchmark for mac-use")
    ap.add_argument("--workflows", type=int, default=1000, help="Total end-to-end workflows to execute (default 1000)")
    ap.add_argument("--min-success", type=float, default=100.0, help="Minimum required success rate percentage (default 100.0)")
    ap.add_argument("--json-out", type=str, default="", help="Optional path to write JSON reliability report")
    args = ap.parse_args()

    chrome_app = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    if not os.path.exists(chrome_app):
        print("ERROR: Google Chrome is required for reliability benchmark", file=sys.stderr)
        return 2

    safari_bin = str(BUILD / "safari-ctl")
    ax_bin = str(BUILD / "mac-ax-ctl")
    chrome_bin = str(BUILD / "chrome-ctl")
    runtime_js = str(REPO / "src" / "safari-runtime.js")
    ensure_ax_fixture()

    # Category weights summing to 100% across realistic agent workloads
    plan_weights = [
        ("chrome_sync_form_diff", 24),       # pipe: fill + click + adaptive settle + diff + unchanged ref click
        ("chrome_async_timer_form", 12),     # pipe: 35ms async setTimeout form submit + adaptive settle + diff
        ("chrome_fetch_api_settle", 10),     # pipe: 30ms real fetch() + JSON render + adaptive settle
        ("chrome_nav_and_hash", 8),          # pipe: slow cross-page nav (35ms + 30ms SPA hydration) + hash jump
        ("chrome_rerender_diff_edge", 12),   # pipe: innerHTML replace + reorder + aria-checked + password redaction
        ("chrome_parallel_4tabs", 14),       # CLI/pipe: 4-tab concurrent fill+click+diff via chrome-ctl parallel
        ("mac_ax_fixture_pipe", 12),         # pipe: mac-ax-ctl inspect --diff + set + click + get on AppKit fixture
        ("safari_live_readonly", 8),         # pipe: read-only Safari tabs/read/snapshot --diff/parallel (0 mutations)
    ]

    counts: list[tuple[str, int]] = []
    if args.workflows < 1:
        print("ERROR: --workflows must be >= 1", file=sys.stderr)
        return 2
    raw_alloc = [args.workflows * (w / 100.0) for _, w in plan_weights]
    floors = [int(math.floor(x)) for x in raw_alloc]
    rem = args.workflows - sum(floors)
    order = sorted(range(len(plan_weights)), key=lambda idx: (raw_alloc[idx] - floors[idx], plan_weights[idx][1]), reverse=True)
    for idx in order[:rem]:
        floors[idx] += 1
    for (name, _), n in zip(plan_weights, floors):
        if n > 0:
            counts.append((name, n))

    srv, http_port = start_app_server()
    cdp_port = free_port()
    base_url = f"http://127.0.0.1:{http_port}"

    stats: dict[str, dict[str, object]] = {}
    all_latencies: list[float] = []
    all_tokens: list[int] = []
    failures: list[dict[str, object]] = []
    rss_samples: dict[str, dict[str, int]] = {}

    with tempfile.TemporaryDirectory(prefix="osa-rel-") as td:
        tmp = Path(td)
        env = os.environ.copy()
        env["SAFARI_CTL_SOCK_DIR"] = str(tmp / "safari-sock")
        env["MAC_AX_CTL_SOCK_DIR"] = str(tmp / "ax-sock")
        env["SAFARI_CTL_RUNTIME"] = runtime_js
        env["MAC_USE_SHARE_DIR"] = str(BUILD)

        chrome_proc = subprocess.Popen(
            [
                chrome_app, "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check",
                "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
                f"--remote-debugging-port={cdp_port}", f"--user-data-dir={tmp / 'chrome-prof'}",
                f"{base_url}/spa-form",
            ],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        journal = str(tmp / "ax-journal.json")
        ax_proc = subprocess.Popen([str(AX_FIXTURE_BIN), journal], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        cp: PipeSession | None = None
        ap_sess: PipeSession | None = None
        sp: PipeSession | None = None
        try:
            # Wait for Chrome CDP and AX fixture
            dl = time.monotonic() + 10.0
            while time.monotonic() < dl:
                r = subprocess.run([chrome_bin, "--port", str(cdp_port), "status"], capture_output=True, text=True, env=env)
                if r.returncode == 0 and '"tabCount": 1' in r.stdout:
                    break
                time.sleep(0.05)

            dl = time.monotonic() + 5.0
            while not os.path.exists(journal) and time.monotonic() < dl:
                time.sleep(0.03)
            ax_app = f"pid:{ax_proc.pid}"
            time.sleep(0.15)

            # Open a dedicated primary tab via parallel open so we have its exact 32-char CDP id
            r_main = subprocess.run(
                [chrome_bin, "--port", str(cdp_port), "parallel", "-"],
                input=json.dumps([{"op": "open", "url": f"{base_url}/spa-form", "fast": True, "wait": True}]),
                capture_output=True, text=True, env=env, check=True,
            )
            main_tab_id = json.loads(r_main.stdout)["results"][0]["id"]

            # Prepare 4 parallel Chrome tabs for chrome_parallel_4tabs
            open_spec = [{"op": "open", "url": f"{base_url}/ptab/{k}", "fast": True, "snapshot": True, "compact": True} for k in range(1, 5)]
            r_init = subprocess.run([chrome_bin, "--port", str(cdp_port), "parallel", "-"], input=json.dumps(open_spec), capture_output=True, text=True, env=env, check=True)
            init_obj = json.loads(r_init.stdout)
            assert init_obj["succeeded"] == 4
            ptab_ids = [r["id"] for r in init_obj["results"]]

            # Open long-lived pipe sessions
            cp = PipeSession([chrome_bin, "--port", str(cdp_port), "pipe"], env)
            ap_sess = PipeSession([ax_bin, "pipe"], env)
            sp = PipeSession([safari_bin, "pipe"], env)

            # Warm Safari tabs list for read-only Safari workflows (filter to verifiable http(s) URLs like test_all.py)
            r_stabs = sp.call(["tabs", "--urls"])
            safari_tabs = json.loads(r_stabs["stdout"]) if r_stabs["exit"] == 0 else []
            safari_targets = [
                f"{t['window']}:{t['tab']}"
                for t in safari_tabs
                if str(t.get("url", "")).startswith(("http://", "https://"))
            ][:4]

            # Check whether window-based AX fixture is readable (unlocked display)
            ax_probe = ap_sess.call(["inspect", ax_app, "--all-panes", "--compact"])
            ax_has_window = ax_probe["exit"] == 0 and "Subject" in ax_probe["stdout"]

            rss_samples["chrome_pipe"] = {"start_kb": rss_kb(cp.pid())}
            rss_samples["ax_pipe"] = {"start_kb": rss_kb(ap_sess.pid())}
            rss_samples["safari_pipe"] = {"start_kb": rss_kb(sp.pid())}

            t_bench0 = time.perf_counter()

            for cat, n_runs in counts:
                lat_list: list[float] = []
                tok_list: list[int] = []
                ok_cnt = 0
                fail_cnt = 0

                # Per-category one-time setup on main_tab_id (/spa-form, /fetch-app, etc.)
                if cat in ("chrome_sync_form_diff", "chrome_async_timer_form"):
                    r = cp.call(["navigate", main_tab_id, f"{base_url}/spa-form", "--wait"])
                    assert r["exit"] == 0, r
                    cp.call(["snapshot", main_tab_id, "--interactive", "--compact"])
                elif cat == "chrome_fetch_api_settle":
                    r = cp.call(["navigate", main_tab_id, f"{base_url}/fetch-app", "--wait", "--snapshot", "--compact"])
                    assert r["exit"] == 0, r
                elif cat == "chrome_rerender_diff_edge":
                    r = cp.call(["navigate", main_tab_id, f"{base_url}/rerender", "--wait", "--snapshot", "--compact"])
                    assert r["exit"] == 0, r

                for i in range(n_runs):
                    t0 = time.perf_counter()
                    tok = 0
                    try:
                        if cat == "chrome_sync_form_diff":
                            # Fill + sync click + adaptive settle + diff, then click unchanged ref from prior snapshot
                            plan_val = ("pro", "ent", "free")[i % 3]
                            r1 = cp.call([
                                "fill", main_tab_id, json.dumps({"name": f"U{i}", "email": f"u{i}@ex.se", "plan": plan_val}),
                                "--click", "#apply-sync", "--css", "--snapshot", "--compact", "--diff",
                            ])
                            assert r1["exit"] == 0 and "[unsettled]" not in r1["stdout"] and f"sync:U{i}:{plan_val}" in r1["stdout"], r1
                            tok += est_tokens(r1["stdout"])
                            if i % 10 == 0:
                                # Verify unchanged ref stays clickable after --diff
                                rs = cp.call(["snapshot", main_tab_id, "--interactive"])
                                unch_ref = next(x["ref"] for x in json.loads(rs["stdout"])["refs"] if x.get("id") == "unch")
                                rd = cp.call(["snapshot", main_tab_id, "--interactive", "--compact", "--diff"])
                                assert "unchanged" in rd["stdout"], rd
                                rc = cp.call(["click", main_tab_id, unch_ref])
                                assert rc["exit"] == 0 and json.loads(rc["stdout"]).get("ok") is True, rc
                                tok += est_tokens(rs["stdout"]) + est_tokens(rd["stdout"]) + est_tokens(rc["stdout"])

                        elif cat == "chrome_async_timer_form":
                            plan_val = ("pro", "free", "ent")[i % 3]
                            r1 = cp.call([
                                "fill", main_tab_id, json.dumps({"name": f"A{i}", "plan": plan_val}),
                                "--click", "#apply-async", "--css", "--snapshot", "--compact", "--diff",
                            ])
                            assert r1["exit"] == 0 and "[unsettled]" not in r1["stdout"] and f"async:A{i}:{plan_val}" in r1["stdout"], r1
                            tok += est_tokens(r1["stdout"])

                        elif cat == "chrome_fetch_api_settle":
                            r0 = cp.call(["eval", main_tab_id, f"(()=>{{window.__tag='t{i}';return 1;}})()"])
                            assert r0["exit"] == 0, r0
                            r1 = cp.call(["click", main_tab_id, "#load-btn", "--css", "--snapshot", "--compact", "--diff"])
                            assert r1["exit"] == 0 and "[unsettled]" not in r1["stdout"] and f"loaded:t{i}:42" in r1["stdout"], r1
                            tok += est_tokens(r0["stdout"]) + est_tokens(r1["stdout"])

                        elif cat == "chrome_nav_and_hash":
                            r0 = cp.call(["navigate", main_tab_id, f"{base_url}/nav-start", "--wait"])
                            assert r0["exit"] == 0, r0
                            r_hash = cp.call(["navigate", main_tab_id, f"{base_url}/nav-start#sec", "--wait"])
                            assert r_hash["exit"] == 0, r_hash
                            r_hchk = cp.call(["eval", main_tab_id, "location.hash"])
                            assert r_hchk["exit"] == 0 and r_hchk["stdout"].strip() == "#sec", r_hchk
                            r1 = cp.call(["click", main_tab_id, "#go-slow", "--css", "--snapshot", "--compact"])
                            assert r1["exit"] == 0 and "[unsettled]" not in r1["stdout"] and "Arrived Destination" in r1["stdout"] and "hydrated-ok" in r1["stdout"], r1
                            tok += est_tokens(r0["stdout"]) + est_tokens(r_hash["stdout"]) + est_tokens(r_hchk["stdout"]) + est_tokens(r1["stdout"])

                        elif cat == "chrome_rerender_diff_edge":
                            # Exercise innerHTML replacement + aria-checked toggle + reorder + password redaction
                            r_ev = cp.call(["eval", main_tab_id, (
                                f"(()=>{{document.getElementById('rr-wrap').innerHTML='<button id=\"rr-btn\">ReplaceMe</button>';"
                                f"const sw=document.getElementById('sw');sw.setAttribute('aria-checked','{'true' if i % 2 == 0 else 'mixed'}');"
                                f"const d=document.getElementById('dup-wrap');d.appendChild(d.firstElementChild);"
                                f"const inp=document.getElementById('sec-inp');inp.type='{'password' if i % 2 == 0 else 'text'}';return 1;}})()"
                            )])
                            assert r_ev["exit"] == 0, r_ev
                            r1 = cp.call(["snapshot", main_tab_id, "--interactive", "--compact", "--diff"])
                            assert r1["exit"] == 0 and "unchanged" not in r1["stdout"], r1
                            if i % 2 == 0:
                                assert "PlainBefore" not in r1["stdout"] and "[REDACTED]" in r1["stdout"], r1
                            tok += est_tokens(r_ev["stdout"]) + est_tokens(r1["stdout"])

                        elif cat == "chrome_parallel_4tabs":
                            spec = [
                                {"target": ptab_ids[k - 1], "op": "fill", "values": {"nm": f"R{i}T{k}"}, "click": "#go", "css": True, "snapshot": True, "compact": True, "diff": True}
                                for k in range(1, 5)
                            ]
                            r1 = cp.call(["parallel", "-"], stdin_text=json.dumps(spec))
                            assert r1["exit"] == 0, r1
                            obj = json.loads(r1["stdout"])
                            assert obj["ok"] is True and obj["succeeded"] == 4, obj
                            for k in range(4):
                                assert obj["results"][k].get("settled") is True, obj["results"][k]
                                assert f"p{k+1}:R{i}T{k+1}" in obj["results"][k]["snapshot"]["compact"], obj["results"][k]
                            tok += est_tokens(r1["stdout"])

                        elif cat == "mac_ax_fixture_pipe":
                            if not ax_has_window:
                                raise RuntimeError("AX fixture window unreadable (display locked or Accessibility permission missing); refusing to substitute doctor")
                            amt = str((i % 9) + 1)
                            r_s1 = ap_sess.call(["set", ax_app, "--id", "subject", f"Sub{i}", "--all-panes"])
                            r_s2 = ap_sess.call(["set", ax_app, "--id", "amount", amt, "--all-panes"])
                            r_s3 = ap_sess.call(["set", ax_app, "--id", "extra", "10", "--all-panes"])
                            assert r_s1["exit"] == 0 and r_s2["exit"] == 0 and r_s3["exit"] == 0, (r_s1, r_s2, r_s3)
                            r_c = ap_sess.call(["click", ax_app, "^Quote$", "--strict", "--no-activate", "--all-panes"])
                            assert r_c["exit"] == 0, r_c
                            r_d = ap_sess.call(["inspect", ax_app, "--all-panes", "--compact", "--diff"])
                            assert r_d["exit"] == 0 and f'val="Sub{i}"' in r_d["stdout"], r_d
                            r_g = ap_sess.call(["get", ax_app, "--id", "output", "--field", "AXValue", "--all-panes"])
                            assert r_g["exit"] == 0 and json.loads(r_g["stdout"]).get("value") == f"Sub{i} quote {int(amt)*10}", r_g
                            tok += est_tokens(r_s1["stdout"]) + est_tokens(r_s2["stdout"]) + est_tokens(r_s3["stdout"]) + est_tokens(r_c["stdout"]) + est_tokens(r_d["stdout"]) + est_tokens(r_g["stdout"])

                        elif cat == "safari_live_readonly":
                            if i % 4 == 0 and len(safari_targets) >= 2:
                                spec = [{"target": tgt, "op": "read", "max": 120} for tgt in safari_targets]
                                r1 = sp.call(["parallel", "-"], stdin_text=json.dumps(spec))
                                if r1["exit"] != 0 or json.loads(r1["stdout"]).get("ok") is not True:
                                    raise RuntimeError(f"safari_live_readonly parallel failed (exit={r1['exit']})")
                                tok += est_tokens(r1["stdout"])
                            else:
                                r1 = sp.call(["snapshot", "active", "--compact", "--diff"])
                                if r1["exit"] != 0 or not str(r1["stdout"]).startswith("# "):
                                    raise RuntimeError(f"safari_live_readonly snapshot failed (exit={r1['exit']})")
                                tok += est_tokens(r1["stdout"])

                        ms = (time.perf_counter() - t0) * 1000.0
                        lat_list.append(ms)
                        tok_list.append(tok)
                        all_latencies.append(ms)
                        all_tokens.append(tok)
                        ok_cnt += 1
                    except Exception as e:
                        ms = (time.perf_counter() - t0) * 1000.0
                        lat_list.append(ms)
                        all_latencies.append(ms)
                        fail_cnt += 1
                        if sum(1 for x in failures if x["category"] == cat) < 5:
                            failures.append({"category": cat, "run": i, "error": str(e)[:300]})

                stats[cat] = {
                    "runs": n_runs,
                    "ok": ok_cnt,
                    "fail": fail_cnt,
                    "success_rate_pct": round((ok_cnt / n_runs) * 100.0, 2) if n_runs else 0.0,
                    "p50_ms": round(statistics.median(lat_list), 2) if lat_list else 0.0,
                    "p95_ms": round(pct(lat_list, 95), 2),
                    "p99_ms": round(pct(lat_list, 99), 2),
                    "max_ms": round(max(lat_list), 2) if lat_list else 0.0,
                    "p50_tokens": int(statistics.median(tok_list)) if tok_list else 0,
                    "p95_tokens": int(pct([float(x) for x in tok_list], 95)),
                }

            total_wall_s = time.perf_counter() - t_bench0
            rss_samples["chrome_pipe"]["end_kb"] = rss_kb(cp.pid())
            rss_samples["ax_pipe"]["end_kb"] = rss_kb(ap_sess.pid())
            rss_samples["safari_pipe"]["end_kb"] = rss_kb(sp.pid())

        finally:
            for sess in (cp, ap_sess, sp):
                if sess is not None:
                    try:
                        sess.close()
                    except Exception:
                        pass
            subprocess.run([safari_bin, "daemon", "stop"], env=env, capture_output=True)
            subprocess.run([ax_bin, "daemon", "stop"], env=env, capture_output=True)
            for p in (chrome_proc, ax_proc):
                p.terminate()
                try:
                    p.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    p.kill()
            srv.shutdown()

    total_runs = sum(int(v["runs"]) for v in stats.values())
    total_ok = sum(int(v["ok"]) for v in stats.values())
    total_fail = sum(int(v["fail"]) for v in stats.values())
    overall_rate = round((total_ok / total_runs) * 100.0, 3) if total_runs else 0.0

    report = {
        "total_workflows": total_runs,
        "succeeded": total_ok,
        "failed": total_fail,
        "success_rate_pct": overall_rate,
        "total_wall_s": round(total_wall_s, 2),
        "workflows_per_sec": round(total_runs / total_wall_s, 2) if total_wall_s > 0 else 0.0,
        "overall_latency_ms": {
            "p50": round(statistics.median(all_latencies), 2) if all_latencies else 0.0,
            "p95": round(pct(all_latencies, 95), 2),
            "p99": round(pct(all_latencies, 99), 2),
            "max": round(max(all_latencies), 2) if all_latencies else 0.0,
        },
        "overall_tokens": {
            "p50": int(statistics.median(all_tokens)) if all_tokens else 0,
            "p95": int(pct([float(x) for x in all_tokens], 95)),
            "total": sum(all_tokens),
        },
        "pipe_rss_kb": rss_samples,
        "categories": stats,
        "failures": failures,
    }

    print(f"=== RELIABILITY BENCHMARK ({total_runs} workflows in {total_wall_s:.2f}s, {report['workflows_per_sec']:.1f} wf/s) ===")
    print(f"{'Category':28} {'N':>4} {'OK%':>7} {'p50':>7} {'p95':>7} {'p99':>7} {'max':>7} {'p50tok':>7}")
    for cat, v in stats.items():
        print(f"{cat:28} {v['runs']:4} {v['success_rate_pct']:6.2f}% {v['p50_ms']:7.2f} {v['p95_ms']:7.2f} {v['p99_ms']:7.2f} {v['max_ms']:7.2f} {v['p50_tokens']:7}")
    ov = report["overall_latency_ms"]
    print("-" * 80)
    print(f"{'OVERALL':28} {total_runs:4} {overall_rate:6.2f}% {ov['p50']:7.2f} {ov['p95']:7.2f} {ov['p99']:7.2f} {ov['max']:7.2f} {report['overall_tokens']['p50']:7}")
    print("\n=== PIPE RSS STABILITY (KB) ===")
    for k, v in rss_samples.items():
        delta = v.get("end_kb", 0) - v.get("start_kb", 0)
        print(f"  {k:16} start={v.get('start_kb', 0):6} KB  end={v.get('end_kb', 0):6} KB  delta={delta:+d} KB")
    if failures:
        print("\n=== FAILURES (first 20) ===", file=sys.stderr)
        for f in failures:
            print(f"  {f}", file=sys.stderr)

    if args.json_out:
        Path(args.json_out).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    return 0 if overall_rate >= args.min_success else 1


if __name__ == "__main__":
    sys.exit(main())
