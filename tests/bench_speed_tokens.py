#!/usr/bin/env python3
"""Reproducible speed + token + workflow benchmark for mac-use.

Measures:
1. Cold / warm p50 / warm p95 latency (ms) per tool (safari-ctl, chrome-ctl, mac-ax-ctl).
2. Output payload bytes and estimated LLM tokens (ceil(bytes / 4)) for snapshot, read, inspect.
3. Realistic 5-step and 15-step workflows (turns, output tokens, measured tool ms).

Never mutates live Safari tabs (Safari calls are strictly read-only; DOM workflows run in
isolated headless Chrome against a local loopback HTTP fixture).
"""

from __future__ import annotations

import argparse
import http.server
import json
import math
import os
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
sys.path.insert(0, str(REPO / "lib"))
from safari_ctl_client import SafariCtlClient  # noqa: E402


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def est_tokens(text: str) -> int:
    b = text.encode("utf-8") if isinstance(text, str) else text
    return math.ceil(len(b) / 4)


def pct(vals: list[float], p: float) -> float:
    if not vals:
        return 0.0
    s = sorted(vals)
    idx = min(len(s) - 1, max(0, int(math.ceil(p / 100.0 * len(s))) - 1))
    return s[idx]


def run_cmd(cmd: list[str], env: dict[str, str], stdin_text: str | None = None) -> tuple[float, int, str, str]:
    t0 = time.perf_counter()
    res = subprocess.run(cmd, env=env, input=stdin_text, capture_output=True, text=True, timeout=20)
    ms = (time.perf_counter() - t0) * 1000.0
    return ms, res.returncode, res.stdout, res.stderr


def bench_cmd(cmd: list[str], env: dict[str, str], runs: int, stdin_text: str | None = None) -> dict[str, object]:
    times: list[float] = []
    out_sample = ""
    fails = 0
    for i in range(runs):
        ms, rc, out, _ = run_cmd(cmd, env, stdin_text)
        times.append(ms)
        if rc != 0:
            fails += 1
        if i == 0:
            out_sample = out
    warm = times[1:] if len(times) > 1 else times
    return {
        "cold_ms": round(times[0], 2),
        "p50_ms": round(statistics.median(warm), 2),
        "p95_ms": round(pct(warm, 95), 2),
        "min_ms": round(min(warm), 2),
        "max_ms": round(max(warm), 2),
        "bytes": len(out_sample.encode("utf-8")),
        "tokens": est_tokens(out_sample),
        "runs": runs,
        "fails": fails,
    }


def make_rich_html(page_num: int = 1) -> bytes:
    rows = []
    for i in range(1, 41):
        rows.append(
            f"<tr><td>Item #{i} (Page {page_num})</td>"
            f"<td><a href='/detail/{i}'>View details for item {i}</a></td>"
            f"<td><button id='act-{i}' onclick=\"document.getElementById('status').textContent='picked-{i}'\">Select #{i}</button></td></tr>"
        )
    inputs = []
    for name, lbl in [
        ("full_name", "Full Name"),
        ("email", "Email Address"),
        ("company", "Company"),
        ("role", "Job Title"),
        ("city", "City"),
    ]:
        inputs.append(f"<label for='{name}'>{lbl}</label><input id='{name}' name='{name}' type='text' placeholder='{lbl}'>")
    html = f"""<!doctype html>
<html><head><title>Bench App Page {page_num}</title></head>
<body>
  <nav>
    <a href="/page1">Dashboard</a>
    <a href="/page2">Orders</a>
    <a href="/page3">Settings</a>
    <a href="/page4">Reports</a>
  </nav>
  <h1>Benchmark Page {page_num}</h1>
  <p id="status">ready-p{page_num}</p>
  <form id="main-form">
    {''.join(inputs)}
    <label for="plan">Plan</label>
    <select id="plan" name="plan">
      <option value="free">Free Tier</option>
      <option value="pro">Pro Tier</option>
      <option value="ent">Enterprise</option>
    </select>
    <label><input id="agree" type="checkbox"> Agree to terms</label>
    <button type="button" id="apply-btn" onclick="document.getElementById('status').textContent='applied:'+document.getElementById('email').value+':'+document.getElementById('plan').value">Apply Changes</button>
    <a id="next-page" href="/page{page_num + 1}">Go Next Page</a>
  </form>
  <table><tbody>{''.join(rows)}</tbody></table>
</body></html>"""
    return html.encode("utf-8")


def start_fixture_server() -> tuple[http.server.ThreadingHTTPServer, int]:
    pages = {f"/page{i}": make_rich_html(i) for i in range(1, 6)}
    pages["/"] = pages["/page1"]

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0]
            body = pages.get(path, pages["/page1"])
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


def bench_pipe(cmd: list[str], env: dict[str, str], reqs: list[tuple[str, list[str]]], runs: int) -> dict[str, dict[str, object]]:
    out: dict[str, dict[str, object]] = {}
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1, env=env)
    try:
        assert p.stdin is not None and p.stdout is not None
        for key, argv in reqs:
            ts: list[float] = []
            sample = ""
            fails = 0
            for i in range(runs):
                t0 = time.perf_counter()
                p.stdin.write(json.dumps(argv) + "\n")
                p.stdin.flush()
                line = p.stdout.readline()
                ts.append((time.perf_counter() - t0) * 1000.0)
                rep = json.loads(line)
                if rep["exit"] != 0:
                    fails += 1
                if i == 1 or (runs == 1 and i == 0):
                    sample = rep["stdout"]
            warm = ts[1:] if len(ts) > 1 else ts
            out[key] = {
                "cold_ms": round(ts[0], 3),
                "p50_ms": round(statistics.median(warm), 3),
                "p95_ms": round(pct(warm, 95), 3),
                "bytes": len(sample.encode("utf-8")),
                "tokens": est_tokens(sample),
                "runs": runs,
                "fails": fails,
            }
    finally:
        if p.stdin:
            p.stdin.close()
        p.wait(timeout=10)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=20)
    ap.add_argument("--json-out", type=str, default="")
    args = ap.parse_args()

    safari_bin = str(BUILD / "safari-ctl")
    ax_bin = str(BUILD / "mac-ax-ctl")
    chrome_bin_ctl = str(BUILD / "chrome-ctl")
    runtime_js = str(REPO / "src" / "safari-runtime.js")

    results: dict[str, object] = {"runs": args.runs, "latency": {}, "tokens": {}, "workflows": {}}

    with tempfile.TemporaryDirectory(prefix="osa-bench-") as td:
        tmp = Path(td)
        env = os.environ.copy()
        env["SAFARI_CTL_SOCK_DIR"] = str(tmp / "safari-sock")
        env["MAC_AX_CTL_SOCK_DIR"] = str(tmp / "ax-sock")
        env["SAFARI_CTL_RUNTIME"] = runtime_js
        env["MAC_USE_SHARE_DIR"] = str(BUILD)

        # 1. Spawn floor
        results["latency"]["spawn_true"] = bench_cmd(["/usr/bin/true"], env, args.runs)

        # 2. Safari read-only benchmarks (isolated daemon)
        try:
            cold_ms, rc, _, _ = run_cmd([safari_bin, "daemon", "status"], env)
            # Trigger daemon cold start on tabs --urls
            cold_start_ms, rc_s, _, _ = run_cmd([safari_bin, "tabs", "--urls"], env)
            results["latency"]["safari_daemon_cold_start"] = {"cold_ms": round(cold_start_ms, 2), "rc": rc_s}
            if rc_s == 0:
                for key, cmd in [
                    ("safari_daemon_status", [safari_bin, "daemon", "status"]),
                    ("safari_tabs_tsv", [safari_bin, "tabs", "--tsv"]),
                    ("safari_tabs_urls", [safari_bin, "tabs", "--urls"]),
                    ("safari_eval_1", [safari_bin, "eval", "active", "1"]),
                    ("safari_read_active", [safari_bin, "read", "active"]),
                    ("safari_snapshot_active", [safari_bin, "snapshot", "active"]),
                    ("safari_snapshot_compact", [safari_bin, "snapshot", "active", "--compact"]),
                    ("safari_snapshot_diff_compact", [safari_bin, "snapshot", "active", "--compact", "--diff"]),
                    ("safari_snapshot_interactive", [safari_bin, "snapshot", "active", "--interactive-only"]),
                    ("safari_read_all", [safari_bin, "read-all"]),
                    ("safari_snapshot_all_compact", [safari_bin, "snapshot-all", "--compact", "--interactive-only"]),
                ]:
                    r = bench_cmd(cmd, env, args.runs if key not in ("safari_read_all", "safari_snapshot_all_compact") else min(args.runs, 10))
                    results["latency"][key] = r
                    if key in ("safari_read_active", "safari_snapshot_active", "safari_snapshot_compact", "safari_snapshot_diff_compact", "safari_snapshot_interactive", "safari_read_all", "safari_snapshot_all_compact", "safari_tabs_tsv"):
                        results["tokens"][key] = {"bytes": r["bytes"], "tokens": r["tokens"]}

                # Zero-spawn C pipe mode
                results["latency"].update(bench_pipe(
                    [safari_bin, "pipe"], env,
                    [("safari_pipe_daemon_status", ["daemon", "status"]), ("safari_pipe_eval_1", ["eval", "active", "1"])],
                    args.runs,
                ))

                # Persistent zero-spawn Python socket client
                with SafariCtlClient(sock_dir=tmp / "safari-sock", cli_bin=safari_bin, daemon_bin=BUILD / "safari-ctld", runtime_path=runtime_js) as cli:
                    for key, call_args in [
                        ("safari_persist_daemon_status", ("daemon", "status")),
                        ("safari_persist_eval_1", ("eval", "active", "1")),
                        ("safari_persist_snapshot", ("snapshot", "active")),
                    ]:
                        ts = []
                        p_fails = 0
                        for _ in range(args.runs):
                            t0 = time.perf_counter()
                            rep = cli.call(*call_args)
                            ts.append((time.perf_counter() - t0) * 1000.0)
                            if rep.returncode != 0:
                                p_fails += 1
                        warm = ts[1:] if len(ts) > 1 else ts
                        results["latency"][key] = {
                            "cold_ms": round(ts[0], 2),
                            "p50_ms": round(statistics.median(warm), 2),
                            "p95_ms": round(pct(warm, 95), 2),
                            "runs": args.runs,
                            "fails": p_fails,
                        }
        finally:
            run_cmd([safari_bin, "daemon", "stop"], env)

        # 3. mac-ax-ctl benchmarks (isolated daemon + live Finder/Safari)
        try:
            cold_ax_ms, rc_ax, _, _ = run_cmd([ax_bin, "doctor"], env)
            results["latency"]["ax_daemon_cold_start"] = {"cold_ms": round(cold_ax_ms, 2), "rc": rc_ax}
            for key, cmd in [
                ("ax_doctor", [ax_bin, "doctor"]),
                ("ax_apps", [ax_bin, "apps"]),
                ("ax_inspect_finder_25", [ax_bin, "inspect", "Finder", "--limit", "25"]),
                ("ax_inspect_safari_25", [ax_bin, "inspect", "Safari", "--limit", "25"]),
                ("ax_inspect_safari_25_compact", [ax_bin, "inspect", "Safari", "--limit", "25", "--compact"]),
                ("ax_inspect_safari_25_diff", [ax_bin, "inspect", "Safari", "--limit", "25", "--compact", "--diff"]),
                ("ax_inspect_safari_80", [ax_bin, "inspect", "Safari", "--limit", "80"]),
            ]:
                r = bench_cmd(cmd, env, args.runs)
                results["latency"][key] = r
                if "inspect" in key or key == "ax_apps":
                    results["tokens"][key] = {"bytes": r["bytes"], "tokens": r["tokens"]}

            results["latency"].update(bench_pipe(
                [ax_bin, "pipe"], env,
                [
                    ("ax_pipe_doctor", ["doctor"]),
                    ("ax_pipe_apps", ["apps"]),
                    ("ax_pipe_inspect_finder_compact", ["inspect", "Finder", "--limit", "25", "--compact"]),
                    ("ax_pipe_inspect_safari_compact", ["inspect", "Safari", "--limit", "25", "--compact"]),
                ],
                args.runs,
            ))
        finally:
            run_cmd([ax_bin, "daemon", "stop"], env)

        # 4. Chrome CDP benchmarks + 5-step & 15-step workflows
        chrome_app = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        if os.path.exists(chrome_app):
            srv, http_port = start_fixture_server()
            cdp_port = free_port()
            chrome_prof = tmp / "chrome-prof"
            base_url = f"http://127.0.0.1:{http_port}"
            proc = subprocess.Popen(
                [
                    chrome_app, "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check",
                    f"--remote-debugging-port={cdp_port}", f"--user-data-dir={chrome_prof}",
                    f"{base_url}/page1",
                ],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                deadline = time.monotonic() + 10.0
                while time.monotonic() < deadline:
                    _, rc, out, _ = run_cmd([chrome_bin_ctl, "--port", str(cdp_port), "status"], env)
                    if rc == 0 and '"tabCount": 1' in out:
                        break
                    time.sleep(0.05)

                # Open 3 more tabs for parallel read-all and verify all 4 tabs opened cleanly
                for idx in (2, 3, 4):
                    _, rc_o, _, err_o = run_cmd([chrome_bin_ctl, "--port", str(cdp_port), "open", f"{base_url}/page{idx}", "--wait"], env)
                    assert rc_o == 0, f"failed to open tab {idx}: {err_o}"
                _, rc_st, out_st, _ = run_cmd([chrome_bin_ctl, "--port", str(cdp_port), "status"], env)
                assert rc_st == 0 and json.loads(out_st).get("tabCount") == 4, f"expected 4 tabs, got: {out_st}"

                cbase = [chrome_bin_ctl, "--port", str(cdp_port)]
                for key, cmd in [
                    ("chrome_status", cbase + ["status"]),
                    ("chrome_tabs_tsv", cbase + ["tabs", "--tsv"]),
                    ("chrome_eval_title", cbase + ["eval", "active", "document.title"]),
                    ("chrome_read_active", cbase + ["read", "active"]),
                    ("chrome_snapshot_active", cbase + ["snapshot", "active"]),
                    ("chrome_snapshot_compact", cbase + ["snapshot", "active", "--compact"]),
                    ("chrome_snapshot_diff_compact", cbase + ["snapshot", "active", "--compact", "--diff"]),
                    ("chrome_snapshot_interactive", cbase + ["snapshot", "active", "--interactive"]),
                    ("chrome_read_all_4tabs", cbase + ["read-all"]),
                    ("chrome_snapshot_all_4tabs", cbase + ["snapshot-all", "--compact", "--interactive"]),
                ]:
                    r = bench_cmd(cmd, env, args.runs)
                    results["latency"][key] = r
                    if key in ("chrome_read_active", "chrome_snapshot_active", "chrome_snapshot_compact", "chrome_snapshot_diff_compact", "chrome_snapshot_interactive", "chrome_read_all_4tabs", "chrome_snapshot_all_4tabs"):
                        results["tokens"][key] = {"bytes": r["bytes"], "tokens": r["tokens"]}

                results["latency"].update(bench_pipe(
                    cbase + ["pipe"], env,
                    [
                        ("chrome_pipe_eval_title", ["eval", "active", "document.title"]),
                        ("chrome_pipe_read", ["read", "active"]),
                        ("chrome_pipe_snapshot_compact", ["snapshot", "active", "--compact"]),
                        ("chrome_pipe_snapshot_diff", ["snapshot", "active", "--compact", "--diff"]),
                    ],
                    args.runs,
                ))

                # Click + 6-step batch benchmark (uses stable CSS selector so iterations 2..N stay valid after trailing snapshot)
                _, _, snap_out, _ = run_cmd(cbase + ["snapshot", "active", "--interactive"], env)
                snap_obj = json.loads(snap_out)
                btn_ref = next(x["ref"] for x in snap_obj["refs"] if x.get("id") == "act-1")
                results["latency"]["chrome_click"] = bench_cmd(cbase + ["click", "active", btn_ref], env, args.runs)
                batch_ops = json.dumps([
                    {"op": "fill", "values": {"full_name": "Joel", "email": "joel@example.com"}},
                    {"op": "click", "selector": "#act-1", "css": True},
                    {"op": "scroll", "target": "down", "px": 200},
                    {"op": "scroll", "target": "top"},
                    {"op": "read", "max": 500},
                    {"op": "snapshot", "interactiveOnly": True, "maxRefs": 30},
                ])
                results["latency"]["chrome_batch_6step"] = bench_cmd(cbase + ["batch", "active", "-"], env, args.runs, stdin_text=batch_ops)

                # Realistic 5-step workflow (baseline separate commands = 5 turns):
                # 1. navigate -> 2. snapshot -> 3. fill -> 4. click -> 5. read
                wf5_ms = 0.0
                wf5_tokens = 0
                wf5_turns = 0
                for step_cmd in [
                    cbase + ["navigate", "active", f"{base_url}/page1", "--wait"],
                    cbase + ["snapshot", "active"],
                    cbase + ["fill", "active", json.dumps({"full_name": "Joel", "email": "j@example.com", "plan": "pro"})],
                    cbase + ["click", "active", "#apply-btn", "--css"],
                    cbase + ["read", "active", "--max", "2000"],
                ]:
                    ms, rc, out, _ = run_cmd(step_cmd, env)
                    assert rc == 0, f"wf5 failed on {step_cmd}"
                    wf5_ms += ms
                    wf5_tokens += est_tokens(out)
                    wf5_turns += 1
                results["workflows"]["wf5_baseline_separate"] = {
                    "turns": wf5_turns,
                    "tool_ms": round(wf5_ms, 2),
                    "output_tokens": wf5_tokens,
                    "est_agent_wall_s": round(wf5_turns * 1.5 + wf5_tokens * 0.0005 + wf5_ms / 1000.0, 2),
                }

                # Realistic 15-step workflow (baseline separate commands = 15 turns):
                wf15_steps = [
                    cbase + ["navigate", "active", f"{base_url}/page1", "--wait"],
                    cbase + ["snapshot", "active"],
                    cbase + ["fill", "active", json.dumps({"full_name": "Joel"})],
                    cbase + ["fill", "active", json.dumps({"email": "j@example.com"})],
                    cbase + ["fill", "active", json.dumps({"company": "Labs"})],
                    cbase + ["fill", "active", json.dumps({"role": "Eng"})],
                    cbase + ["fill", "active", json.dumps({"city": "Stockholm"})],
                    cbase + ["fill", "active", json.dumps({"plan": "ent"})],
                    cbase + ["click", "active", "#apply-btn", "--css"],
                    cbase + ["read", "active", "--max", "1000"],
                    cbase + ["navigate", "active", f"{base_url}/page2", "--wait"],
                    cbase + ["snapshot", "active"],
                    cbase + ["click", "active", "#act-5", "--css"],
                    cbase + ["read", "active", "--max", "1000"],
                    cbase + ["read-all", "--max", "1000"],
                ]
                wf15_ms = 0.0
                wf15_tokens = 0
                wf15_turns = 0
                for step_cmd in wf15_steps:
                    ms, rc, out, _ = run_cmd(step_cmd, env)
                    assert rc == 0, f"wf15 failed on {step_cmd}"
                    wf15_ms += ms
                    wf15_tokens += est_tokens(out)
                    wf15_turns += 1
                results["workflows"]["wf15_baseline_separate"] = {
                    "turns": wf15_turns,
                    "tool_ms": round(wf15_ms, 2),
                    "output_tokens": wf15_tokens,
                    "est_agent_wall_s": round(wf15_turns * 1.5 + wf15_tokens * 0.0005 + wf15_ms / 1000.0, 2),
                }

                # Optimized compound 1-turn workflows (--snapshot --compact --diff)
                wf5_opt_steps = [
                    (cbase + ["navigate", "active", f"{base_url}/page1", "--wait", "--snapshot", "--compact", "--interactive"], "# Bench App Page 1 |"),
                    (cbase + ["fill", "active", json.dumps({"full_name": "Joel", "email": "j@example.com", "plan": "pro"}), "--click", "#apply-btn", "--css", "--snapshot", "--compact", "--diff"], "applied:j@example.com:pro"),
                ]
                o5_ms, o5_tok = 0.0, 0
                for sc, expect_str in wf5_opt_steps:
                    ms, rc, out, _ = run_cmd(sc, env)
                    assert rc == 0 and expect_str in out, f"wf5_opt failed on {sc}: rc={rc} out={out[:200]}"
                    o5_ms += ms; o5_tok += est_tokens(out)
                results["workflows"]["wf5_optimized_compound"] = {
                    "turns": len(wf5_opt_steps),
                    "tool_ms": round(o5_ms, 2),
                    "output_tokens": o5_tok,
                    "est_agent_wall_s": round(len(wf5_opt_steps) * 1.5 + o5_tok * 0.0005 + o5_ms / 1000.0, 2),
                }

                wf15_opt_steps = [
                    (cbase + ["navigate", "active", f"{base_url}/page1", "--wait", "--snapshot", "--compact", "--interactive"], "# Bench App Page 1 |"),
                    (cbase + ["fill", "active", json.dumps({"full_name": "Joel", "email": "j@example.com", "company": "Labs", "role": "Eng", "city": "Stockholm", "plan": "ent"}), "--click", "#apply-btn", "--css", "--snapshot", "--compact", "--diff"], "applied:j@example.com:ent"),
                    (cbase + ["navigate", "active", f"{base_url}/page2", "--wait", "--snapshot", "--compact", "--interactive"], "# Bench App Page 2 |"),
                    (cbase + ["click", "active", "#act-5", "--css", "--snapshot", "--compact", "--diff"], "picked-5"),
                    (cbase + ["read-all", "--max", "1000", "--compact"], "=== 1:1"),
                ]
                o15_ms, o15_tok = 0.0, 0
                for sc, expect_str in wf15_opt_steps:
                    ms, rc, out, _ = run_cmd(sc, env)
                    assert rc == 0 and expect_str in out, f"wf15_opt failed on {sc}: rc={rc} out={out[:200]}"
                    o15_ms += ms; o15_tok += est_tokens(out)
                results["workflows"]["wf15_optimized_compound"] = {
                    "turns": len(wf15_opt_steps),
                    "tool_ms": round(o15_ms, 2),
                    "output_tokens": o15_tok,
                    "est_agent_wall_s": round(len(wf15_opt_steps) * 1.5 + o15_tok * 0.0005 + o15_ms / 1000.0, 2),
                }
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                srv.shutdown()

    # Print human-readable table and fail loudly on any failed benchmark call
    total_fails = 0
    print("=== LATENCY (ms) ===")
    for k, v in results["latency"].items():
        fails = int(v.get("fails", 0))
        total_fails += fails
        fstr = f"  FAILS={fails}" if fails else ""
        if "p50_ms" in v:
            print(f"{k:34} cold {v['cold_ms']:7.2f}  p50 {v['p50_ms']:7.2f}  p95 {v['p95_ms']:7.2f}  bytes {v.get('bytes',0):7}  tok {v.get('tokens',0):5}{fstr}")
        else:
            if int(v.get("rc", 0)) != 0:
                total_fails += 1
                fstr = f"  RC={v['rc']}"
            print(f"{k:34} cold {v['cold_ms']:7.2f}{fstr}")
    print("\n=== WORKFLOWS ===")
    for k, v in results["workflows"].items():
        print(f"{k:34} turns {v['turns']:2}  tool_ms {v['tool_ms']:7.2f}  tokens {v['output_tokens']:6}  est_wall_s {v['est_agent_wall_s']:5.2f}")

    if args.json_out:
        Path(args.json_out).write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    if total_fails > 0:
        print(f"\nERROR: {total_fails} benchmark command(s) failed!", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
