#!/usr/bin/env python3
"""Independent holdout benchmark suite for mac-use vs competing browser drivers.

Tests completely separate pages that were never used during development or tuning:
  - H1_holdout_shadow_spa: unseen SaaS Approvals SPA with nested open Shadow DOM,
    native <dialog>, and an 80-row filterable table.
  - H2_hn_live: live Hacker News front page (dense external link table).
  - H3_python_docs_live: live Python 3 json module docs (long external technical page).

Reports p50 with 95% bootstrap CI, p95, p99, bytes, ~tokens, and strict OK/runs.
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _bench_common import (  # noqa: E402
    CHROME_APP,
    PipeSession,
    discover_bench_env,
    find_chrome_ctl,
    free_port,
    portable_bench_path,
    wait_cdp_ready,
)
from bench_competitors import (  # noqa: E402
    BrowserAIWorker,
    ChromeDevToolsMCPClient,
    KitsuvoMCPClient,
    PlaywrightWorker,
    PuppeteerWorker,
    RawCDPWorker,
    detect_power_source,
    detect_shell_pri,
    find_kitsuvo_bin,
    kitsuvo_version,
    parse_mcp_pages,
    summarize,
    warn_if_throttled,
)

HN_URL = "https://news.ycombinator.com/"
PYDOCS_URL = "https://docs.python.org/3/library/json.html"

HOLDOUT_TOOLS_ORDER = (
    "chrome_ctl_pipe",
    "chrome_ctl_cli",
    "raw_cdp_same_js",
    "raw_cdp",
    "browser_ai",
    "kitsuvo",
    "puppeteer",
    "playwright",
    "agent_browser",
    "chrome_devtools_mcp",
)


def build_holdout_spa_html() -> bytes:
    rows = "".join(
        f"<tr><td>INV-{5001 + i}</td><td>Vendor {i + 1}</td><td>${120 + i * 17}</td>"
        f"<td><a href='#inv-{5001 + i}'>Inspect INV-{5001 + i}</a></td>"
        f"<td><button class='row-approve' data-inv='INV-{5001 + i}'>Approve INV-{5001 + i}</button></td></tr>"
        for i in range(80)
    )
    html = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Holdout Approvals Workspace</title>
<style>
  body {{ font-family: system-ui, sans-serif; margin: 16px; }}
  table {{ width: 100%; border-collapse: collapse; margin-top: 12px; }}
  td, th {{ border: 1px solid #ddd; padding: 4px 8px; text-align: left; }}
</style>
</head>
<body>
  <header>
    <h1>Holdout Approvals Workspace</h1>
    <label for="ledger-filter">Filter Ledger</label>
    <input id="ledger-filter" type="search" placeholder="Search invoices">
    <button id="open-policy">Open Policy Dialog</button>
    <span id="workspace-status">queue:80</span>
  </header>
  <workspace-shell id="shell"></workspace-shell>
  <dialog id="policy-dialog">
    <h2>Approval Policy</h2>
    <p>Dual signoff required above $5,000.</p>
    <button id="close-policy">Close Policy</button>
  </dialog>
  <main>
    <table>
      <thead><tr><th>ID</th><th>Vendor</th><th>Amount</th><th>Link</th><th>Action</th></tr></thead>
      <tbody id="ledger-body">{rows}</tbody>
    </table>
  </main>
  <script>
    class ApprovalCard extends HTMLElement {{
      connectedCallback() {{
        const sr = this.attachShadow({{ mode: 'open' }});
        const label = this.getAttribute('data-title') || 'Item';
        sr.innerHTML = `<div style="border:1px solid #ccc;padding:8px;margin:6px 0">` +
          `<strong>${{label}}</strong> ` +
          `<button class="sd-approve">Shadow Approve ${{label}}</button>` +
          `<span class="sd-state">pending</span></div>`;
        sr.querySelector('.sd-approve').addEventListener('click', () => {{
          sr.querySelector('.sd-state').textContent = 'approved';
        }});
      }}
    }}
    class WorkspaceShell extends HTMLElement {{
      connectedCallback() {{
        const sr = this.attachShadow({{ mode: 'open' }});
        sr.innerHTML = `<section>` +
          `<approval-card data-title="Wire-Q4"></approval-card>` +
          `<approval-card data-title="Cloud-GPU"></approval-card>` +
          `</section>`;
      }}
    }}
    customElements.define('approval-card', ApprovalCard);
    customElements.define('workspace-shell', WorkspaceShell);
    document.getElementById('open-policy').addEventListener('click', () => {{
      document.getElementById('policy-dialog').showModal();
    }});
    document.getElementById('close-policy').addEventListener('click', () => {{
      document.getElementById('policy-dialog').close();
    }});
  </script>
</body>
</html>"""
    return html.encode("utf-8")


def start_holdout_server() -> tuple[http.server.ThreadingHTTPServer, int]:
    page = build_holdout_spa_html()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(page)))
            self.end_headers()
            self.wfile.write(page)

        def log_message(self, *_: Any) -> None:
            pass

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, int(srv.server_address[1])


def main() -> int:
    ap = argparse.ArgumentParser(description="Independent holdout benchmark suite (Shadow DOM SPA + live HN + live Python docs)")
    ap.add_argument("--bench-env", type=str, default="", help="Path to bench env created by ./tests/setup_bench_env.sh")
    ap.add_argument("--runs", type=int, default=50, help="Measured iterations per task (default 50)")
    ap.add_argument("--skip-live", action="store_true", help="Skip live external sites (HN & Python docs)")
    ap.add_argument("--json-out", type=str, default="", help="Optional JSON output path")
    args = ap.parse_args()

    if not os.path.exists(CHROME_APP):
        print(f"ERROR: Google Chrome not found at {CHROME_APP}", file=sys.stderr)
        return 2

    chrome_bin = find_chrome_ctl()
    env_dir = discover_bench_env(args.bench_env, required_pkg="playwright-core")
    ab_bin = str((env_dir / "node_modules" / "agent-browser" / "bin" / "agent-browser-darwin-arm64").resolve())
    if not os.path.exists(ab_bin):
        ab_bin = str((env_dir / "node_modules" / ".bin" / "agent-browser").resolve())
    has_puppeteer = (env_dir / "node_modules" / "puppeteer-core").exists()
    bai_bin = str((env_dir / "bin" / "browser-ai-worker").resolve())
    has_bai = os.path.exists(bai_bin) and os.access(bai_bin, os.X_OK)
    kitsuvo_bin = find_kitsuvo_bin(env_dir)
    has_kitsuvo = kitsuvo_bin is not None
    runtime_js = Path(__file__).resolve().parent.parent / "src" / "safari-runtime.js"
    runs = max(5, args.runs)
    power_source = detect_power_source()
    shell_pri = detect_shell_pri()
    warn_if_throttled(power_source, shell_pri)

    results: dict[str, Any] = {
        "meta": {
            "runs": runs,
            "power_source": power_source,
            "shell_pri": shell_pri,
            "chrome_app": portable_bench_path(CHROME_APP, env_dir),
            "chrome_ctl": portable_bench_path(chrome_bin, env_dir),
            "kitsuvo_version": kitsuvo_version(kitsuvo_bin) if kitsuvo_bin else None,
            "token_formula": "ceil(utf8_bytes / 4)",
            "hn_url": None if args.skip_live else HN_URL,
            "pydocs_url": None if args.skip_live else PYDOCS_URL,
        },
        "tasks": {},
    }

    srv, hport = start_holdout_server()
    spa_url = f"http://127.0.0.1:{hport}/holdout"
    cport = free_port()

    with tempfile.TemporaryDirectory(prefix="bench-holdout-") as td:
        ch = subprocess.Popen(
            [
                CHROME_APP, "--headless=new", "--disable-gpu",
                "--no-first-run", "--no-default-browser-check",
                f"--remote-debugging-port={cport}",
                f"--user-data-dir={td}/prof",
                spa_url,
            ],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        pipe: PipeSession | None = None
        pw: PlaywrightWorker | None = None
        pup: PuppeteerWorker | None = None
        raw: RawCDPWorker | None = None
        bai: BrowserAIWorker | None = None
        mcp: ChromeDevToolsMCPClient | None = None
        kitsuvo: KitsuvoMCPClient | None = None
        ab_sess = f"bench-holdout-{cport}"

        try:
            wait_cdp_ready(cport)
            cbase = [chrome_bin, "--port", str(cport)]
            subprocess.run(cbase + ["wait", spa_url, "Boolean(document.getElementById('ledger-filter'))", "--timeout", "10"], check=True, capture_output=True, text=True, timeout=15)

            hn_open = False
            py_open = False
            if not args.skip_live:
                p_hn = subprocess.run(cbase + ["open", HN_URL, "--wait"], capture_output=True, text=True, timeout=30)
                hn_open = (p_hn.returncode == 0)
                p_py = subprocess.run(cbase + ["open", PYDOCS_URL, "--wait"], capture_output=True, text=True, timeout=30)
                py_open = (p_py.returncode == 0)
            results["meta"]["hn_loaded"] = hn_open
            results["meta"]["pydocs_loaded"] = py_open

            pipe = PipeSession(chrome_bin, cport)
            pipe.call(["status"])
            pw = PlaywrightWorker(env_dir, cport)
            if has_puppeteer:
                pup = PuppeteerWorker(env_dir, cport)
            raw = RawCDPWorker(cport, runtime_js)
            mcp = ChromeDevToolsMCPClient(env_dir, cport)

            p_ab_init = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "tab"], capture_output=True, text=True, timeout=20)
            if p_ab_init.returncode != 0:
                raise RuntimeError(f"agent-browser init failed: {p_ab_init.stdout} {p_ab_init.stderr}")
            ab_tabs: dict[str, str] = {}
            for ln in p_ab_init.stdout.splitlines():
                m = re.search(r"\[(t\d+)\].*(https?://\S+)", ln)
                if m:
                    ab_tabs[m.group(2)] = m.group(1)

            def find_ab_tab(needle: str) -> str | None:
                for u, tid in ab_tabs.items():
                    if needle in u:
                        return tid
                return None

            def select_ab_tab(tid: str) -> None:
                p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "tab", tid], capture_output=True, text=True, timeout=15)
                if p.returncode != 0:
                    raise RuntimeError(f"agent-browser tab {tid} failed: {p.stdout} {p.stderr}")

            lp_txt, lp_ok = mcp.call_tool("list_pages", {})
            assert lp_ok, lp_txt
            mcp_pages = parse_mcp_pages(lp_txt)

            def find_mcp_id(needle: str) -> int | None:
                return next((pid for pid, u in mcp_pages if needle in u), None)

            tasks: dict[str, dict[str, Any]] = {}
            results["tasks"] = tasks

            def run_snap_suite(
                task_key: str,
                needle: str,
                max_refs: int,
                markers: tuple[str, ...],
                shadow_marker: str | None = None,
            ) -> None:
                tmap: dict[str, Any] = {}
                cc_args = ["snapshot", needle, "--compact", "--interactive", "--max-refs", str(max_refs)]

                def check_out(out: str, require_shadow: bool) -> bool:
                    if not all(m in out for m in markers):
                        return False
                    if require_shadow and shadow_marker and shadow_marker not in out:
                        return False
                    return True

                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = pipe.call(cc_args)
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("stdout", ""))
                    bts.append(len(out.encode()))
                    if r.get("exit") == 0 and check_out(out, True):
                        ok += 1
                tmap["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    p = subprocess.run(cbase + cc_args, capture_output=True, text=True, timeout=15)
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    bts.append(len(p.stdout.encode()))
                    if p.returncode == 0 and check_out(p.stdout, True):
                        ok += 1
                tmap["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = raw.call({"op": "same_js_snap", "needle": needle, "maxRefs": max_refs})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and check_out(out, True):
                        ok += 1
                tmap["raw_cdp_same_js"] = summarize(lats, bts, 1, ok, runs)

                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = raw.call({"op": "ax_snap", "needle": needle})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and check_out(out, True):
                        ok += 1
                tmap["raw_cdp"] = summarize(lats, bts, 1, ok, runs)

                if pup is not None:
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = pup.call({"op": "snap_url", "needle": needle})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and check_out(out, True):
                            ok += 1
                    tmap["puppeteer"] = summarize(lats, bts, 1, ok, runs)

                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = pw.call({"op": "snap_url", "needle": needle})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and check_out(out, True):
                        ok += 1
                tmap["playwright"] = summarize(lats, bts, 1, ok, runs)

                ab_tid = find_ab_tab(needle)
                if ab_tid:
                    select_ab_tab(ab_tid)
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "snapshot", "-i", "-c"], capture_output=True, text=True, timeout=20)
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(p.stdout.encode()))
                        if p.returncode == 0 and check_out(p.stdout, True):
                            ok += 1
                    tmap["agent_browser"] = summarize(lats, bts, 1, ok, runs)
                else:
                    tmap["agent_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

                mcp_pid = find_mcp_id(needle)
                if mcp_pid is not None:
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        out, is_ok = mcp.call_tool("take_snapshot", {"pageId": mcp_pid})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and check_out(out, True):
                            ok += 1
                    tmap["chrome_devtools_mcp"] = summarize(lats, bts, 1, ok, runs)
                else:
                    tmap["chrome_devtools_mcp"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

                tasks[task_key] = tmap

            expected_tasks = ["H1_shadow_spa"]
            expected_tools = ["chrome_ctl_pipe", "chrome_ctl_cli", "raw_cdp_same_js", "raw_cdp", "playwright", "agent_browser", "chrome_devtools_mcp"]
            if has_puppeteer:
                expected_tools.append("puppeteer")
            if has_bai:
                expected_tools.append("browser_ai")
            if has_kitsuvo:
                expected_tools.append("kitsuvo")

            run_snap_suite("H1_shadow_spa", "/holdout", 500, ("Filter Ledger", "Open Policy Dialog", "Approve INV-5080"), shadow_marker="Shadow Approve Wire-Q4")
            if not args.skip_live:
                expected_tasks.extend(["H2_hn_live", "H3_pydocs_live"])
                if hn_open:
                    run_snap_suite("H2_hn_live", "news.ycombinator.com", 500, ("Hacker News", "More"))
                else:
                    tasks["H2_hn_live"] = {t: summarize([0.0] * runs, [0] * runs, 1, 0, runs) for t in expected_tools}
                if py_open:
                    run_snap_suite("H3_pydocs_live", "docs.python.org", 2000, ("json", "Copyright"))
                else:
                    tasks["H3_pydocs_live"] = {t: summarize([0.0] * runs, [0] * runs, 1, 0, runs) for t in expected_tools}

            # Optional Phase: browser-ai (viewport-only; light DOM only so Shadow DOM markers are not expected)
            if has_bai:
                try:
                    bai = BrowserAIWorker(bai_bin, cport)
                except Exception as e:
                    results["meta"]["browser_ai_error"] = str(e)
                    print(f"browser-ai error: {e}", file=sys.stderr)
                    for tk in expected_tasks:
                        tasks.setdefault(tk, {})["browser_ai"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                else:
                    for tk, needle, markers in (
                        ("H1_shadow_spa", "/holdout", ("Filter Ledger", "Open Policy Dialog")),
                        ("H2_hn_live", "news.ycombinator.com", ("Hacker News",)),
                        ("H3_pydocs_live", "docs.python.org", ("json",)),
                    ):
                        if tk not in expected_tasks:
                            continue
                        if tk == "H2_hn_live" and not hn_open:
                            tasks[tk]["browser_ai"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                            continue
                        if tk == "H3_pydocs_live" and not py_open:
                            tasks[tk]["browser_ai"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                            continue
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            r = bai.call({"op": "observe", "needle": needle})
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            out = str(r.get("out", ""))
                            bts.append(len(out.encode()))
                            if r.get("ok") and all(m in out for m in markers):
                                ok += 1
                        tasks[tk]["browser_ai"] = summarize(lats, bts, 1, ok, runs)

            # Optional Phase: Kitsuvo (native WebKit + stdio MCP, verifies full-page & nested Shadow DOM)
            if has_kitsuvo and kitsuvo_bin:
                try:
                    kitsuvo = KitsuvoMCPClient(kitsuvo_bin, Path(td) / "kitsuvo-holdout.log")
                    k_cases: list[tuple[str, str, tuple[str, ...]]] = [
                        ("H1_shadow_spa", spa_url, ("Filter Ledger", "Open Policy Dialog", "Approve INV-5080", "Shadow Approve Wire-Q4")),
                    ]
                    if not args.skip_live:
                        if hn_open:
                            k_cases.append(("H2_hn_live", HN_URL, ("Hacker News", "More")))
                        if py_open:
                            k_cases.append(("H3_pydocs_live", PYDOCS_URL, ("json", "Copyright")))
                    for tk, u, markers in k_cases:
                        ktab = kitsuvo.open_tab(u, wait_text=markers[-1], timeout_ms=25000)
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            out, is_ok = kitsuvo.call_tool("browser_snapshot", {"tab": ktab, "output": "full", "max_chars": 400000})
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            bts.append(len(out.encode()))
                            if is_ok and all(m in out for m in markers):
                                ok += 1
                        tasks[tk]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)
                    for tk in expected_tasks:
                        if "kitsuvo" not in tasks.get(tk, {}):
                            tasks.setdefault(tk, {})["kitsuvo"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                except Exception as e:
                    results["meta"]["kitsuvo_error"] = str(e)
                    print(f"kitsuvo error: {e}", file=sys.stderr)
                    for tk in expected_tasks:
                        if "kitsuvo" not in tasks.get(tk, {}):
                            tasks.setdefault(tk, {})["kitsuvo"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

        finally:
            try:
                subprocess.run([ab_bin, "--session", ab_sess, "close"], capture_output=True, timeout=10)
            except Exception:
                pass
            for obj in (pipe, pw, pup, raw, bai, mcp, kitsuvo):
                if obj is not None:
                    try:
                        obj.close()
                    except Exception:
                        pass
            try:
                ch.terminate()
                ch.wait(timeout=5)
            except Exception:
                try:
                    ch.kill()
                except Exception:
                    pass
            srv.shutdown()

    print("=== INDEPENDENT HOLDOUT BENCHMARK ===")
    header = f"{'Task':<18} {'Tool':<20} {'p50ms':>8} {'95% CI':>15} {'p95ms':>8} {'p99ms':>8} {'bytes':>9} {'~tok':>8} {'OK':>7}"
    print(header)
    print("-" * len(header))
    for tname, tmap in results["tasks"].items():
        for tool in HOLDOUT_TOOLS_ORDER:
            if tool not in tmap:
                continue
            m = tmap[tool]
            ci = f"[{m['p50_ci95_lo_ms']:.2f},{m['p50_ci95_hi_ms']:.2f}]"
            print(f"{tname:<18} {tool:<20} {m['p50_ms']:8.2f} {ci:>15} {m['p95_ms']:8.2f} {m['p99_ms']:8.2f} {m['bytes']:9d} {m['tokens_est']:8d} {m['ok']:3d}/{m['runs']:<3d}")
        print()

    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

    failed: list[str] = []
    for tname in expected_tasks:
        tmap = results["tasks"].get(tname)
        if not tmap:
            failed.append(f"{tname} missing")
            continue
        for tool in expected_tools:
            m = tmap.get(tool)
            if not m:
                failed.append(f"{tname} {tool} missing")
            elif m["ok"] != m["runs"]:
                failed.append(f"{tname} {tool} ok={m['ok']}/{m['runs']}")
    if failed:
        for fc in failed:
            print(f"FAIL: {fc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
