#!/usr/bin/env python3
"""1,000-repetition tail-latency benchmark (p50, 95% CI, p95, p99, p99.9, max).

Runs 1 warmup call (timed alone as cold_ms, followed by an untimed optional
reset) plus --runs measured warm iterations (default 1,000) so p99 (rank 990),
p99.9 (rank 999), and max (rank 1,000) are distinct order statistics. Timing
stops immediately after the tool call(s), before byte counting and validation,
matching tests/bench_competitors.py.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _bench_common import (  # noqa: E402
    CHROME_APP,
    PipeSession,
    bundle_react_app,
    discover_bench_env,
    find_chrome_ctl,
    free_port,
    portable_bench_path,
    start_react_server,
    wait_cdp_ready,
)
from bench_competitors import (  # noqa: E402
    BrowserAIWorker,
    KitsuvoMCPClient,
    PlaywrightWorker,
    PuppeteerWorker,
    RawCDPWorker,
    WIKI_END_MARKER,
    WIKI_START_MARKER,
    WIKI_URL,
    check_cctl_switch_state,
    check_kitsuvo_switch_state,
    detect_power_source,
    detect_shell_pri,
    find_kitsuvo_bin,
    kitsuvo_version,
    summarize,
    warn_if_throttled,
)

TAIL_TOOLS_ORDER = (
    "chrome_ctl_pipe",
    "raw_cdp_same_js",
    "raw_cdp",
    "browser_ai",
    "kitsuvo",
    "puppeteer",
    "playwright",
)


def measure_warm(
    runs: int,
    tool_calls: int,
    run_fn: Callable[[int], Any],
    check_fn: Callable[[int, Any], tuple[int, bool]],
    *,
    post_warmup_fn: Callable[[], None] | None = None,
) -> dict[str, Any]:
    """Time 1 warmup call as cold_ms, optionally reset untimed, then measure `runs` warm calls."""
    t0 = time.perf_counter()
    run_fn(0)
    cold_ms = (time.perf_counter() - t0) * 1000.0
    if post_warmup_fn is not None:
        post_warmup_fn()

    lats: list[float] = []
    bts: list[int] = []
    ok = 0
    for i in range(runs):
        t0 = time.perf_counter()
        raw = run_fn(i)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        nbytes, passed = check_fn(i, raw)
        lats.append(elapsed_ms)
        bts.append(nbytes)
        if passed:
            ok += 1
    return summarize(lats, bts, tool_calls, ok, runs, cold_ms=cold_ms, drop_first=False)


def main() -> int:
    ap = argparse.ArgumentParser(description="1,000-repetition tail-latency benchmark (p50/p95/p99/p99.9/max)")
    ap.add_argument("--bench-env", type=str, default="", help="Path to bench env created by ./tests/setup_bench_env.sh")
    ap.add_argument("--runs", type=int, default=1000, help="Measured warm iterations per task after 1 warmup call (default 1000)")
    ap.add_argument("--skip-wiki", action="store_true", help="Skip live Wikipedia 150-ref task")
    ap.add_argument("--json-out", type=str, default="", help="Optional JSON output path")
    args = ap.parse_args()

    if not os.path.exists(CHROME_APP):
        print(f"ERROR: Google Chrome not found at {CHROME_APP}", file=sys.stderr)
        return 2

    chrome_bin = find_chrome_ctl()
    env_dir = discover_bench_env(args.bench_env, required_pkg="playwright-core")
    has_puppeteer = (env_dir / "node_modules" / "puppeteer-core").exists()
    bai_bin = str((env_dir / "bin" / "browser-ai-worker").resolve())
    has_bai = os.path.exists(bai_bin) and os.access(bai_bin, os.X_OK)
    kitsuvo_bin = find_kitsuvo_bin(env_dir)
    has_kitsuvo = kitsuvo_bin is not None
    runtime_js = Path(__file__).resolve().parent.parent / "src" / "safari-runtime.js"
    runs = max(20, args.runs)
    power_source = detect_power_source()
    shell_pri = detect_shell_pri()
    warn_if_throttled(power_source, shell_pri)

    tasks: dict[str, dict[str, Any]] = {}
    results: dict[str, Any] = {
        "meta": {
            "runs": runs,
            "warmup_calls": 1,
            "power_source": power_source,
            "shell_pri": shell_pri,
            "chrome_app": portable_bench_path(CHROME_APP, env_dir),
            "chrome_ctl": portable_bench_path(chrome_bin, env_dir),
            "kitsuvo_version": kitsuvo_version(kitsuvo_bin) if kitsuvo_bin else None,
            "token_formula": "ceil(utf8_bytes / 4)",
            "wiki_url": None if args.skip_wiki else WIKI_URL,
            "wiki_loaded": False,
            "t5b_kitsuvo_note": "Kitsuvo uses browser_click(..., readiness='ack', settle_ms=0, output='changed') for zero-settle parity.",
        },
        "tasks": tasks,
    }

    with tempfile.TemporaryDirectory(prefix="bench-tail-") as td:
        bundle_bytes = bundle_react_app(env_dir, Path(td) / "app.bundle.js")
        srv, hport = start_react_server(bundle_bytes, title_prefix="React 19 Order Console", api_delay_s=0.04)
        cport = free_port()
        base_url = f"http://127.0.0.1:{hport}"
        tab_urls = [f"{base_url}/tab/{i}" for i in range(4)]

        ch = subprocess.Popen(
            [
                CHROME_APP, "--headless=new", "--disable-gpu",
                "--no-first-run", "--no-default-browser-check",
                f"--remote-debugging-port={cport}",
                f"--user-data-dir={td}/chrome-prof",
                tab_urls[0],
            ],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        pipe: PipeSession | None = None
        pw: PlaywrightWorker | None = None
        pup: PuppeteerWorker | None = None
        raw: RawCDPWorker | None = None
        bai: BrowserAIWorker | None = None
        kitsuvo: KitsuvoMCPClient | None = None

        try:
            wait_cdp_ready(cport)
            cbase = [chrome_bin, "--port", str(cport)]
            for u in tab_urls[1:]:
                subprocess.run(cbase + ["open", u, "--wait"], check=True, capture_output=True, text=True, timeout=15)
            for u in tab_urls:
                subprocess.run(
                    cbase + ["wait", u, "Boolean(document.getElementById('customer-name'))", "--timeout", "10"],
                    check=True, capture_output=True, text=True, timeout=15,
                )
            wiki_open = False
            if not args.skip_wiki:
                try:
                    p_w = subprocess.run(cbase + ["open", WIKI_URL, "--wait"], capture_output=True, text=True, timeout=30)
                    wiki_open = (p_w.returncode == 0)
                    if not wiki_open:
                        err = (p_w.stderr or p_w.stdout).strip() or f"exit {p_w.returncode}"
                        results["meta"]["wiki_error"] = err
                        print(f"wiki open error: {err}", file=sys.stderr)
                except subprocess.TimeoutExpired:
                    results["meta"]["wiki_error"] = "Wikipedia open timed out after 30s"
                    print(f"wiki open error: {results['meta']['wiki_error']}", file=sys.stderr)
            results["meta"]["wiki_loaded"] = wiki_open

            pipe = PipeSession(chrome_bin, cport)
            pipe.call(["status"])
            raw = RawCDPWorker(cport, runtime_js)
            pw = PlaywrightWorker(env_dir, cport)
            if has_puppeteer:
                pup = PuppeteerWorker(env_dir, cport)

            def reset_react() -> None:
                r = pipe.call(["click", tab_urls[0], "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                if r.get("exit") != 0 or "[unsettled]" in str(r.get("stdout", "")):
                    raise RuntimeError(f"reset failed: {r}")

            def _check_pipe(r: dict[str, Any], pred: Callable[[str], bool]) -> tuple[int, bool]:
                out = str(r.get("stdout", ""))
                return len(out.encode()), r.get("exit") == 0 and pred(out)

            def _check_worker(r: dict[str, Any], pred: Callable[[str], bool]) -> tuple[int, bool]:
                out = str(r.get("out", ""))
                return len(out.encode()), bool(r.get("ok")) and pred(out)

            # T0: eval("1") RTT floor
            t0_map: dict[str, Any] = {}
            tasks["T0_eval_rtt"] = t0_map
            t0_map["chrome_ctl_pipe"] = measure_warm(
                runs, 1,
                lambda _: pipe.call(["eval", tab_urls[0], "1"]),
                lambda _, r: (len(str(r.get("stdout", "")).strip().encode()), r.get("exit") == 0 and str(r.get("stdout", "")).strip() == "1"),
            )
            t0_map["raw_cdp"] = measure_warm(
                runs, 1,
                lambda _: raw.call({"op": "rtt", "needle": "/tab/0"}),
                lambda _, r: _check_worker(r, lambda o: o == "1"),
            )

            # T1: List tabs
            t1: dict[str, Any] = {}
            tasks["T1_tabs"] = t1
            _has_tabs = lambda o: all(f"/tab/{j}" in o for j in range(4)) and (not wiki_open or "wikipedia.org" in o)
            t1["chrome_ctl_pipe"] = measure_warm(runs, 1, lambda _: pipe.call(["tabs", "--compact"]), lambda _, r: _check_pipe(r, _has_tabs))
            t1["raw_cdp"] = measure_warm(runs, 1, lambda _: raw.call({"op": "tabs"}), lambda _, r: _check_worker(r, _has_tabs))
            if pup is not None:
                t1["puppeteer"] = measure_warm(runs, 1, lambda _: pup.call({"op": "tabs"}), lambda _, r: _check_worker(r, _has_tabs))
            t1["playwright"] = measure_warm(runs, 1, lambda _: pw.call({"op": "tabs"}), lambda _, r: _check_worker(r, _has_tabs))

            # T2: React 19 interactive snapshot
            t2: dict[str, Any] = {}
            tasks["T2_snap_react"] = t2
            reset_react()
            _has_react = lambda o: "Customer Name" in o and "Apply Async" in o and "Review SKU-1025" in o
            t2["chrome_ctl_pipe"] = measure_warm(
                runs, 1,
                lambda _: pipe.call(["snapshot", tab_urls[0], "--compact", "--interactive"]),
                lambda _, r: _check_pipe(r, _has_react),
            )
            t2["raw_cdp_same_js"] = measure_warm(
                runs, 1,
                lambda _: raw.call({"op": "same_js_snap", "needle": "/tab/0", "maxRefs": 150}),
                lambda _, r: _check_worker(r, _has_react),
            )
            if pup is not None:
                t2["puppeteer"] = measure_warm(
                    runs, 1,
                    lambda _: pup.call({"op": "snap_url", "needle": "/tab/0"}),
                    lambda _, r: _check_worker(r, _has_react),
                )
            t2["playwright"] = measure_warm(
                runs, 1,
                lambda _: pw.call({"op": "snap_url", "needle": "/tab/0"}),
                lambda _, r: _check_worker(r, _has_react),
            )

            # T3b: Capped 150-ref live Wikipedia snapshot
            if not args.skip_wiki:
                t3b: dict[str, Any] = {}
                tasks["T3b_wiki_150"] = t3b
                if not wiki_open:
                    t3b["chrome_ctl_pipe"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs, drop_first=False)
                    t3b["raw_cdp_same_js"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs, drop_first=False)
                else:
                    t3b["chrome_ctl_pipe"] = measure_warm(
                        runs, 1,
                        lambda _: pipe.call(["snapshot", "wikipedia.org", "--compact", "--interactive"]),
                        lambda _, r: _check_pipe(r, lambda o: WIKI_START_MARKER in o),
                    )
                    t3b["raw_cdp_same_js"] = measure_warm(
                        runs, 1,
                        lambda _: raw.call({"op": "same_js_snap", "needle": "wikipedia.org", "maxRefs": 150}),
                        lambda _, r: _check_worker(r, lambda o: WIKI_START_MARKER in o),
                    )

            # T5b: Synchronous click + compact diff (zero-settle)
            t5b: dict[str, Any] = {}
            tasks["T5b_sync_toggle_diff"] = t5b
            reset_react()
            pipe.call(["snapshot", tab_urls[0], "--compact", "--interactive"])

            def _cc_t5b_reset() -> None:
                reset_react()
                pipe.call(["snapshot", tab_urls[0], "--compact", "--interactive"])

            t5b["chrome_ctl_pipe"] = measure_warm(
                runs, 1,
                lambda _: pipe.call(["click", tab_urls[0], "#notify-switch", "--css", "--settle", "immediate", "--snapshot", "--compact", "--interactive", "--diff"]),
                lambda i, r: (
                    len(str(r.get("stdout", "")).encode()),
                    r.get("exit") == 0 and check_cctl_switch_state(str(r.get("stdout", "")), i % 2 == 0),
                ),
                post_warmup_fn=_cc_t5b_reset,
            )

            reset_react()
            raw.call({"op": "same_js_snap", "needle": "/tab/0", "maxRefs": 150})

            def _raw_t5b_reset() -> None:
                reset_react()
                raw.call({"op": "same_js_snap", "needle": "/tab/0", "maxRefs": 150})

            t5b["raw_cdp_same_js"] = measure_warm(
                runs, 2,
                lambda _: (
                    raw.call({"op": "same_js_click", "needle": "/tab/0", "selector": "#notify-switch"}),
                    raw.call({"op": "same_js_snap_diff", "needle": "/tab/0", "maxRefs": 150}),
                ),
                lambda i, pair: (
                    len((str(pair[0].get("out", "")) + str(pair[1].get("out", ""))).encode()),
                    bool(pair[0].get("ok")) and bool(pair[1].get("ok")) and check_cctl_switch_state(str(pair[1].get("out", "")), i % 2 == 0),
                ),
                post_warmup_fn=_raw_t5b_reset,
            )

            # T6: 4 tabs parallel
            t6: dict[str, Any] = {}
            tasks["T6_parallel_4tabs"] = t6
            t6["chrome_ctl_pipe"] = measure_warm(
                runs, 1,
                lambda _: pipe.call(["snapshot-all", "/tab/", "--compact", "--interactive"]),
                lambda _, r: _check_pipe(r, lambda o: o.count("React 19 Order Console") >= 4),
            )
            t6["raw_cdp_same_js"] = measure_warm(
                runs, 1,
                lambda _: raw.call({"op": "same_js_parallel_4", "needle": "/tab/"}),
                lambda _, r: (len(str(r.get("out", "")).encode()), bool(r.get("ok")) and r.get("count") == 4 and str(r.get("out", "")).count("React 19 Order Console") >= 4),
            )
            if pup is not None:
                t6["puppeteer"] = measure_warm(
                    runs, 1,
                    lambda _: pup.call({"op": "parallel_4", "needle": "/tab/"}),
                    lambda _, r: (len(str(r.get("out", "")).encode()), bool(r.get("ok")) and r.get("count") == 4 and str(r.get("out", "")).count("React 19 Order Console") >= 4),
                )
            t6["playwright"] = measure_warm(
                runs, 1,
                lambda _: pw.call({"op": "parallel_4", "needle": "/tab/"}),
                lambda _, r: (len(str(r.get("out", "")).encode()), bool(r.get("ok")) and r.get("count") == 4 and str(r.get("out", "")).count("React 19 Order Console") >= 4),
            )

            # Optional: browser-ai (Go + CDP)
            if has_bai:
                try:
                    bai = BrowserAIWorker(bai_bin, cport)
                    tasks["T0_eval_rtt"]["browser_ai"] = measure_warm(
                        runs, 1,
                        lambda _: bai.call({"op": "rtt", "needle": "/tab/0"}),
                        lambda _, r: _check_worker(r, lambda o: o == "1"),
                    )
                    tasks["T1_tabs"]["browser_ai"] = measure_warm(
                        runs, 1,
                        lambda _: bai.call({"op": "tabs"}),
                        lambda _, r: _check_worker(r, _has_tabs),
                    )
                    reset_react()
                    tasks["T2_snap_react"]["browser_ai"] = measure_warm(
                        runs, 1,
                        lambda _: bai.call({"op": "observe", "needle": "/tab/0"}),
                        lambda _, r: _check_worker(r, lambda o: "Customer Name" in o and "Apply Async" in o and "Live Alerts" in o),
                    )
                    tasks["T6_parallel_4tabs"]["browser_ai"] = measure_warm(
                        runs, 1,
                        lambda _: bai.call({"op": "parallel_4", "needle": "/tab/"}),
                        lambda _, r: (len(str(r.get("out", "")).encode()), bool(r.get("ok")) and r.get("count") == 4 and str(r.get("out", "")).count("React 19 Order Console") >= 4),
                    )
                except Exception as e:
                    results["meta"]["browser_ai_error"] = str(e)
                    print(f"browser-ai error: {e}", file=sys.stderr)
                    for tk in ("T0_eval_rtt", "T1_tabs", "T2_snap_react", "T6_parallel_4tabs"):
                        if tk in tasks and "browser_ai" not in tasks[tk]:
                            tasks[tk]["browser_ai"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs, drop_first=False)

            # Optional: Kitsuvo (pinned 0.2.40 native WebKit + stdio MCP)
            if has_kitsuvo and kitsuvo_bin:
                try:
                    kitsuvo = KitsuvoMCPClient(kitsuvo_bin, Path(td) / "kitsuvo-tail.log")
                    k_react_tabs = [kitsuvo.open_tab(u, wait_text="Customer Name", timeout_ms=15000) for u in tab_urls]
                    close_out, close_ok = kitsuvo.call_tool("browser_tabs", {"action": "close", "tab": 1})
                    if not close_ok:
                        raise RuntimeError(f"kitsuvo failed to close start tab 1: {close_out[:200]}")
                    if wiki_open:
                        kitsuvo.open_tab(WIKI_URL, wait_text=WIKI_END_MARKER, timeout_ms=30000)
                    k_tab0 = k_react_tabs[0]

                    tasks["T0_eval_rtt"]["kitsuvo"] = measure_warm(
                        runs, 1,
                        lambda _: kitsuvo.call_tool("browser_evaluate", {"tab": k_tab0, "expression": "1", "output": "none"}),
                        lambda _, pair: (len(pair[0].encode()), pair[1] and pair[0].strip() == "1"),
                    )
                    tasks["T1_tabs"]["kitsuvo"] = measure_warm(
                        runs, 1,
                        lambda _: kitsuvo.call_tool("browser_tabs", {"action": "list"}),
                        lambda _, pair: (len(pair[0].encode()), pair[1] and _has_tabs(pair[0])),
                    )

                    k_base_snap = ""

                    def _check_k_t2(_: int, pair: tuple[str, bool]) -> tuple[int, bool]:
                        nonlocal k_base_snap
                        out, is_ok = pair
                        passed = is_ok and _has_react(out)
                        if passed and not k_base_snap:
                            k_base_snap = out
                        return len(out.encode()), passed

                    tasks["T2_snap_react"]["kitsuvo"] = measure_warm(
                        runs, 1,
                        lambda _: kitsuvo.call_tool("browser_snapshot", {"tab": k_tab0, "output": "full"}),
                        _check_k_t2,
                    )

                    m_sw = re.search(r'switch "Live Alerts" \[ref=(e\d+)\]', k_base_snap)
                    m_rst = re.search(r'button "Reset" \[ref=(e\d+)\]', k_base_snap)
                    if not m_sw or not m_rst:
                        raise RuntimeError("kitsuvo switch/reset ref not found")
                    kr_sw = m_sw.group(1)
                    kr_rst = m_rst.group(1)

                    def _k_t5b_reset() -> None:
                        kitsuvo.call_tool("browser_click", {"tab": k_tab0, "ref": kr_rst, "output": "none"})
                        kitsuvo.call_tool("browser_snapshot", {"tab": k_tab0, "output": "full"})

                    tasks["T5b_sync_toggle_diff"]["kitsuvo"] = measure_warm(
                        runs, 1,
                        lambda _: kitsuvo.call_tool(
                            "browser_click",
                            {"tab": k_tab0, "ref": kr_sw, "output": "changed", "readiness": "ack", "settle_ms": 0},
                        ),
                        lambda i, pair: (len(pair[0].encode()), pair[1] and check_kitsuvo_switch_state(pair[0], i % 2 == 0)),
                        post_warmup_fn=_k_t5b_reset,
                    )

                    def _check_k_t6(_: int, outs: list[tuple[str, bool]]) -> tuple[int, bool]:
                        joined = "\n".join(txt for txt, _ in outs)
                        return len(joined.encode()), len(outs) == 4 and all(k and "React 19 Order Console" in txt for txt, k in outs)

                    tasks["T6_parallel_4tabs"]["kitsuvo"] = measure_warm(
                        runs, 4,
                        lambda _: kitsuvo.call_tools_pipelined([("browser_snapshot", {"tab": t, "output": "full"}) for t in k_react_tabs]),
                        _check_k_t6,
                    )
                except Exception as e:
                    results["meta"]["kitsuvo_error"] = str(e)
                    print(f"kitsuvo error: {e}", file=sys.stderr)
                    for tk, tc in (
                        ("T0_eval_rtt", 1),
                        ("T1_tabs", 1),
                        ("T2_snap_react", 1),
                        ("T5b_sync_toggle_diff", 1),
                        ("T6_parallel_4tabs", 4),
                    ):
                        if tk in tasks and "kitsuvo" not in tasks[tk]:
                            tasks[tk]["kitsuvo"] = summarize([0.0] * runs, [0] * runs, tc, 0, runs, drop_first=False)

        finally:
            for obj in (pipe, pw, pup, raw, bai, kitsuvo):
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
            try:
                srv.shutdown()
            except Exception:
                pass

    print(f"=== {runs}-REPETITION TAIL-LATENCY BENCHMARK ({results['meta']['power_source']}) ===")
    header = f"{'Task':<22} {'Tool':<18} {'p50ms':>7} {'95% CI':>15} {'p95ms':>7} {'p99ms':>7} {'p99.9':>7} {'maxms':>7} {'~tok':>7} {'OK':>10}"
    print(header)
    print("-" * len(header))
    for tname, tmap in results["tasks"].items():
        for tool in TAIL_TOOLS_ORDER:
            if tool not in tmap:
                continue
            m = tmap[tool]
            ci = f"[{m['p50_ci95_lo_ms']:.2f},{m['p50_ci95_hi_ms']:.2f}]"
            print(
                f"{tname:<22} {tool:<18} {m['p50_ms']:7.2f} {ci:>15} "
                f"{m['p95_ms']:7.2f} {m['p99_ms']:7.2f} {m['p999_ms']:7.2f} {m['max_ms']:7.2f} "
                f"{m['tokens_est']:7d} {m['ok']:4d}/{m['runs']:<4d}"
            )
        print()

    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

    failed: list[str] = []
    for tname, tmap in results["tasks"].items():
        for tool, m in tmap.items():
            if m["ok"] != m["runs"]:
                failed.append(f"{tname} {tool} ok={m['ok']}/{m['runs']}")
    if failed:
        for fc in failed:
            print(f"FAIL: {fc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
