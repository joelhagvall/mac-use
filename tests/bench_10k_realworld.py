#!/usr/bin/env python3
"""10,000-workflow real-world reliability & stress benchmark for mac-use.

Executes 10,000 real, functionally-verified browser workflows across:
  1. live_react_todomvc         - Real live public React TodoMVC SPAs
                                  (demo.playwright.dev/todomvc & todomvc.com/examples/react/dist)
  2. live_public_websites       - Real live public websites (react.dev, httpbin.org/forms/post,
                                  en.wikipedia.org/wiki/WebAssembly, news.ycombinator.com)
  3. react19_complex_form       - Real bundled React 19.3.1 controlled form + conditional fields
                                  (plan=enterprise reveals #po-number) + chunked streaming fetch
  4. react19_slow_network_3g    - Real React 19.3.1 under real CDP Network.emulateNetworkConditions
                                  (Fast 3G: 120ms RTT, 1.5 Mbps down, 750 Kbps up) + jittery API
  5. react19_multistep_wizard   - Real React 19.3.1 3-step wizard with async validation,
                                  validation-error recovery, and final async submission
  6. react19_portal_and_search  - Real React 19.3.1 debounced search + ReactDOM.createPortal modal
  7. react19_polling_loop       - Real React 19.3.1 with active 45ms background setTimeout polling
  8. react19_parallel_4tabs     - 4-tab pthread-parallel React 19 form+submit+diff via `parallel`

Respects live public servers: live public pages are loaded once per worker tab (never
hammering external hosts), while client-side React interactions and local React 19 +
CDP-throttled workloads carry the full 10,000-workflow volume.

Exits 0 iff overall success rate >= --min-success (default 99.9%).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import subprocess
import sys
import tempfile
import time
from collections import defaultdict
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
from _bench_common import (  # noqa: E402
    CHROME_APP,
    PipeSession,
    bundle_react_app,
    discover_bench_env,
    est_tokens,
    find_chrome_ctl,
    free_port,
    pct,
    rss_kb,
    start_react_server,
    wait_cdp_ready,
)

LIVE_TODO_URLS = [
    "https://demo.playwright.dev/todomvc/",
    "https://todomvc.com/examples/react/dist/",
]
LIVE_PUBLIC_SITES = [
    # (tag, url, snapshot_ref_marker_not_in_url, read_text_marker_not_in_url)
    ("react_dev", "https://react.dev/", "Learn React", "Learn React"),
    ("httpbin_form", "https://httpbin.org/forms/post", "Customer name", "Customer name"),
    ("wiki_wasm", "https://en.wikipedia.org/wiki/WebAssembly", "Jump to content", "binary"),
    ("hackernews", "https://news.ycombinator.com/", "comments", "points"),
]


class SlowNetworkHolder:
    """Holds a real Chrome CDP Network.emulateNetworkConditions session (Fast 3G) open on an exact target tab."""

    SCRIPT = r"""
import { createRequire } from 'module';
const require = createRequire(import.meta.url);
const { chromium } = require(process.argv[1]);
const cdpUrl = process.argv[2];
const targetSubstr = process.argv[3];
const latencyMs = Number(process.argv[4]);
const downBps = Number(process.argv[5]);
const upBps = Number(process.argv[6]);

const browser = await chromium.connectOverCDP(cdpUrl);
const pages = browser.contexts().flatMap(c => c.pages());
const page = pages.find(p => p.url().includes(targetSubstr));
if (!page) {
  console.log(JSON.stringify({ ok: false, error: `target tab not found: ${targetSubstr}`, urls: pages.map(p => p.url()) }));
  await browser.close();
  process.exit(1);
}
const client = await page.context().newCDPSession(page);
await client.send('Network.enable');
await client.send('Network.emulateNetworkConditions', {
  offline: false,
  latency: latencyMs,
  downloadThroughput: downBps,
  uploadThroughput: upBps,
});
client.on('close', () => process.exit(2));
page.on('close', () => process.exit(2));
browser.on('disconnected', () => process.exit(2));
console.log(JSON.stringify({ ok: true, url: page.url(), latencyMs, downBps, upBps }));
process.stdin.resume();
process.stdin.on('end', async () => {
  try { await client.detach(); } catch {}
  try { await browser.close(); } catch {}
  process.exit(0);
});
"""

    def __init__(self, env_dir: Path, port: int, target_substr: str, latency_ms: int = 120, down_bps: int = 187500, up_bps: int = 93750):
        pw_entry = str((env_dir / "node_modules" / "playwright-core").resolve())
        self.proc = subprocess.Popen(
            ["node", "--input-type=module", "-e", self.SCRIPT, pw_entry, f"http://127.0.0.1:{port}",
             target_substr, str(latency_ms), str(down_bps), str(up_bps)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"SlowNetworkHolder failed: {err}")
        info = json.loads(line)
        if not info.get("ok") or target_substr not in str(info.get("url", "")):
            raise RuntimeError(f"SlowNetworkHolder target mismatch: {info}")

    def alive(self) -> bool:
        return self.proc.poll() is None

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


def split_even(total: int, buckets: int) -> list[int]:
    q, r = divmod(total, buckets)
    return [q + (1 if i < r else 0) for i in range(buckets)]


def run_worker_group(
    worker_name: str,
    chrome_bin: str,
    env_dir: Path,
    base_url: str,
    tasks: list[tuple[str, int]],
    skip_live: bool,
) -> dict[str, Any]:
    """Run an isolated Chrome instance + chrome-ctl pipe executing its assigned categories."""
    cport = free_port()
    rec_lat: dict[str, list[float]] = defaultdict(list)
    rec_tok: dict[str, list[int]] = defaultdict(list)
    rec_ok: dict[str, int] = defaultdict(int)
    rec_tot: dict[str, int] = defaultdict(int)
    failures: list[str] = []
    live_status: dict[str, str] = {}
    rss_start = 0
    rss_end = 0

    with tempfile.TemporaryDirectory(prefix=f"bench10k-{worker_name}-") as td:
        init_url = f"{base_url}/tab/{worker_name}-0"
        ch = subprocess.Popen(
            [
                CHROME_APP, "--headless=new", "--disable-gpu",
                "--no-first-run", "--no-default-browser-check",
                f"--remote-debugging-port={cport}",
                f"--user-data-dir={td}/prof",
                init_url,
            ],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        pipe: PipeSession | None = None
        slow_net: SlowNetworkHolder | None = None
        try:
            wait_cdp_ready(cport)
            pipe = PipeSession(chrome_bin, cport)
            r_w = pipe.call(["wait", init_url, "Boolean(document.getElementById('customer-name'))", "--timeout", "15"])
            if r_w.get("exit") != 0:
                raise RuntimeError(f"worker {worker_name} init wait failed: {r_w}")
            rss_start = rss_kb(pipe.pid())

            def record(cat: str, dt_ms: float, tok: int, ok: bool, detail: str = "") -> None:
                rec_tot[cat] += 1
                rec_lat[cat].append(dt_ms)
                rec_tok[cat].append(tok)
                if ok:
                    rec_ok[cat] += 1
                elif len(failures) < 25:
                    failures.append(f"{cat}[{rec_tot[cat]}]: {detail[:220]}")

            for cat, count in tasks:
                if count <= 0:
                    continue

                if cat == "live_react_todomvc":
                    if skip_live:
                        continue
                    # Pre-allocate planned share per live TodoMVC site so unreachable sites fail explicitly (never silently dropped)
                    shares = split_even(count, len(LIVE_TODO_URLS))
                    opened_urls: list[str] = []
                    for lu, site_n in zip(LIVE_TODO_URLS, shares):
                        if site_n <= 0:
                            continue
                        r_o = pipe.call(["open", lu, "--wait"])
                        r_wt = pipe.call(["wait", lu, "Boolean(document.querySelector('.new-todo'))", "--timeout", "15"]) if r_o.get("exit") == 0 else {"exit": 2}
                        if r_o.get("exit") != 0 or r_wt.get("exit") != 0:
                            live_status[lu] = "unreachable"
                            for _ in range(site_n):
                                record(cat, 0.0, 0, False, f"site unreachable: {lu}")
                            continue
                        live_status[lu] = "ok"
                        opened_urls.append(lu)
                        pipe.call(["snapshot", lu, "--compact"])
                        for k in range(site_n):
                            t0 = time.perf_counter()
                            tok = 0
                            todo_label = f"Task {worker_name}-{k}"
                            # 1. Add unique todo via controlled React input + Enter; verify text appears in compact diff
                            steps = [
                                {"op": "fill", "values": {"css:.new-todo": todo_label}},
                                {"op": "press", "key": "Enter", "selector": ".new-todo"},
                            ]
                            r1 = pipe.call(["batch", lu, json.dumps(steps), "--snapshot", "--compact", "--diff"])
                            out1 = str(r1.get("stdout", ""))
                            tok += est_tokens(out1)
                            add_ok = (r1.get("exit") == 0 and "[unsettled]" not in out1 and todo_label in out1)

                            # 2. Toggle the newly added todo (last li) and verify count drops to 0 items left
                            r2 = pipe.call(["click", lu, ".todo-list li:last-child .toggle", "--css", "--snapshot", "--compact", "--diff"])
                            out2 = str(r2.get("stdout", ""))
                            tok += est_tokens(out2)
                            tog_ok = (r2.get("exit") == 0 and "[unsettled]" not in out2 and "0 items left" in out2)

                            # 3. Every 4th item on THIS site (or final item), clear completed and verify DOM is empty & label gone
                            clr_ok = True
                            if (k % 4 == 3) or (k == site_n - 1):
                                r3 = pipe.call(["click", lu, ".clear-completed", "--css", "--snapshot", "--compact", "--diff"])
                                out3 = str(r3.get("stdout", ""))
                                tok += est_tokens(out3)
                                r_cnt = pipe.call(["eval", lu, "document.querySelectorAll('.todo-list li').length"])
                                clr_ok = (
                                    r3.get("exit") == 0
                                    and "[unsettled]" not in out3
                                    and todo_label not in out3
                                    and str(r_cnt.get("stdout", "")).strip() == "0"
                                )
                            dt = (time.perf_counter() - t0) * 1000.0
                            record(
                                cat, dt, tok,
                                add_ok and tog_ok and clr_ok,
                                f"lu={lu} k={k} add={add_ok} tog={tog_ok} clr={clr_ok} o1={out1[:70]!r} o2={out2[:70]!r}",
                            )
                    for lu in opened_urls:
                        pipe.call(["close", lu])

                elif cat == "live_public_websites":
                    if skip_live:
                        continue
                    # Pre-allocate planned count per live website so unreachable sites are reported as failures
                    shares = split_even(count, len(LIVE_PUBLIC_SITES))
                    opened_pub: list[str] = []
                    for (tag, u, snap_marker, read_marker), site_n in zip(LIVE_PUBLIC_SITES, shares):
                        if site_n <= 0:
                            continue
                        r_o = pipe.call(["open", u, "--wait"])
                        if r_o.get("exit") != 0:
                            live_status[tag] = "unreachable"
                            for _ in range(site_n):
                                record(cat, 0.0, 0, False, f"site unreachable: {tag} ({u})")
                            continue
                        live_status[tag] = "ok"
                        opened_pub.append(u)
                        pipe.call(["snapshot", u, "--compact", "--interactive"])
                        for i in range(site_n):
                            t0 = time.perf_counter()
                            tok = 0
                            if tag == "httpbin_form":
                                steps = [
                                    {"op": "fill", "values": {
                                        "custname": f"Joel {i}",
                                        "custtel": "070-1234567",
                                        "custemail": f"j{i}@example.se",
                                        "comments": f"Bench delivery {i}",
                                    }, "checks": ["css:input[name='size'][value='medium']", "css:input[name='topping'][value='cheese']"]},
                                ]
                                r = pipe.call(["batch", u, json.dumps(steps), "--snapshot", "--compact", "--diff", "--interactive"])
                                out = str(r.get("stdout", ""))
                                tok += est_tokens(out)
                                ref_body = "\n".join(out.splitlines()[1:])
                                ok = (r.get("exit") == 0 and "[unsettled]" not in out and f"Joel {i}" in ref_body)
                                err = f"httpbin exit={r.get('exit')} out={out[:120]}"
                            else:
                                cmd = "snapshot" if (i % 2 == 0) else "read"
                                cargs = [cmd, u, "--compact", "--interactive"] if cmd == "snapshot" else [cmd, u, "--max", "1200"]
                                r = pipe.call(cargs)
                                out = str(r.get("stdout", ""))
                                tok += est_tokens(out)
                                if cmd == "snapshot":
                                    ref_body = "\n".join(out.splitlines()[1:])
                                    ok = (r.get("exit") == 0 and snap_marker.lower() in ref_body.lower())
                                    err = f"{tag} snapshot exit={r.get('exit')} missing={snap_marker}"
                                else:
                                    try:
                                        text_val = str(json.loads(out).get("text", ""))
                                    except Exception:
                                        text_val = ""
                                    ok = (r.get("exit") == 0 and read_marker.lower() in text_val.lower())
                                    err = f"{tag} read exit={r.get('exit')} missing={read_marker}"
                            dt = (time.perf_counter() - t0) * 1000.0
                            record(cat, dt, tok, ok, err)
                    for u in opened_pub:
                        pipe.call(["close", u])

                elif cat == "react19_complex_form":
                    u = init_url
                    pipe.call(["click", u, "#nav-form", "--css", "--snapshot", "--compact", "--interactive"])
                    for i in range(count):
                        pipe.call(["click", u, "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                        t0 = time.perf_counter()
                        steps = [
                            {"op": "fill", "values": {
                                "customer-name": f"Enterprise {i}",
                                "customer-email": f"ent{i}@corp.se",
                                "plan-select": "enterprise",
                                "order-notes": f"PO batch {i}",
                            }, "checks": ["ship-express", "agree-terms"]},
                            {"op": "fill", "values": {"po-number": f"PO-{10000 + i}"}},
                            {"op": "click", "selector": "#apply-async", "css": True},
                        ]
                        r = pipe.call(["batch", u, json.dumps(steps), "--snapshot", "--compact", "--diff", "--interactive"])
                        dt = (time.perf_counter() - t0) * 1000.0
                        out = str(r.get("stdout", ""))
                        ok = (r.get("exit") == 0 and "[unsettled]" not in out and "Review ORD-" in out and f"PO-{10000 + i}" in out)
                        record(cat, dt, est_tokens(out), ok, f"exit={r.get('exit')} out={out[:160]} err={r.get('stderr','')}")

                elif cat == "react19_slow_network_3g":
                    slow_url = f"{base_url}/slow/{worker_name}"
                    r_o = pipe.call(["open", slow_url, "--wait"])
                    assert r_o.get("exit") == 0, r_o
                    pipe.call(["wait", slow_url, "Boolean(document.getElementById('customer-name'))", "--timeout", "15"])
                    slow_net = SlowNetworkHolder(env_dir, cport, f"/slow/{worker_name}", latency_ms=120, down_bps=187500, up_bps=93750)
                    pipe.call(["snapshot", slow_url, "--compact", "--interactive"])
                    for i in range(count):
                        if not slow_net.alive():
                            record(cat, 0.0, 0, False, "CDP SlowNetworkHolder detached")
                            continue
                        pipe.call(["click", slow_url, "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                        t0 = time.perf_counter()
                        steps = [
                            {"op": "fill", "values": {
                                "customer-name": f"Slow3G {i}",
                                "customer-email": f"s3g{i}@mobile.se",
                                "plan-select": "pro",
                                "order-notes": "Fast 3G throttled",
                            }, "checks": ["ship-express", "agree-terms"]},
                            {"op": "click", "selector": "#apply-async", "css": True},
                        ]
                        r = pipe.call(["batch", slow_url, json.dumps(steps), "--snapshot", "--compact", "--diff", "--interactive"])
                        dt = (time.perf_counter() - t0) * 1000.0
                        out = str(r.get("stdout", ""))
                        ok = (slow_net.alive() and r.get("exit") == 0 and "[unsettled]" not in out and "Review ORD-" in out)
                        record(cat, dt, est_tokens(out), ok, f"exit={r.get('exit')} alive={slow_net.alive()} out={out[:160]}")
                    slow_net.close()
                    slow_net = None
                    pipe.call(["close", slow_url])

                elif cat == "react19_multistep_wizard":
                    u = init_url
                    pipe.call(["click", u, "#nav-wizard", "--css", "--snapshot", "--compact", "--interactive"])
                    for i in range(count):
                        pipe.call(["click", u, "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                        t0 = time.perf_counter()
                        tok = 0
                        rb_ok = True
                        rb_detail = ""
                        if i % 5 == 0:
                            s_bad = [
                                {"op": "fill", "values": {"wiz-name": f"Wiz {i}", "wiz-email": "taken@corp.se"}},
                                {"op": "click", "selector": "#wiz-next-1", "css": True},
                            ]
                            rb = pipe.call(["batch", u, json.dumps(s_bad), "--snapshot", "--compact", "--diff"])
                            rb_out = str(rb.get("stdout", ""))
                            tok += est_tokens(rb_out)
                            rb_ok = (rb.get("exit") == 0 and "[unsettled]" not in rb_out and "email-taken" in rb_out)
                            rb_detail = f"rb_exit={rb.get('exit')} rb_out={rb_out[:80]!r}"
                        s1 = [
                            {"op": "fill", "values": {"wiz-name": f"Wiz {i}", "wiz-email": f"wiz{i}@corp.se"}},
                            {"op": "click", "selector": "#wiz-next-1", "css": True},
                        ]
                        r1 = pipe.call(["batch", u, json.dumps(s1), "--snapshot", "--compact", "--diff", "--interactive"])
                        out1 = str(r1.get("stdout", ""))
                        tok += est_tokens(out1)
                        s2 = [
                            {"op": "fill", "values": {"wiz-tier": "scale", "wiz-notes": f"Team {i}"}},
                            {"op": "click", "selector": "#wiz-next-2", "css": True},
                        ]
                        r2 = pipe.call(["batch", u, json.dumps(s2), "--snapshot", "--compact", "--diff", "--interactive"])
                        out2 = str(r2.get("stdout", ""))
                        tok += est_tokens(out2)
                        s3 = [
                            {"op": "fill", "values": {}, "checks": ["wiz-agree"]},
                            {"op": "click", "selector": "#wiz-finish", "css": True, "allowSubmit": True},
                        ]
                        r3 = pipe.call(["batch", u, json.dumps(s3), "--allow-submit", "--snapshot", "--compact", "--diff"])
                        out3 = str(r3.get("stdout", ""))
                        tok += est_tokens(out3)
                        dt = (time.perf_counter() - t0) * 1000.0
                        ok = (
                            rb_ok
                            and r1.get("exit") == 0 and "[unsettled]" not in out1
                            and r2.get("exit") == 0 and "[unsettled]" not in out2
                            and r3.get("exit") == 0 and "[unsettled]" not in out3 and "wiz:WIZ-" in out3
                        )
                        record(cat, dt, tok, ok, f"rb_ok={rb_ok} {rb_detail} exits={(r1.get('exit'), r2.get('exit'), r3.get('exit'))} out3={out3[:120]}")

                elif cat == "react19_portal_and_search":
                    u = init_url
                    pipe.call(["click", u, "#nav-table", "--css", "--snapshot", "--compact", "--interactive"])
                    queries = ("compute", "storage", "network")
                    for i in range(count):
                        q = queries[i % len(queries)]
                        t0 = time.perf_counter()
                        tok = 0
                        r1 = pipe.call(["fill", u, json.dumps({"table-search": q}), "--snapshot", "--compact", "--diff", "--interactive"])
                        out1 = str(r1.get("stdout", ""))
                        tok += est_tokens(out1)
                        row_id = 1 if q == "compute" else (2 if q == "storage" else 3)
                        r2 = pipe.call(["click", u, f"#tbl-review-{row_id}", "--css", "--snapshot", "--compact", "--diff", "--interactive"])
                        out2 = str(r2.get("stdout", ""))
                        tok += est_tokens(out2)
                        r3 = pipe.call(["click", u, "#modal-confirm", "--css", "--allow-submit", "--snapshot", "--compact", "--diff"])
                        out3 = str(r3.get("stdout", ""))
                        tok += est_tokens(out3)
                        dt = (time.perf_counter() - t0) * 1000.0
                        ok = (
                            r1.get("exit") == 0 and "[unsettled]" not in out1
                            and r2.get("exit") == 0 and "[unsettled]" not in out2 and "Confirm Approval" in out2
                            and r3.get("exit") == 0 and "[unsettled]" not in out3 and f"approved:{row_id}:approved" in out3
                        )
                        record(cat, dt, tok, ok, f"q={q} exits={(r1.get('exit'), r2.get('exit'), r3.get('exit'))} out2={out2[:80]} out3={out3[:80]}")

                elif cat == "react19_polling_loop":
                    u = init_url
                    pipe.call(["click", u, "#nav-form", "--css", "--snapshot", "--compact", "--interactive"])
                    pipe.call(["click", u, "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                    r_p0 = pipe.call(["eval", u, "Number(document.getElementById('meta-counts')?.dataset?.polls || 0)"])
                    polls_before = int(str(r_p0.get("stdout", "0")).strip() or "0")
                    r_on = pipe.call(["click", u, "#toggle-poll", "--css", "--snapshot", "--compact", "--interactive"])
                    poll_started = (r_on.get("exit") == 0 and "[unsettled]" not in str(r_on.get("stdout", "")) and "Stop Poll" in str(r_on.get("stdout", "")))
                    time.sleep(0.12)
                    r_p1 = pipe.call(["eval", u, "Number(document.getElementById('meta-counts')?.dataset?.polls || 0)"])
                    polls_mid = int(str(r_p1.get("stdout", "0")).strip() or "0")
                    poll_active = poll_started and (polls_mid > polls_before)
                    for i in range(count):
                        exp_on = (i % 2 == 0)
                        want_box = "[x]" if exp_on else "[ ]"
                        t0 = time.perf_counter()
                        r = pipe.call(["click", u, "#notify-switch", "--css", "--snapshot", "--compact", "--diff", "--interactive"])
                        dt = (time.perf_counter() - t0) * 1000.0
                        out = str(r.get("stdout", ""))
                        sw_ok = any("#notify-switch" in ln and want_box in ln for ln in out.splitlines())
                        ok = (poll_active and r.get("exit") == 0 and "[unsettled]" not in out and sw_ok and dt < 1200.0)
                        record(cat, dt, est_tokens(out), ok, f"poll_active={poll_active} dt={dt:.1f}ms exit={r.get('exit')} out={out[:120]}")
                    r_p2 = pipe.call(["eval", u, "Number(document.getElementById('meta-counts')?.dataset?.polls || 0)"])
                    polls_after = int(str(r_p2.get("stdout", "0")).strip() or "0")
                    if polls_after <= polls_mid and count > 0:
                        failures.append(f"{cat}: polling did not advance during loop ({polls_mid} -> {polls_after})")
                        rec_ok[cat] = 0
                    pipe.call(["click", u, "#toggle-poll", "--css", "--snapshot", "--compact", "--interactive"])

                elif cat == "react19_parallel_4tabs":
                    ptabs = [f"{base_url}/tab/{worker_name}-p{k}" for k in range(4)]
                    for pu in ptabs:
                        r_o = pipe.call(["open", pu, "--wait"])
                        assert r_o.get("exit") == 0, r_o
                        pipe.call(["wait", pu, "Boolean(document.getElementById('customer-name'))", "--timeout", "15"])
                        pipe.call(["snapshot", pu, "--compact", "--interactive"])
                    for i in range(count):
                        resets = [{"op": "click", "target": pu, "selector": "#reset-app", "css": True} for pu in ptabs]
                        pipe.call(["parallel", json.dumps(resets)])
                        t0 = time.perf_counter()
                        jobs = [
                            {
                                "op": "batch",
                                "target": pu,
                                "steps": [
                                    {"op": "fill", "values": {
                                        "customer-name": f"Par-{i}-{k}",
                                        "customer-email": f"p{i}_{k}@test.se",
                                        "plan-select": "pro",
                                    }, "checks": ["ship-express", "agree-terms"]},
                                    {"op": "click", "selector": "#apply-async", "css": True},
                                ],
                                "snapshot": True,
                                "compact": True,
                                "diff": True,
                                "interactive": True,
                            }
                            for k, pu in enumerate(ptabs)
                        ]
                        r = pipe.call(["parallel", json.dumps(jobs)])
                        dt = (time.perf_counter() - t0) * 1000.0
                        out = str(r.get("stdout", ""))
                        ok = False
                        if r.get("exit") == 0:
                            try:
                                obj = json.loads(out)
                                res_list = obj.get("results", [])
                                ok = (
                                    obj.get("ok") is True
                                    and len(res_list) == 4
                                    and all(
                                        x.get("ok") is True
                                        and x.get("settled") is True
                                        and "Review ORD-" in str(x.get("snapshot", {}).get("compact", ""))
                                        for x in res_list
                                    )
                                )
                            except Exception:
                                ok = False
                        record(cat, dt, est_tokens(out), ok, f"exit={r.get('exit')} out={out[:180]}")
                    for pu in ptabs:
                        pipe.call(["close", pu])

            rss_end = rss_kb(pipe.pid())
        finally:
            if slow_net:
                slow_net.close()
            if pipe:
                pipe.close()
            try:
                ch.terminate()
                ch.wait(timeout=5)
            except Exception:
                try:
                    ch.kill()
                except Exception:
                    pass

    return {
        "worker": worker_name,
        "lat": dict(rec_lat),
        "tok": dict(rec_tok),
        "ok": dict(rec_ok),
        "tot": dict(rec_tot),
        "failures": failures,
        "live_status": live_status,
        "rss_start_kb": rss_start,
        "rss_end_kb": rss_end,
    }


def allocate_counts(total: int, skip_live: bool) -> dict[str, int]:
    if skip_live:
        weights = [
            ("react19_complex_form", 0.24),
            ("react19_slow_network_3g", 0.20),
            ("react19_multistep_wizard", 0.18),
            ("react19_portal_and_search", 0.16),
            ("react19_polling_loop", 0.11),
            ("react19_parallel_4tabs", 0.11),
        ]
    else:
        weights = [
            ("live_react_todomvc", 0.10),
            ("live_public_websites", 0.02),
            ("react19_complex_form", 0.20),
            ("react19_slow_network_3g", 0.18),
            ("react19_multistep_wizard", 0.16),
            ("react19_portal_and_search", 0.14),
            ("react19_polling_loop", 0.10),
            ("react19_parallel_4tabs", 0.10),
        ]
    counts: dict[str, int] = {}
    rem = total
    for idx, (cat, w) in enumerate(weights):
        n = rem if idx == len(weights) - 1 else max(1, int(round(total * w)))
        n = min(n, rem)
        counts[cat] = n
        rem -= n
    return counts


def main() -> int:
    ap = argparse.ArgumentParser(description="10,000-workflow real-world React 19 + slow-network + live-web reliability benchmark")
    ap.add_argument("--workflows", type=int, default=10000, help="Total end-to-end workflows (default 10000)")
    ap.add_argument("--workers", type=int, default=4, help="Parallel Chrome worker processes (default 4)")
    ap.add_argument("--bench-env", type=str, default="", help="Path to npm dir containing react, react-dom, playwright-core")
    ap.add_argument("--skip-live", action="store_true", help="Skip live public internet categories (offline mode)")
    ap.add_argument("--min-success", type=float, default=99.9, help="Minimum overall success rate percentage (default 99.9)")
    ap.add_argument("--json-out", type=str, default="", help="Optional path to write JSON report")
    args = ap.parse_args()

    if not os.path.exists(CHROME_APP):
        print(f"ERROR: Google Chrome not found at {CHROME_APP}", file=sys.stderr)
        return 2
    chrome_bin = find_chrome_ctl()
    env_dir = discover_bench_env(args.bench_env, required_pkg="react")
    counts = allocate_counts(args.workflows, args.skip_live)
    n_workers = max(1, min(8, args.workers))

    shards: list[list[tuple[str, int]]] = [[] for _ in range(n_workers)]
    for cat, n in counts.items():
        if cat == "live_public_websites":
            shards[0].append((cat, n))
            continue
        base_q, rem = divmod(n, n_workers)
        for wi in range(n_workers):
            c = base_q + (1 if wi < rem else 0)
            if c > 0:
                shards[wi].append((cat, c))

    t_wall0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix="bench10k-srv-") as td:
        bundle_bytes = bundle_react_app(env_dir, Path(td) / "app.bundle.js")
        srv, hport = start_react_server(bundle_bytes, title_prefix="React 19 Console", api_delay_s=0.04, jitter_orders=True)
        base_url = f"http://127.0.0.1:{hport}"
        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=n_workers) as pool:
                futs = [
                    pool.submit(run_worker_group, f"w{wi}", chrome_bin, env_dir, base_url, shards[wi], args.skip_live)
                    for wi in range(n_workers)
                ]
                worker_results = [f.result() for f in futs]
        finally:
            srv.shutdown()
    wall_s = time.perf_counter() - t_wall0

    all_lat: dict[str, list[float]] = defaultdict(list)
    all_tok: dict[str, list[int]] = defaultdict(list)
    all_ok: dict[str, int] = defaultdict(int)
    all_tot: dict[str, int] = defaultdict(int)
    all_failures: list[str] = []
    live_sites_status: dict[str, str] = {}
    rss_report: dict[str, dict[str, int]] = {}
    for wr in worker_results:
        for cat, lats in wr["lat"].items():
            all_lat[cat].extend(lats)
        for cat, toks in wr["tok"].items():
            all_tok[cat].extend(toks)
        for cat, k in wr["ok"].items():
            all_ok[cat] += k
        for cat, n in wr["tot"].items():
            all_tot[cat] += n
        all_failures.extend(wr["failures"])
        for sk, sv in wr.get("live_status", {}).items():
            if live_sites_status.get(sk) != "unreachable":
                live_sites_status[sk] = sv
        rss_report[wr["worker"]] = {
            "start_kb": wr["rss_start_kb"],
            "end_kb": wr["rss_end_kb"],
            "delta_kb": wr["rss_end_kb"] - wr["rss_start_kb"],
        }

    overall_lats = [x for v in all_lat.values() for x in v]
    overall_toks = [x for v in all_tok.values() for x in v]
    total_n = sum(all_tot.values())
    total_ok = sum(all_ok.values())
    overall_rate = (100.0 * total_ok / total_n) if total_n else 0.0

    cat_summary: dict[str, Any] = {}
    print(f"=== REAL-WORLD RELIABILITY BENCHMARK ({total_n} workflows in {wall_s:.2f}s, {total_n / max(0.01, wall_s):.1f} wf/s, {n_workers} workers) ===")
    print(f"{'Category':<28} {'N':>6} {'OK%':>8} {'p50':>7} {'p95':>7} {'p99':>7} {'max':>8} {'p50tok':>7}")
    for cat in counts:
        n = all_tot.get(cat, 0)
        if n == 0:
            continue
        k = all_ok.get(cat, 0)
        rate = 100.0 * k / n
        lats = all_lat[cat]
        toks = all_tok[cat]
        row = {
            "n": n,
            "ok": k,
            "success_pct": round(rate, 2),
            "p50_ms": round(pct(lats, 50), 2),
            "p95_ms": round(pct(lats, 95), 2),
            "p99_ms": round(pct(lats, 99), 2),
            "max_ms": round(max(lats) if lats else 0.0, 2),
            "p50_tokens": int(pct([float(x) for x in toks], 50)) if toks else 0,
        }
        cat_summary[cat] = row
        print(f"{cat:<28} {n:6d} {rate:7.2f}% {row['p50_ms']:7.2f} {row['p95_ms']:7.2f} {row['p99_ms']:7.2f} {row['max_ms']:8.2f} {row['p50_tokens']:7d}")

    print("-" * 86)
    ov_p50 = round(pct(overall_lats, 50), 2)
    ov_p95 = round(pct(overall_lats, 95), 2)
    ov_p99 = round(pct(overall_lats, 99), 2)
    ov_max = round(max(overall_lats) if overall_lats else 0.0, 2)
    ov_tok = int(pct([float(x) for x in overall_toks], 50)) if overall_toks else 0
    print(f"{'OVERALL':<28} {total_n:6d} {overall_rate:7.2f}% {ov_p50:7.2f} {ov_p95:7.2f} {ov_p99:7.2f} {ov_max:8.2f} {ov_tok:7d}")

    print("\n=== PIPE RSS STABILITY (KB) ===")
    for wname, rs in sorted(rss_report.items()):
        print(f"  {wname:<12} start={rs['start_kb']:6d} KB  end={rs['end_kb']:6d} KB  delta={rs['delta_kb']:+d} KB")

    if all_failures:
        print(f"\nFAILURES (showing {min(20, len(all_failures))} of {len(all_failures)}):", file=sys.stderr)
        for f in all_failures[:20]:
            print(" ", f, file=sys.stderr)

    report = {
        "workflows": total_n,
        "ok": total_ok,
        "success_pct": round(overall_rate, 3),
        "wall_s": round(wall_s, 2),
        "wf_per_sec": round(total_n / max(0.01, wall_s), 2),
        "workers": n_workers,
        "live_sites_enabled": not args.skip_live,
        "live_sites_status": live_sites_status,
        "overall": {
            "p50_ms": ov_p50,
            "p95_ms": ov_p95,
            "p99_ms": ov_p99,
            "max_ms": ov_max,
            "p50_tokens": ov_tok,
        },
        "categories": cat_summary,
        "rss_kb": rss_report,
        "sample_failures": all_failures[:20],
    }
    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    return 0 if overall_rate >= args.min_success else 1


if __name__ == "__main__":
    raise SystemExit(main())
