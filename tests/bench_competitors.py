#!/usr/bin/env python3
"""Head-to-head benchmark: mac-use (chrome-ctl CLI & pipe) vs
Raw CDP, Puppeteer, Playwright, agent-browser, Chrome DevTools MCP,
and (when installed via --all) PinchTab and FGP Browser.

All CDP-attachable tools connect to the exact same local Google Chrome
instance and execute identical functionally-verified tasks against a real
bundled React 19 SPA plus a live public Wikipedia article. FGP Browser
launches its own Chrome instance via --channel chrome against the exact
same local React 19 HTTP server and live Wikipedia URL.

Metrics per task & tool:
  - cold_ms, p50_ms, p95_ms (external wall-clock latency via perf_counter)
  - bytes & ~tokens (ceil(utf8_bytes / 4)) returned to the agent
  - tool_calls (LLM turns required in each tool's strongest native mode)
  - ok / runs (strict functional verification on every iteration)
"""

from __future__ import annotations

import argparse
import concurrent.futures
import http.client
import json
import math
import os
import plistlib
import random
import re
import select
import subprocess
import sys
import tempfile
import time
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
    portable_bench_path,
    pct,
    start_react_server,
    wait_cdp_ready,
)

WIKI_URL = "https://en.wikipedia.org/wiki/WebAssembly"
WIKI_START_MARKER = "Jump to content"
WIKI_END_MARKER = "Cookie statement"

ALL_TOOLS_ORDER = (
    "chrome_ctl_pipe",
    "chrome_ctl_cli",
    "raw_cdp_same_js",
    "raw_cdp",
    "browser_ai",
    "kitsuvo",
    "puppeteer",
    "playwright",
    "fgp_browser",
    "pinchtab",
    "agent_browser",
    "chrome_devtools_mcp",
)


class PlaywrightWorker:
    """Persistent Node.js worker using playwright-core over CDP."""

    SCRIPT = r"""
import { createRequire } from 'module';
import readline from 'readline';
const require = createRequire(import.meta.url);
const { chromium } = require(process.argv[1]);
const cdpUrl = process.argv[2];

const t0 = performance.now();
const browser = await chromium.connectOverCDP(cdpUrl);
const connectMs = performance.now() - t0;
console.log(JSON.stringify({ ready: true, connectMs }));

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
function httpPages() {
  return browser.contexts().flatMap(c => c.pages()).filter(p => p.url().startsWith('http'));
}
for await (const line of rl) {
  if (!line.trim()) continue;
  const req = JSON.parse(line);
  try {
    const pages = httpPages();
    if (req.op === 'tabs') {
      const rows = await Promise.all(pages.map(async (p, i) => `${i}\t${await p.title()}\t${p.url()}`));
      console.log(JSON.stringify({ ok: true, out: rows.join('\n') + '\n' }));
    } else if (req.op === 'snap_url') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      const out = await p.locator('body').ariaSnapshot();
      console.log(JSON.stringify({ ok: true, out }));
    } else if (req.op === 'reset') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      await p.locator('#reset-app').click();
      await p.locator('#status-banner', { hasText: 'ready' }).waitFor({ timeout: 5000 });
      console.log(JSON.stringify({ ok: true, out: 'ok' }));
    } else if (req.op === 'form_e2e') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      await p.locator('#customer-name').fill(req.name);
      await p.locator('#customer-email').fill(req.email);
      await p.locator('#plan-select').selectOption('pro');
      await p.locator('#ship-express').check();
      await p.locator('#agree-terms').check();
      await p.locator('#order-notes').fill(req.notes);
      await p.locator('#apply-async').click();
      await p.locator('#status-banner', { hasText: 'submitted:ORD-' }).waitFor({ timeout: 5000 });
      const out = await p.locator('body').ariaSnapshot();
      console.log(JSON.stringify({ ok: true, out }));
    } else if (req.op === 'delta_toggle') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      await p.locator('#notify-switch').click();
      const out = await p.locator('body').ariaSnapshot();
      console.log(JSON.stringify({ ok: true, out }));
    } else if (req.op === 'parallel_4') {
      const reactPages = pages.filter(x => x.url().includes(req.needle)).slice(0, 4);
      const snaps = await Promise.all(reactPages.map(p => p.locator('body').ariaSnapshot()));
      console.log(JSON.stringify({ ok: true, count: reactPages.length, out: snaps.join('\n---\n') }));
    } else {
      console.log(JSON.stringify({ ok: false, error: 'unknown op' }));
    }
  } catch (e) {
    console.log(JSON.stringify({ ok: false, error: String(e) }));
  }
}
await browser.close();
"""

    def __init__(self, env_dir: Path, port: int):
        pw_entry = str((env_dir / "node_modules" / "playwright-core").resolve())
        self.proc = subprocess.Popen(
            ["node", "--input-type=module", "-e", self.SCRIPT, pw_entry, f"http://127.0.0.1:{port}"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout
        init = json.loads(self.proc.stdout.readline())
        self.connect_ms = float(init.get("connectMs", 0.0))

    def call(self, req: dict[str, Any]) -> dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"Playwright worker died: {err}")
        return json.loads(line)

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=10)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


class PuppeteerWorker:
    """Persistent Node.js worker using official puppeteer-core over CDP."""

    SCRIPT = r"""
import { createRequire } from 'module';
import readline from 'readline';
const require = createRequire(import.meta.url);
const puppeteer = require(process.argv[1]);
const cdpUrl = process.argv[2];

const t0 = performance.now();
const browser = await puppeteer.connect({ browserURL: cdpUrl });
const connectMs = performance.now() - t0;
console.log(JSON.stringify({ ready: true, connectMs }));

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
async function httpPages() {
  const all = await browser.pages();
  return all.filter(p => p.url().startsWith('http'));
}
for await (const line of rl) {
  if (!line.trim()) continue;
  const req = JSON.parse(line);
  try {
    const pages = await httpPages();
    if (req.op === 'tabs') {
      const rows = await Promise.all(pages.map(async (p, i) => `${i}\t${await p.title()}\t${p.url()}`));
      console.log(JSON.stringify({ ok: true, out: rows.join('\n') + '\n' }));
    } else if (req.op === 'snap_url') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      const ax = await p.accessibility.snapshot({ interestingOnly: true });
      console.log(JSON.stringify({ ok: true, out: JSON.stringify(ax) }));
    } else if (req.op === 'form_e2e') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      await p.type('#customer-name', req.name);
      await p.type('#customer-email', req.email);
      await p.select('#plan-select', 'pro');
      await p.click('#ship-express');
      await p.click('#agree-terms');
      await p.type('#order-notes', req.notes);
      await p.click('#apply-async');
      await p.waitForFunction(() => (document.getElementById('status-banner')?.textContent || '').includes('submitted:ORD-'), { timeout: 5000 });
      const ax = await p.accessibility.snapshot({ interestingOnly: true });
      console.log(JSON.stringify({ ok: true, out: JSON.stringify(ax) }));
    } else if (req.op === 'delta_toggle') {
      const p = pages.find(x => x.url().includes(req.needle));
      if (!p) throw new Error(`page not found: ${req.needle}`);
      await p.click('#notify-switch');
      const ax = await p.accessibility.snapshot({ interestingOnly: true });
      console.log(JSON.stringify({ ok: true, out: JSON.stringify(ax) }));
    } else if (req.op === 'parallel_4') {
      const reactPages = pages.filter(x => x.url().includes(req.needle)).slice(0, 4);
      const snaps = await Promise.all(reactPages.map(async p => JSON.stringify(await p.accessibility.snapshot({ interestingOnly: true }))));
      console.log(JSON.stringify({ ok: true, count: reactPages.length, out: snaps.join('\n---\n') }));
    } else {
      console.log(JSON.stringify({ ok: false, error: 'unknown op' }));
    }
  } catch (e) {
    console.log(JSON.stringify({ ok: false, error: String(e) }));
  }
}
await browser.disconnect();
"""

    def __init__(self, env_dir: Path, port: int):
        pup_entry = str((env_dir / "node_modules" / "puppeteer-core").resolve())
        self.proc = subprocess.Popen(
            ["node", "--input-type=module", "-e", self.SCRIPT, pup_entry, f"http://127.0.0.1:{port}"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout
        init = json.loads(self.proc.stdout.readline())
        self.connect_ms = float(init.get("connectMs", 0.0))

    def call(self, req: dict[str, Any]) -> dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"Puppeteer worker died: {err}")
        return json.loads(line)

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=10)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


class RawCDPWorker:
    """Direct persistent WebSocket CDP client (zero framework overhead: physical CDP floor)."""

    SCRIPT = r"""
import fs from 'fs';
import readline from 'readline';
const cdpOrigin = process.argv[1];
const runtimePath = process.argv[2];
const runtimeSrc = runtimePath ? fs.readFileSync(runtimePath, 'utf8') : '';
const socks = new Map();
let seq = 0;

async function listTargets() {
  const res = await fetch(`${cdpOrigin}/json/list`);
  const arr = await res.json();
  return arr.filter(t => t.type === 'page' && t.url && t.url.startsWith('http'));
}

async function getSock(wsUrl) {
  let st = socks.get(wsUrl);
  if (st && st.ws.readyState === WebSocket.OPEN) return st;
  const ws = new WebSocket(wsUrl);
  const pending = new Map();
  const rejectAll = (reason) => {
    socks.delete(wsUrl);
    for (const [pid, entry] of pending) {
      clearTimeout(entry.timer);
      entry.rej(reason);
      pending.delete(pid);
    }
  };
  ws.addEventListener('message', (ev) => {
    const m = JSON.parse(ev.data);
    if (m.id && pending.has(m.id)) {
      const entry = pending.get(m.id);
      pending.delete(m.id);
      clearTimeout(entry.timer);
      if (m.error) entry.rej(new Error(JSON.stringify(m.error)));
      else entry.res(m.result);
    }
  });
  ws.addEventListener('close', () => rejectAll(new Error(`CDP socket closed: ${wsUrl}`)));
  ws.addEventListener('error', () => rejectAll(new Error(`CDP socket error: ${wsUrl}`)));
  await new Promise((res, rej) => {
    const timer = setTimeout(() => rej(new Error(`CDP connect timeout: ${wsUrl}`)), 15000);
    ws.addEventListener('open', () => { clearTimeout(timer); res(); }, { once: true });
    ws.addEventListener('error', () => { clearTimeout(timer); rej(new Error(`CDP connect error: ${wsUrl}`)); }, { once: true });
  });
  st = { ws, pending };
  socks.set(wsUrl, st);
  return st;
}

async function cdp(wsUrl, method, params = {}, timeoutMs = 15000) {
  const st = await getSock(wsUrl);
  const id = ++seq;
  return await new Promise((res, rej) => {
    const timer = setTimeout(() => {
      st.pending.delete(id);
      rej(new Error(`CDP call timeout (${method})`));
    }, timeoutMs);
    st.pending.set(id, { res, rej, timer });
    try {
      st.ws.send(JSON.stringify({ id, method, params }));
    } catch (err) {
      clearTimeout(timer);
      st.pending.delete(id);
      rej(err);
    }
  });
}

async function evalSameJs(wsUrl, callExpr) {
  const expr = `(() => { if (!window.__sctl || window.__sctl.v !== 7) return "__NEED_INIT__"; return ${callExpr}; })()`;
  let r = await cdp(wsUrl, 'Runtime.evaluate', { expression: expr, returnByValue: true, awaitPromise: true });
  if (r?.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  let val = r?.result?.value;
  if (val === '__NEED_INIT__') {
    const boot = `${runtimeSrc};\n${callExpr}`;
    r = await cdp(wsUrl, 'Runtime.evaluate', { expression: boot, returnByValue: true, awaitPromise: true });
    if (r?.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    val = r?.result?.value;
  }
  return val;
}

console.log(JSON.stringify({ ready: true }));
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
let cachedTargets = await listTargets();
for await (const line of rl) {
  if (!line.trim()) continue;
  const req = JSON.parse(line);
  try {
    if (req.op === 'refresh') {
      cachedTargets = await listTargets();
      console.log(JSON.stringify({ ok: true, count: cachedTargets.length }));
    } else if (req.op === 'tabs') {
      const ts = await listTargets();
      cachedTargets = ts;
      const out = ts.map((t, i) => `${i}\t${t.title}\t${t.url}`).join('\n') + '\n';
      console.log(JSON.stringify({ ok: true, out }));
    } else if (req.op === 'rtt') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      const r = await cdp(t.webSocketDebuggerUrl, 'Runtime.evaluate', { expression: '1', returnByValue: true });
      console.log(JSON.stringify({ ok: r?.result?.value === 1, out: String(r?.result?.value ?? '') }));
    } else if (req.op === 'ax_snap') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      const ax = await cdp(t.webSocketDebuggerUrl, 'Accessibility.getFullAXTree', {});
      console.log(JSON.stringify({ ok: true, out: JSON.stringify(ax) }));
    } else if (req.op === 'same_js_snap') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      const maxRefs = req.maxRefs || 150;
      const rawVal = await evalSameJs(t.webSocketDebuggerUrl, `window.__sctl.snapshot({interactiveOnly:true,diff:false,compact:true,maxRefs:${maxRefs}})`);
      const obj = typeof rawVal === 'string' ? JSON.parse(rawVal) : rawVal;
      const out = (obj && typeof obj.compact === 'string') ? (obj.compact + '\n') : JSON.stringify(obj);
      console.log(JSON.stringify({ ok: Boolean(obj && obj.ok), out }));
    } else if (req.op === 'same_js_click') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      const r1 = await evalSameJs(t.webSocketDebuggerUrl, `window.__sctl.click(${JSON.stringify(req.selector)}, true, false, false, false)`);
      const s1 = typeof r1 === 'string' ? (r1 + '\n') : (JSON.stringify(r1) + '\n');
      const o1 = typeof r1 === 'string' ? JSON.parse(r1) : r1;
      console.log(JSON.stringify({ ok: Boolean(o1 && o1.ok), out: s1 }));
    } else if (req.op === 'same_js_snap_diff') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      const r2 = await evalSameJs(t.webSocketDebuggerUrl, `window.__sctl.snapshot({interactiveOnly:true,diff:true,compact:true})`);
      const o2 = typeof r2 === 'string' ? JSON.parse(r2) : r2;
      const s2 = (o2 && typeof o2.compact === 'string') ? (o2.compact + '\n') : JSON.stringify(o2);
      console.log(JSON.stringify({ ok: Boolean(o2 && o2.ok), out: s2 }));
    } else if (req.op === 'same_js_parallel_4') {
      const ts = cachedTargets.filter(x => x.url.includes(req.needle)).slice(0, 4);
      const outs = await Promise.all(ts.map(async (t, idx) => {
        const rawVal = await evalSameJs(t.webSocketDebuggerUrl, `window.__sctl.snapshot({interactiveOnly:true,diff:false,compact:true,maxText:2000,maxRefs:80})`);
        const obj = typeof rawVal === 'string' ? JSON.parse(rawVal) : rawVal;
        const c = (obj && typeof obj.compact === 'string') ? obj.compact : JSON.stringify(obj);
        return `=== 1:${idx + 1} ===\n${c}\n`;
      }));
      console.log(JSON.stringify({ ok: true, count: ts.length, out: outs.join('') }));
    } else if (req.op === 'delta_toggle') {
      const t = cachedTargets.find(x => x.url.includes(req.needle));
      if (!t) throw new Error(`target not found: ${req.needle}`);
      await cdp(t.webSocketDebuggerUrl, 'Runtime.evaluate', { expression: 'document.getElementById("notify-switch").click()', returnByValue: true });
      const ax = await cdp(t.webSocketDebuggerUrl, 'Accessibility.getFullAXTree', {});
      console.log(JSON.stringify({ ok: true, out: JSON.stringify(ax) }));
    } else if (req.op === 'parallel_4') {
      const ts = cachedTargets.filter(x => x.url.includes(req.needle)).slice(0, 4);
      const outs = await Promise.all(ts.map(async t => JSON.stringify(await cdp(t.webSocketDebuggerUrl, 'Accessibility.getFullAXTree', {}))));
      console.log(JSON.stringify({ ok: true, count: ts.length, out: outs.join('\n---\n') }));
    } else {
      console.log(JSON.stringify({ ok: false, error: 'unknown op' }));
    }
  } catch (e) {
    console.log(JSON.stringify({ ok: false, error: String(e) }));
  }
}
for (const st of socks.values()) { try { st.ws.close(); } catch {} }
"""

    def __init__(self, port: int, runtime_js: Path):
        self.proc = subprocess.Popen(
            ["node", "--input-type=module", "-e", self.SCRIPT, f"http://127.0.0.1:{port}", str(runtime_js)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout
        init = json.loads(self.proc.stdout.readline())
        assert init.get("ready"), init

    def call(self, req: dict[str, Any]) -> dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"RawCDP worker died: {err}")
        return json.loads(line)

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=10)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


class BrowserAIWorker:
    """Persistent Go worker built from phanngoc/browser-ai (internal/chrome, cdp, browser, snapshot)."""

    def __init__(self, bin_path: str, port: int):
        self.proc = subprocess.Popen(
            [bin_path, "-port", str(port)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, bufsize=1,
        )
        assert self.proc.stdout
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"browser-ai worker failed to start: {err}")
        init = json.loads(line)
        assert init.get("ready"), init

    def call(self, req: dict[str, Any]) -> dict[str, Any]:
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"browser-ai worker died: {err}")
        return json.loads(line)

    def close(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=10)
        except Exception:
            try:
                self.proc.kill()
            except Exception:
                pass


class _StdioMCPClient:
    """Shared persistent stdio JSON-RPC MCP client with binary line buffer, timeouts, and cleanup."""

    _server_name = "mcp"
    _text_join = ""

    def __init__(
        self,
        cmd: list[str],
        *,
        env: dict[str, str] | None = None,
        log_path: Path | None = None,
        timeout_s: float = 30.0,
    ):
        self._log_path = log_path
        self._timeout_s = timeout_s
        self._id = 0
        self._rx_buf = bytearray()
        t0 = time.perf_counter()
        log_f = open(log_path, "wb") if log_path is not None else None
        try:
            self.proc = subprocess.Popen(
                cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=log_f if log_f is not None else subprocess.PIPE,
                bufsize=0,
                env=env,
            )
        finally:
            if log_f is not None:
                log_f.close()
        try:
            self.rpc("initialize", {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": "bench-competitors", "version": "1.0"},
            })
            self.notify("notifications/initialized")
            tl = self.rpc("tools/list", {})
            self.init_ms = (time.perf_counter() - t0) * 1000.0
            tools = tl.get("result", {}).get("tools", [])
            tools_json = json.dumps(tools)
            self.schema_bytes = len(tools_json.encode("utf-8"))
            self.schema_tokens = est_tokens(tools_json)
            self.tool_count = len(tools)
        except Exception:
            self._terminate()
            raise

    def _stderr_tail(self) -> str:
        if self._log_path is not None and self._log_path.exists():
            return self._log_path.read_text(encoding="utf-8", errors="replace")[-1000:]
        if self.proc.stderr is not None:
            try:
                fd = self.proc.stderr.fileno()
                ready, _, _ = select.select([fd], [], [], 0.05)
                if ready:
                    return os.read(fd, 2000).decode("utf-8", "replace")
            except Exception:
                pass
        return ""

    def _write_json(self, obj: dict[str, Any]) -> None:
        assert self.proc.stdin
        self.proc.stdin.write((json.dumps(obj) + "\n").encode("utf-8"))
        self.proc.stdin.flush()

    def _readline(self, deadline: float) -> str:
        assert self.proc.stdout
        fd = self.proc.stdout.fileno()
        while True:
            nl = self._rx_buf.find(b"\n")
            if nl != -1:
                raw = bytes(self._rx_buf[:nl + 1])
                del self._rx_buf[:nl + 1]
                return raw.decode("utf-8", "replace")
            rem = deadline - time.perf_counter()
            if rem <= 0:
                raise TimeoutError(f"{self._server_name} timed out waiting for JSON-RPC line")
            ready, _, _ = select.select([fd], [], [], rem)
            if not ready:
                raise TimeoutError(f"{self._server_name} timed out waiting for JSON-RPC line")
            chunk = os.read(fd, 65536)
            if not chunk:
                raise RuntimeError(f"{self._server_name} exited: {self._stderr_tail()}")
            self._rx_buf.extend(chunk)

    def _extract_result(self, msg: dict[str, Any]) -> tuple[str, bool]:
        if "error" in msg:
            return json.dumps(msg["error"]), False
        r = msg.get("result", {})
        parts = [c.get("text", "") for c in r.get("content", []) if c.get("type", "text") == "text"]
        return self._text_join.join(parts), not bool(r.get("isError", False))

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        obj: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            obj["params"] = params
        self._write_json(obj)

    def rpc(self, method: str, params: dict[str, Any] | None = None, timeout_s: float | None = None) -> dict[str, Any]:
        self._id += 1
        mid = self._id
        obj: dict[str, Any] = {"jsonrpc": "2.0", "id": mid, "method": method}
        if params is not None:
            obj["params"] = params
        self._write_json(obj)
        dl = time.perf_counter() + (self._timeout_s if timeout_s is None else timeout_s)
        while True:
            msg = json.loads(self._readline(dl))
            if msg.get("id") == mid:
                return msg

    def call_tool(self, name: str, arguments: dict[str, Any], timeout_s: float | None = None) -> tuple[str, bool]:
        res = self.rpc("tools/call", {"name": name, "arguments": arguments}, timeout_s=timeout_s)
        return self._extract_result(res)

    def call_tools_pipelined(self, calls: list[tuple[str, dict[str, Any]]], timeout_s: float | None = None) -> list[tuple[str, bool]]:
        assert self.proc.stdin
        ids: list[int] = []
        chunks: list[bytes] = []
        for name, arguments in calls:
            self._id += 1
            ids.append(self._id)
            obj = {"jsonrpc": "2.0", "id": self._id, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
            chunks.append((json.dumps(obj) + "\n").encode("utf-8"))
        self.proc.stdin.write(b"".join(chunks))
        self.proc.stdin.flush()
        got: dict[int, tuple[str, bool]] = {}
        dl = time.perf_counter() + (self._timeout_s if timeout_s is None else timeout_s)
        while len(got) < len(ids):
            msg = json.loads(self._readline(dl))
            mid = msg.get("id")
            if mid in ids:
                got[mid] = self._extract_result(msg)
        return [got[mid] for mid in ids]

    def _terminate(self) -> None:
        try:
            if self.proc.stdin:
                self.proc.stdin.close()
        except Exception:
            pass
        try:
            self.proc.terminate()
            self.proc.wait(timeout=5)
        except Exception:
            try:
                self.proc.kill()
                self.proc.wait(timeout=2)
            except Exception:
                pass
        for stream in (self.proc.stdout, self.proc.stderr):
            if stream is not None:
                try:
                    stream.close()
                except Exception:
                    pass

    def close(self) -> None:
        self._terminate()


class ChromeDevToolsMCPClient(_StdioMCPClient):
    """Persistent stdio JSON-RPC client for official chrome-devtools-mcp."""

    _server_name = "chrome-devtools-mcp"
    _text_join = ""

    def __init__(self, env_dir: Path, port: int):
        mcp_bin = str((env_dir / "node_modules" / ".bin" / "chrome-devtools-mcp").resolve())
        env = dict(os.environ, CHROME_DEVTOOLS_MCP_NO_USAGE_STATISTICS="1")
        super().__init__(
            [mcp_bin, "--browserUrl", f"http://127.0.0.1:{port}", "--no-usage-statistics"],
            env=env,
        )


def find_kitsuvo_bin(env_dir: Path) -> str | None:
    raw = os.environ.get("KITSUVO_BIN", "").strip()
    if raw:
        p = Path(raw).expanduser()
        if not (p.is_file() and os.access(p, os.X_OK)):
            raise RuntimeError(f"KITSUVO_BIN={raw!r} does not exist or is not executable")
        return str(p.resolve())
    p = env_dir / "apps" / "Kitsuvo.app" / "Contents" / "MacOS" / "kitsuvo"
    if p.is_file() and os.access(p, os.X_OK):
        return str(p.resolve())
    return None


def kitsuvo_version(bin_path: str) -> str:
    plist_path = Path(bin_path).resolve().parent.parent / "Info.plist"
    if plist_path.exists():
        try:
            with open(plist_path, "rb") as f:
                info = plistlib.load(f)
            ver = str(info.get("CFBundleShortVersionString", "")).strip()
            if ver:
                return ver
        except Exception:
            pass
    return "unknown"


def detect_power_source() -> str:
    try:
        out = subprocess.check_output(["pmset", "-g", "batt"], text=True, timeout=2).splitlines()
        if out:
            return out[0].strip()
    except Exception:
        pass
    return "unknown"


def detect_shell_pri() -> int | None:
    try:
        out = subprocess.check_output(["ps", "-o", "pri=", "-p", str(os.getpid())], text=True, timeout=2).strip()
        return int(out) if out else None
    except Exception:
        return None


def warn_if_throttled(power_source: str, shell_pri: int | None) -> None:
    if shell_pri is not None and shell_pri <= 4:
        print(
            f"WARNING: benchmark shell is at macOS background priority PRI={shell_pri} "
            "(App Nap / Game Mode / E-core clamp). Latency numbers will be severely distorted.",
            file=sys.stderr,
        )
    if "Battery Power" in power_source:
        print(
            f"WARNING: running on battery ({power_source}). Plug into AC power for stable tail latency.",
            file=sys.stderr,
        )


class KitsuvoMCPClient(_StdioMCPClient):
    """Persistent stdio JSON-RPC client for Kitsuvo native WebKit MCP server."""

    _server_name = "kitsuvo mcp"
    _text_join = "\n"

    def __init__(self, bin_path: str, log_path: Path):
        super().__init__(
            [bin_path, "mcp", "--headless", "--separate-profile"],
            log_path=log_path,
        )

    def open_tab(self, url: str, wait_text: str | None = None, timeout_ms: int = 15000) -> int:
        out, ok = self.call_tool("browser_tabs", {"action": "new"})
        if not ok:
            raise RuntimeError(f"kitsuvo open_tab failed: {out[:300]}")
        m = re.search(r"Opened tab (\d+)", out)
        if not m:
            raise RuntimeError(f"kitsuvo could not parse opened tab number from: {out[:300]}")
        tab_id = int(m.group(1))
        nav_ms = min(timeout_ms, 8000) if wait_text else timeout_ms
        nout, nok = self.call_tool(
            "browser_navigate",
            {"tab": tab_id, "url": url, "output": "none", "timeout_ms": nav_ms},
            timeout_s=max(self._timeout_s, nav_ms / 1000.0 + 10.0),
        )
        if not nok and not (wait_text and "still loading" in nout.lower()):
            raise RuntimeError(f"kitsuvo navigate failed for {url}: {nout[:300]}")
        if wait_text:
            wout, wok = self.call_tool(
                "browser_wait_for",
                {"tab": tab_id, "text": wait_text, "timeout_ms": timeout_ms},
                timeout_s=max(self._timeout_s, timeout_ms / 1000.0 + 10.0),
            )
            if not wok:
                raise RuntimeError(f"kitsuvo wait_for {wait_text!r} failed on {url}: {wout[:300]}")
        return tab_id

    def close(self) -> None:
        try:
            self.call_tool("browser_cleanup", {"keep_tabs": 0}, timeout_s=5.0)
        except Exception:
            pass
        self._terminate()


def check_kitsuvo_switch_state(out: str, expected_on: bool) -> bool:
    exp_banner = "alerts:on" if expected_on else "alerts:off"
    added = [ln for ln in out.splitlines() if ln.startswith("+")]
    banner_ok = any(exp_banner in ln for ln in added)
    sw_lines = [ln for ln in added if 'switch "Live Alerts"' in ln]
    if not (banner_ok and sw_lines):
        return False
    return ("[checked]" in sw_lines[-1]) if expected_on else ("[checked]" not in sw_lines[-1])


def parse_mcp_pages(text: str) -> list[tuple[int, str]]:
    out: list[tuple[int, str]] = []
    for ln in text.splitlines():
        m = re.match(r"^\s*(\d+):\s+.*\((https?://[^)]+)\)", ln)
        if m:
            out.append((int(m.group(1)), m.group(2)))
    return out


def find_mcp_uid(snap_text: str, role: str, label: str) -> str:
    pat = re.compile(rf'uid=(\S+)\s+{re.escape(role)}\s+"{re.escape(label)}"')
    m = pat.search(snap_text)
    if not m:
        raise RuntimeError(f"MCP uid not found for {role} {label!r} in:\n{snap_text[:500]}")
    return m.group(1)


def bootstrap_p50_ci95(values: list[float], resamples: int = 2000, seed: int = 42) -> tuple[float, float]:
    n = len(values)
    if n == 0:
        return 0.0, 0.0
    if n == 1:
        v = round(values[0], 2)
        return v, v
    rng = random.Random(seed)
    meds: list[float] = []
    for _ in range(resamples):
        sample = [values[rng.randrange(n)] for _ in range(n)]
        meds.append(pct(sample, 50))
    return round(pct(meds, 2.5), 2), round(pct(meds, 97.5), 2)


def summarize(
    latencies: list[float],
    out_bytes: list[int],
    tool_calls: int,
    ok_count: int,
    total: int,
    cold_ms: float | None = None,
    drop_first: bool = True,
) -> dict[str, Any]:
    warm = latencies[1:] if (drop_first and len(latencies) > 1) else latencies
    b_med = int(pct([float(b) for b in out_bytes], 50)) if out_bytes else 0
    ci_lo, ci_hi = bootstrap_p50_ci95(warm)
    return {
        "runs": total,
        "warm_runs": len(warm),
        "ok": ok_count,
        "cold_ms": round(cold_ms if cold_ms is not None else (latencies[0] if latencies else 0.0), 2),
        "p50_ms": round(pct(warm, 50), 2),
        "p50_ci95_lo_ms": ci_lo,
        "p50_ci95_hi_ms": ci_hi,
        "p95_ms": round(pct(warm, 95), 2),
        "p99_ms": round(pct(warm, 99), 2),
        "p999_ms": round(pct(warm, 99.9), 2),
        "min_ms": round(min(warm) if warm else 0.0, 2),
        "max_ms": round(max(warm) if warm else 0.0, 2),
        "bytes": b_med,
        "tokens_est": math.ceil(b_med / 4),
        "tool_calls": tool_calls,
    }


def check_cctl_switch_state(out: str, expected_on: bool) -> bool:
    if "[unsettled]" in out:
        return False
    want_box = "[x]" if expected_on else "[ ]"
    for ln in out.splitlines():
        if "#notify-switch" in ln and want_box in ln:
            return True
    return False


def check_json_ax_switch_state(out: str, expected_on: bool) -> bool:
    exp_banner = "alerts:on" if expected_on else "alerts:off"
    if exp_banner not in out:
        return False
    if '"Live Alerts"' not in out:
        return False
    return True


def main() -> int:
    ap = argparse.ArgumentParser(description="Head-to-head browser automation benchmark across mac-use, Raw CDP, Puppeteer, Playwright, agent-browser, Chrome DevTools MCP, PinchTab, and FGP Browser")
    ap.add_argument("--bench-env", type=str, default="", help="Path to npm/bin dir created by ./tests/setup_bench_env.sh")
    ap.add_argument("--runs", type=int, default=100, help="Measured iterations per task (first run is cold, rest are warm; default 100)")
    ap.add_argument("--skip-wiki", action="store_true", help="Skip live Wikipedia snapshot task (offline mode)")
    ap.add_argument("--json-out", type=str, default="", help="Optional path to write full JSON results")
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
    pt_bin = str((env_dir / "bin" / "pinchtab-darwin-arm64").resolve())
    has_pinchtab = os.path.exists(pt_bin) and os.access(pt_bin, os.X_OK)
    fgp_bin = str((env_dir / "bin" / "browser-gateway").resolve())
    has_fgp = os.path.exists(fgp_bin) and os.access(fgp_bin, os.X_OK)
    bai_bin = str((env_dir / "bin" / "browser-ai-worker").resolve())
    has_bai = os.path.exists(bai_bin) and os.access(bai_bin, os.X_OK)
    kitsuvo_bin = find_kitsuvo_bin(env_dir)
    has_kitsuvo = kitsuvo_bin is not None
    runtime_js = Path(__file__).resolve().parent.parent / "src" / "safari-runtime.js"

    runs = max(3, args.runs)
    power_source = detect_power_source()
    shell_pri = detect_shell_pri()
    warn_if_throttled(power_source, shell_pri)
    results: dict[str, dict[str, Any]] = {
        "meta": {
            "runs": runs,
            "power_source": power_source,
            "shell_pri": shell_pri,
            "chrome_app": portable_bench_path(CHROME_APP, env_dir),
            "chrome_ctl": portable_bench_path(chrome_bin, env_dir),
            "agent_browser": portable_bench_path(ab_bin, env_dir),
            "token_formula": "ceil(utf8_bytes / 4)",
            "wiki_url": None if args.skip_wiki else WIKI_URL,
            "wiki_loaded": False,
            "t3_scope_note": (
                "chrome-ctl (--interactive --max-refs 5000), agent-browser (-i -c), and PinchTab "
                "(filter=interactive) return interactive elements across the full page; Playwright "
                "ariaSnapshot, Puppeteer accessibility.snapshot, Raw CDP Accessibility.getFullAXTree, "
                "FGP Browser snapshot, and Chrome DevTools MCP take_snapshot return the full accessibility tree."
            ),
        },
        "startup_and_schema": {},
        "tasks": {},
    }

    with tempfile.TemporaryDirectory(prefix="bench-comp-") as td:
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
        mcp: ChromeDevToolsMCPClient | None = None
        kitsuvo: KitsuvoMCPClient | None = None
        pt_proc: subprocess.Popen[str] | None = None
        fgp_proc: subprocess.Popen[str] | None = None
        ab_sess = f"bench-comp-{cport}"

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
                p_w = subprocess.run(cbase + ["open", WIKI_URL, "--wait"], capture_output=True, text=True, timeout=30)
                if p_w.returncode == 0:
                    wiki_open = True
                results["meta"]["wiki_loaded"] = wiki_open

            versions: dict[str, Any] = {
                "playwright_core": json.loads((env_dir / "node_modules" / "playwright-core" / "package.json").read_text()).get("version"),
                "agent_browser": subprocess.run([ab_bin, "--version"], capture_output=True, text=True, timeout=5).stdout.strip(),
                "chrome_devtools_mcp": json.loads((env_dir / "node_modules" / "chrome-devtools-mcp" / "package.json").read_text()).get("version"),
                "raw_cdp": "Node " + subprocess.run(["node", "-v"], capture_output=True, text=True, timeout=5).stdout.strip(),
            }
            if has_puppeteer:
                versions["puppeteer_core"] = json.loads((env_dir / "node_modules" / "puppeteer-core" / "package.json").read_text()).get("version")
            if has_pinchtab:
                p_ptv = subprocess.run([pt_bin, "--version"], capture_output=True, text=True, timeout=5)
                versions["pinchtab"] = (p_ptv.stdout.strip() or p_ptv.stderr.strip()) if p_ptv.returncode == 0 else "unknown"
                if not versions["pinchtab"]:
                    versions["pinchtab"] = "unknown"
            if has_fgp:
                p_fgpv = subprocess.run([fgp_bin, "--version"], capture_output=True, text=True, timeout=5)
                versions["fgp_browser"] = (p_fgpv.stdout.strip() or p_fgpv.stderr.strip()) if p_fgpv.returncode == 0 else "unknown"
                if not versions["fgp_browser"]:
                    versions["fgp_browser"] = "unknown"
            if has_bai:
                stamp_p = env_dir / "bin" / ".browser-ai-worker.stamp"
                bai_rev = stamp_p.read_text(encoding="utf-8").strip().split(":")[0][:8] if stamp_p.exists() else "custom"
                versions["browser_ai"] = f"browser-ai@{bai_rev} (Go)"
            if has_kitsuvo and kitsuvo_bin:
                versions["kitsuvo"] = f"{kitsuvo_version(kitsuvo_bin)} (WebKit MCP)"
            results["meta"]["versions"] = versions

            t0 = time.perf_counter()
            pipe = PipeSession(chrome_bin, cport)
            pipe.call(["status"])
            pipe_init_ms = (time.perf_counter() - t0) * 1000.0

            pw = PlaywrightWorker(env_dir, cport)
            if has_puppeteer:
                pup = PuppeteerWorker(env_dir, cport)
            raw = RawCDPWorker(cport, runtime_js)
            mcp = ChromeDevToolsMCPClient(env_dir, cport)

            t0 = time.perf_counter()
            p_ab_init = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "tab"], capture_output=True, text=True, timeout=20)
            ab_init_ms = (time.perf_counter() - t0) * 1000.0
            if p_ab_init.returncode != 0:
                raise RuntimeError(f"agent-browser init failed: {p_ab_init.stdout} {p_ab_init.stderr}")

            p_cc_help = subprocess.run([chrome_bin, "--help"], capture_output=True, text=True, timeout=5)
            cc_help_text = p_cc_help.stdout + p_cc_help.stderr
            results["startup_and_schema"] = {
                "chrome_ctl_cli": {"connect_ms": 0.0, "help_bytes": len(cc_help_text.encode()), "help_tokens_est": est_tokens(cc_help_text)},
                "chrome_ctl_pipe": {"connect_ms": round(pipe_init_ms, 2)},
                "playwright_core": {"connect_ms": round(pw.connect_ms, 2)},
                "agent_browser": {"connect_ms": round(ab_init_ms, 2)},
                "chrome_devtools_mcp": {
                    "connect_ms": round(mcp.init_ms, 2),
                    "tool_count": mcp.tool_count,
                    "schema_bytes": mcp.schema_bytes,
                    "schema_tokens_est": mcp.schema_tokens,
                },
            }
            if pup is not None:
                results["startup_and_schema"]["puppeteer_core"] = {"connect_ms": round(pup.connect_ms, 2)}

            lp_txt, lp_ok = mcp.call_tool("list_pages", {})
            assert lp_ok, lp_txt
            mcp_pages = parse_mcp_pages(lp_txt)
            mcp_react_ids = [pid for pid, u in mcp_pages if "/tab/" in u]
            mcp_react_id = next((pid for pid, u in mcp_pages if u.rstrip("/").endswith("/tab/0")), mcp_react_ids[0])
            mcp_wiki_id = next((pid for pid, u in mcp_pages if "wikipedia.org" in u), None)

            ab_tabs_txt = p_ab_init.stdout
            ab_react_tabs: list[str] = []
            ab_react_tab0: str | None = None
            ab_wiki_tab: str | None = None
            for ln in ab_tabs_txt.splitlines():
                m = re.search(r"\[(t\d+)\].*(https?://\S+)", ln)
                if m:
                    tid, u = m.group(1), m.group(2)
                    if "/tab/" in u:
                        ab_react_tabs.append(tid)
                        if u.rstrip("/").endswith("/tab/0"):
                            ab_react_tab0 = tid
                    elif "wikipedia.org" in u:
                        ab_wiki_tab = tid
            if not ab_react_tabs:
                raise RuntimeError(f"Could not parse agent-browser tabs: {ab_tabs_txt}")
            if ab_react_tab0 is None:
                ab_react_tab0 = ab_react_tabs[0]

            def select_ab_tab(tid: str) -> None:
                p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "tab", tid], capture_output=True, text=True, timeout=15)
                if p.returncode != 0:
                    raise RuntimeError(f"agent-browser tab {tid} failed: {p.stdout} {p.stderr}")

            def reset_react_tab() -> None:
                r = pipe.call(["click", tab_urls[0], "#reset-app", "--css", "--snapshot", "--compact", "--interactive"])
                if r.get("exit") != 0 or "[unsettled]" in str(r.get("stdout", "")):
                    raise RuntimeError(f"reset failed: {r}")

            tasks: dict[str, dict[str, Any]] = {}

            # ================================================================
            # T0: Raw CDP WebSocket RTT floor (Runtime.evaluate("1"))
            # ================================================================
            t0_map: dict[str, Any] = {}
            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pipe.call(["eval", tab_urls[0], "1"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", "")).strip()
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and out == "1":
                    ok += 1
            t0_map["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "rtt", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and out == "1":
                    ok += 1
            t0_map["raw_cdp"] = summarize(lats, bts, 1, ok, runs)
            tasks["T0_cdp_rtt"] = t0_map

            # ================================================================
            # T1: List tabs (5 tabs when Wikipedia is open, else 4)
            # ================================================================
            t1: dict[str, Any] = {}

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run(cbase + ["tabs", "--compact"], capture_output=True, text=True, timeout=10)
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "/tab/0" in p.stdout and "/tab/3" in p.stdout:
                    ok += 1
            t1["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pipe.call(["tabs", "--compact"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and "/tab/0" in out and "/tab/3" in out:
                    ok += 1
            t1["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "tabs"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "/tab/0" in out and "/tab/3" in out:
                    ok += 1
            t1["raw_cdp"] = summarize(lats, bts, 1, ok, runs)

            if pup is not None:
                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = pup.call({"op": "tabs"})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and "/tab/0" in out and "/tab/3" in out:
                        ok += 1
                t1["puppeteer"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pw.call({"op": "tabs"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "/tab/0" in out and "/tab/3" in out:
                    ok += 1
            t1["playwright"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "tab"], capture_output=True, text=True, timeout=15)
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "/tab/0" in p.stdout and "/tab/3" in p.stdout:
                    ok += 1
            t1["agent_browser"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                out, is_ok = mcp.call_tool("list_pages", {})
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(out.encode()))
                if is_ok and "/tab/0" in out and "/tab/3" in out:
                    ok += 1
            t1["chrome_devtools_mcp"] = summarize(lats, bts, 1, ok, runs)
            tasks["T1_tabs"] = t1

            # ================================================================
            # T2: Interactive / AX snapshot of real React 19 Order Console
            # ================================================================
            t2: dict[str, Any] = {}
            reset_react_tab()

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run(cbase + ["snapshot", tab_urls[0], "--compact", "--interactive"], capture_output=True, text=True, timeout=10)
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "Customer Name" in p.stdout and "Apply Async" in p.stdout and "Review SKU-1025" in p.stdout:
                    ok += 1
            t2["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pipe.call(["snapshot", tab_urls[0], "--compact", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                    ok += 1
            t2["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "same_js_snap", "needle": "/tab/0", "maxRefs": 150})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                    ok += 1
            t2["raw_cdp_same_js"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "ax_snap", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                    ok += 1
            t2["raw_cdp"] = summarize(lats, bts, 1, ok, runs)

            if pup is not None:
                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = pup.call({"op": "snap_url", "needle": "/tab/0"})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                        ok += 1
                t2["puppeteer"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pw.call({"op": "snap_url", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                    ok += 1
            t2["playwright"] = summarize(lats, bts, 1, ok, runs)

            select_ab_tab(ab_react_tab0)
            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "snapshot", "-i", "-c"], capture_output=True, text=True, timeout=15)
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "Customer Name" in p.stdout and "Apply Async" in p.stdout and "Review SKU-1025" in p.stdout:
                    ok += 1
            t2["agent_browser"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                out, is_ok = mcp.call_tool("take_snapshot", {"pageId": mcp_react_id})
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(out.encode()))
                if is_ok and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                    ok += 1
            t2["chrome_devtools_mcp"] = summarize(lats, bts, 1, ok, runs)
            tasks["T2_snap_react"] = t2

            # ================================================================
            # T3: Full-page snapshot of live heavy webpage (Wikipedia WebAssembly, ~665 KB HTML)
            # ================================================================
            if not args.skip_wiki:
                if not wiki_open:
                    tasks["T3_snap_wiki_full"] = {
                        t: summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                        for t in ("chrome_ctl_pipe", "chrome_ctl_cli", "raw_cdp", "puppeteer", "playwright", "agent_browser", "chrome_devtools_mcp")
                    }
                else:
                    t3: dict[str, Any] = {}
                    t3b: dict[str, Any] = {}

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        p = subprocess.run(cbase + ["snapshot", "wikipedia.org", "--compact", "--interactive", "--max-refs", "5000"], capture_output=True, text=True, timeout=15)
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(p.stdout.encode()))
                        if p.returncode == 0 and WIKI_START_MARKER in p.stdout and WIKI_END_MARKER in p.stdout:
                            ok += 1
                    t3["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = pipe.call(["snapshot", "wikipedia.org", "--compact", "--interactive", "--max-refs", "5000"])
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("stdout", ""))
                        bts.append(len(out.encode()))
                        if r.get("exit") == 0 and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                            ok += 1
                    t3["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = raw.call({"op": "same_js_snap", "needle": "wikipedia.org", "maxRefs": 5000})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                            ok += 1
                    t3["raw_cdp_same_js"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = raw.call({"op": "ax_snap", "needle": "wikipedia.org"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                            ok += 1
                    t3["raw_cdp"] = summarize(lats, bts, 1, ok, runs)

                    if pup is not None:
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            r = pup.call({"op": "snap_url", "needle": "wikipedia.org"})
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            out = str(r.get("out", ""))
                            bts.append(len(out.encode()))
                            if r.get("ok") and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                                ok += 1
                        t3["puppeteer"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = pw.call({"op": "snap_url", "needle": "wikipedia.org"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                            ok += 1
                    t3["playwright"] = summarize(lats, bts, 1, ok, runs)

                    if ab_wiki_tab:
                        select_ab_tab(ab_wiki_tab)
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            p = subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "snapshot", "-i", "-c"], capture_output=True, text=True, timeout=20)
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            bts.append(len(p.stdout.encode()))
                            if p.returncode == 0 and WIKI_START_MARKER in p.stdout and WIKI_END_MARKER in p.stdout:
                                ok += 1
                        t3["agent_browser"] = summarize(lats, bts, 1, ok, runs)
                    else:
                        t3["agent_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

                    if mcp_wiki_id is not None:
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            out, is_ok = mcp.call_tool("take_snapshot", {"pageId": mcp_wiki_id})
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            bts.append(len(out.encode()))
                            if is_ok and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                                ok += 1
                        t3["chrome_devtools_mcp"] = summarize(lats, bts, 1, ok, runs)
                    else:
                        t3["chrome_devtools_mcp"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        p = subprocess.run(cbase + ["snapshot", "wikipedia.org", "--compact", "--interactive"], capture_output=True, text=True, timeout=15)
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(p.stdout.encode()))
                        if p.returncode == 0 and WIKI_START_MARKER in p.stdout:
                            ok += 1
                    t3b["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = pipe.call(["snapshot", "wikipedia.org", "--compact", "--interactive"])
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("stdout", ""))
                        bts.append(len(out.encode()))
                        if r.get("exit") == 0 and WIKI_START_MARKER in out:
                            ok += 1
                    t3b["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = raw.call({"op": "same_js_snap", "needle": "wikipedia.org", "maxRefs": 150})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and WIKI_START_MARKER in out:
                            ok += 1
                    t3b["raw_cdp_same_js"] = summarize(lats, bts, 1, ok, runs)

                    tasks["T3_snap_wiki_full"] = t3
                    tasks["T3b_wiki_budget150"] = t3b

            # ================================================================
            # T4: End-to-end React 19 form fill + async chunked submit + observe result
            # Every tool verifies the exact same end-state predicate ("submitted:ORD-").
            # ================================================================
            t4: dict[str, Any] = {}

            lats, bts, ok = [], [], 0
            for i in range(runs):
                reset_react_tab()
                steps = [
                    {"op": "fill", "values": {"customer-name": f"User {i}", "customer-email": f"u{i}@test.se", "plan-select": "pro", "order-notes": f"Note {i}"}, "checks": ["ship-express", "agree-terms"]},
                    {"op": "click", "selector": "#apply-async", "css": True},
                ]
                t0 = time.perf_counter()
                p = subprocess.run(
                    cbase + ["batch", tab_urls[0], json.dumps(steps), "--wait-until", "submitted:ORD-", "--snapshot", "--compact", "--diff", "--interactive"],
                    capture_output=True, text=True, timeout=15,
                )
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "[unsettled]" not in p.stdout and "Review ORD-" in p.stdout:
                    ok += 1
            t4["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for i in range(runs):
                reset_react_tab()
                steps = [
                    {"op": "fill", "values": {"customer-name": f"Pipe {i}", "customer-email": f"p{i}@test.se", "plan-select": "pro", "order-notes": f"Note {i}"}, "checks": ["ship-express", "agree-terms"]},
                    {"op": "click", "selector": "#apply-async", "css": True},
                ]
                t0 = time.perf_counter()
                r = pipe.call(["batch", tab_urls[0], json.dumps(steps), "--wait-until", "submitted:ORD-", "--snapshot", "--compact", "--diff", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and "[unsettled]" not in out and "Review ORD-" in out:
                    ok += 1
            t4["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            # T4b: chrome-ctl pipe using explicit --settle adaptive (no text predicate) for transparency
            lats, bts, ok = [], [], 0
            for i in range(runs):
                reset_react_tab()
                steps = [
                    {"op": "fill", "values": {"customer-name": f"Ad {i}", "customer-email": f"a{i}@test.se", "plan-select": "pro", "order-notes": f"Note {i}"}, "checks": ["ship-express", "agree-terms"]},
                    {"op": "click", "selector": "#apply-async", "css": True},
                ]
                t0 = time.perf_counter()
                r = pipe.call(["batch", tab_urls[0], json.dumps(steps), "--settle", "adaptive", "--snapshot", "--compact", "--diff", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and "[unsettled]" not in out and "Review ORD-" in out:
                    ok += 1
            tasks["T4b_form_adaptive"] = {"chrome_ctl_pipe": summarize(lats, bts, 1, ok, runs)}

            if pup is not None:
                lats, bts, ok = [], [], 0
                for i in range(runs):
                    reset_react_tab()
                    t0 = time.perf_counter()
                    r = pup.call({"op": "form_e2e", "needle": "/tab/0", "name": f"Pup {i}", "email": f"pup{i}@test.se", "notes": f"Note {i}"})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and "submitted:ORD-" in out:
                        ok += 1
                t4["puppeteer"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for i in range(runs):
                pw.call({"op": "reset", "needle": "/tab/0"})
                t0 = time.perf_counter()
                r = pw.call({"op": "form_e2e", "needle": "/tab/0", "name": f"PW {i}", "email": f"pw{i}@test.se", "notes": f"Note {i}"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and "submitted:ORD-" in out:
                    ok += 1
            t4["playwright"] = summarize(lats, bts, 1, ok, runs)

            select_ab_tab(ab_react_tab0)
            lats, bts, ok = [], [], 0
            for i in range(runs):
                reset_react_tab()
                subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "snapshot", "-i", "-c"], capture_output=True, text=True, timeout=15)
                batch_cmds = [
                    ["fill", "#customer-name", f"AB {i}"],
                    ["fill", "#customer-email", f"ab{i}@test.se"],
                    ["select", "#plan-select", "pro"],
                    ["check", "#ship-express"],
                    ["check", "#agree-terms"],
                    ["fill", "#order-notes", f"Note {i}"],
                    ["click", "#apply-async"],
                    ["wait", "--text", "submitted:ORD-"],
                    ["diff", "snapshot", "-i", "-c"],
                ]
                t0 = time.perf_counter()
                p = subprocess.run(
                    [ab_bin, "--session", ab_sess, "--cdp", str(cport), "batch", "--bail"],
                    input=json.dumps(batch_cmds), capture_output=True, text=True, timeout=20,
                )
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and "submitted:ORD-" in p.stdout:
                    ok += 1
            t4["agent_browser"] = summarize(lats, bts, 1, ok, runs)

            mcp.call_tool("select_page", {"pageId": mcp_react_id, "bringToFront": True})
            lats, bts, ok = [], [], 0
            for i in range(runs):
                reset_react_tab()
                base_sn, base_ok = mcp.call_tool("take_snapshot", {"pageId": mcp_react_id})
                assert base_ok, base_sn
                u_name = find_mcp_uid(base_sn, "textbox", "Customer Name")
                u_email = find_mcp_uid(base_sn, "textbox", "Customer Email")
                u_plan = find_mcp_uid(base_sn, "combobox", "Plan")
                u_notes = find_mcp_uid(base_sn, "textbox", "Order Notes")
                u_radio = find_mcp_uid(base_sn, "radio", "Express")
                u_agree = find_mcp_uid(base_sn, "checkbox", "Agree to terms")
                u_submit = find_mcp_uid(base_sn, "button", "Apply Async")

                t0 = time.perf_counter()
                o1, k1 = mcp.call_tool("fill_form", {"pageId": mcp_react_id, "elements": [
                    {"uid": u_name, "value": f"MCP {i}"},
                    {"uid": u_email, "value": f"mcp{i}@test.se"},
                    {"uid": u_plan, "value": "Pro"},
                    {"uid": u_notes, "value": f"Note {i}"},
                    {"uid": u_radio, "value": "true"},
                    {"uid": u_agree, "value": "true"},
                ]})
                o2, k2 = mcp.call_tool("click", {"pageId": mcp_react_id, "uid": u_submit})
                o3, k3 = mcp.call_tool("wait_for", {"pageId": mcp_react_id, "text": ["submitted:ORD-"]})
                tot_txt = o1 + o2 + o3
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(tot_txt.encode()))
                if k1 and k2 and k3 and "submitted:ORD-" in o3 and "Review ORD-" in o3:
                    ok += 1
            t4["chrome_devtools_mcp"] = summarize(lats, bts, 3, ok, runs)
            tasks["T4_react_form_e2e"] = t4

            # ================================================================
            # T5: Single React state toggle + delta snapshot
            # chrome-ctl uses explicit --settle immediate (1-call parity with Kitsuvo/Raw CDP/Puppeteer),
            # while T5c_adaptive_settle also reports default --settle adaptive (20ms quiet window).
            # ================================================================
            t5: dict[str, Any] = {}

            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                p = subprocess.run(
                    cbase + ["click", tab_urls[0], "#notify-switch", "--css", "--settle", "immediate", "--snapshot", "--compact", "--diff", "--interactive"],
                    capture_output=True, text=True, timeout=10,
                )
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and check_cctl_switch_state(p.stdout, exp_on):
                    ok += 1
            t5["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                r = pipe.call(["click", tab_urls[0], "#notify-switch", "--css", "--settle", "immediate", "--snapshot", "--compact", "--diff", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and check_cctl_switch_state(out, exp_on):
                    ok += 1
            t5["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            # T5c: default --settle adaptive (20ms quiet window) reported transparently alongside T5
            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                r = pipe.call(["click", tab_urls[0], "#notify-switch", "--css", "--settle", "adaptive", "--snapshot", "--compact", "--diff", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and check_cctl_switch_state(out, exp_on):
                    ok += 1
            tasks["T5c_adaptive_settle"] = {"chrome_ctl_pipe": summarize(lats, bts, 1, ok, runs)}

            # T5b: chrome-ctl pipe 1-call --settle immediate vs raw_cdp_same_js 2-call click+diff
            tasks["T5b_sync_click_diff"] = {"chrome_ctl_pipe": t5["chrome_ctl_pipe"]}

            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                r1 = raw.call({"op": "same_js_click", "needle": "/tab/0", "selector": "#notify-switch"})
                r2 = raw.call({"op": "same_js_snap_diff", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out1 = str(r1.get("out", ""))
                out2 = str(r2.get("out", ""))
                bts.append(len((out1 + out2).encode()))
                if r1.get("ok") and r2.get("ok") and check_cctl_switch_state(out2, exp_on):
                    ok += 1
            tasks["T5b_sync_click_diff"]["raw_cdp_same_js"] = summarize(lats, bts, 2, ok, runs)

            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                r = raw.call({"op": "delta_toggle", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and check_json_ax_switch_state(out, exp_on):
                    ok += 1
            t5["raw_cdp"] = summarize(lats, bts, 2, ok, runs)

            if pup is not None:
                reset_react_tab()
                lats, bts, ok = [], [], 0
                for i in range(runs):
                    exp_on = (i % 2 == 0)
                    t0 = time.perf_counter()
                    r = pup.call({"op": "delta_toggle", "needle": "/tab/0"})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and check_json_ax_switch_state(out, exp_on):
                        ok += 1
                t5["puppeteer"] = summarize(lats, bts, 1, ok, runs)

            reset_react_tab()
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                r = pw.call({"op": "delta_toggle", "needle": "/tab/0"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                exp_banner = "alerts:on" if exp_on else "alerts:off"
                sw_ok = ('switch "Live Alerts" [checked]' in out) if exp_on else ('switch "Live Alerts"' in out and 'switch "Live Alerts" [checked]' not in out)
                if r.get("ok") and exp_banner in out and sw_ok:
                    ok += 1
            t5["playwright"] = summarize(lats, bts, 1, ok, runs)

            reset_react_tab()
            select_ab_tab(ab_react_tab0)
            subprocess.run([ab_bin, "--session", ab_sess, "--cdp", str(cport), "snapshot", "-i", "-c"], capture_output=True, text=True, timeout=15)
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                p = subprocess.run(
                    [ab_bin, "--session", ab_sess, "--cdp", str(cport), "batch", "--bail"],
                    input=json.dumps([["click", "#notify-switch"], ["diff", "snapshot", "-i", "-c"]]),
                    capture_output=True, text=True, timeout=15,
                )
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                exp_banner = "alerts:on" if exp_on else "alerts:off"
                added_lines = [ln for ln in p.stdout.splitlines() if ln.startswith("+")]
                sw_line_ok = any(
                    "Live Alerts" in ln and (("[checked]" in ln) if exp_on else ("[checked]" not in ln))
                    for ln in added_lines
                )
                banner_ok = any(exp_banner in ln for ln in added_lines)
                if p.returncode == 0 and (sw_line_ok or banner_ok):
                    ok += 1
            t5["agent_browser"] = summarize(lats, bts, 1, ok, runs)

            reset_react_tab()
            base_sn, base_ok = mcp.call_tool("take_snapshot", {"pageId": mcp_react_id})
            assert base_ok, base_sn
            u_sw = find_mcp_uid(base_sn, "switch", "Live Alerts")
            lats, bts, ok = [], [], 0
            for i in range(runs):
                exp_on = (i % 2 == 0)
                t0 = time.perf_counter()
                out, is_ok = mcp.call_tool("click", {"pageId": mcp_react_id, "uid": u_sw, "includeSnapshot": True})
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(out.encode()))
                exp_banner = "alerts:on" if exp_on else "alerts:off"
                sw_ok = ('switch "Live Alerts" checked' in out) if exp_on else ('switch "Live Alerts"' in out and 'switch "Live Alerts" checked' not in out)
                if is_ok and exp_banner in out and sw_ok:
                    ok += 1
                    u_sw = find_mcp_uid(out, "switch", "Live Alerts")
            t5["chrome_devtools_mcp"] = summarize(lats, bts, 1, ok, runs)
            tasks["T5_delta_update"] = t5

            # ================================================================
            # T6: Snapshot all 4 React tabs simultaneously
            # ================================================================
            # Filter to "/tab/" so every tool snapshots the exact 4 React tabs while Wikipedia stays open for PinchTab.
            t6: dict[str, Any] = {}

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run(cbase + ["snapshot-all", "/tab/", "--compact", "--interactive"], capture_output=True, text=True, timeout=15)
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and p.stdout.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["chrome_ctl_cli"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pipe.call(["snapshot-all", "/tab/", "--compact", "--interactive"])
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("stdout", ""))
                bts.append(len(out.encode()))
                if r.get("exit") == 0 and out.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["chrome_ctl_pipe"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "same_js_parallel_4", "needle": "/tab/"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and r.get("count") == 4 and out.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["raw_cdp_same_js"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = raw.call({"op": "parallel_4", "needle": "/tab/"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and r.get("count") == 4 and out.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["raw_cdp"] = summarize(lats, bts, 1, ok, runs)

            if pup is not None:
                lats, bts, ok = [], [], 0
                for _ in range(runs):
                    t0 = time.perf_counter()
                    r = pup.call({"op": "parallel_4", "needle": "/tab/"})
                    lats.append((time.perf_counter() - t0) * 1000.0)
                    out = str(r.get("out", ""))
                    bts.append(len(out.encode()))
                    if r.get("ok") and r.get("count") == 4 and out.count("React 19 Order Console") >= 4:
                        ok += 1
                t6["puppeteer"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                r = pw.call({"op": "parallel_4", "needle": "/tab/"})
                lats.append((time.perf_counter() - t0) * 1000.0)
                out = str(r.get("out", ""))
                bts.append(len(out.encode()))
                if r.get("ok") and r.get("count") == 4 and out.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["playwright"] = summarize(lats, bts, 1, ok, runs)

            ab_4cmds: list[list[str]] = []
            for tid in ab_react_tabs[:4]:
                ab_4cmds.append(["tab", tid])
                ab_4cmds.append(["snapshot", "-i", "-c"])
            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                p = subprocess.run(
                    [ab_bin, "--session", ab_sess, "--cdp", str(cport), "batch", "--bail"],
                    input=json.dumps(ab_4cmds), capture_output=True, text=True, timeout=25,
                )
                lats.append((time.perf_counter() - t0) * 1000.0)
                bts.append(len(p.stdout.encode()))
                if p.returncode == 0 and p.stdout.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["agent_browser"] = summarize(lats, bts, 1, ok, runs)

            lats, bts, ok = [], [], 0
            for _ in range(runs):
                t0 = time.perf_counter()
                outs = mcp.call_tools_pipelined([("take_snapshot", {"pageId": pid}) for pid in mcp_react_ids[:4]])
                lats.append((time.perf_counter() - t0) * 1000.0)
                joined = "\n".join(txt for txt, _ in outs)
                bts.append(len(joined.encode()))
                if all(k for _, k in outs) and joined.count("React 19 Order Console") >= 4:
                    ok += 1
            t6["chrome_devtools_mcp"] = summarize(lats, bts, 4, ok, runs)
            tasks["T6_parallel_4tabs"] = t6
            results["tasks"] = tasks

            # ================================================================
            # Optional Phase B: PinchTab (attached to the EXACT same Chrome via --cdp-attach, HTTP keep-alive)
            # Run after core tools so PinchTab's helper tab never perturbs T1 tab counts.
            # ================================================================
            if has_pinchtab:
                pt_port = free_port()
                pt_tok = f"bench-tok-{pt_port}"
                pt_cfg_path = Path(td) / "pt.json"
                pt_cfg_path.write_text(json.dumps({
                    "configVersion": "0.8.0",
                    "server": {"port": str(pt_port), "bind": "127.0.0.1", "token": pt_tok, "stateDir": f"{td}/pt-state"},
                    "security": {
                        "allowedDomains": ["127.0.0.1", "localhost", "::1", "en.wikipedia.org"],
                        "idpi": {"enabled": False, "strictMode": False, "scanContent": False, "wrapContent": False},
                    },
                }), encoding="utf-8")
                pt_env = dict(os.environ, PINCHTAB_TOKEN=pt_tok, PINCHTAB_CONFIG=str(pt_cfg_path))
                pt_log_path = Path(td) / "pt.log"
                pt_log_f = open(pt_log_path, "w", encoding="utf-8")
                pt_proc = subprocess.Popen(
                    [pt_bin, "bridge", "--cdp-attach", f"http://127.0.0.1:{cport}", "--port", str(pt_port), "--bind", "127.0.0.1", "--log-level", "error"],
                    stdout=subprocess.DEVNULL, stderr=pt_log_f, text=True, env=pt_env,
                )
                pt_log_f.close()
                pt_hdr = {"Authorization": f"Bearer {pt_tok}"}
                pt_conn = http.client.HTTPConnection("127.0.0.1", pt_port, timeout=15)

                def pt_req(method: str, path: str, payload: dict[str, Any] | None = None) -> tuple[int, str]:
                    hdr = dict(pt_hdr)
                    body = None
                    if payload is not None:
                        body = json.dumps(payload)
                        hdr["Content-Type"] = "application/json"
                    pt_conn.request(method, path, body=body, headers=hdr)
                    resp = pt_conn.getresponse()
                    return resp.status, resp.read().decode("utf-8", "replace")

                pt_tabs_list: list[dict[str, Any]] = []
                for _ in range(80):
                    try:
                        st_code, raw_t = pt_req("GET", "/tabs")
                        if st_code == 200:
                            pt_tabs_list = json.loads(raw_t).get("tabs", [])
                            if any("/tab/0" in t.get("url", "") for t in pt_tabs_list):
                                break
                    except Exception:
                        pt_conn = http.client.HTTPConnection("127.0.0.1", pt_port, timeout=15)
                    time.sleep(0.05)

                pt_react_ids = [t["id"] for t in pt_tabs_list if "/tab/" in t.get("url", "")]
                pt_wiki_id = next((t["id"] for t in pt_tabs_list if "wikipedia.org" in t.get("url", "")), None)

                if not pt_react_ids:
                    results["meta"]["pinchtab_error"] = "PinchTab bridge did not expose /tab/0 within 4s"
                    for tk in ("T1_tabs", "T2_snap_react", "T5_delta_update", "T6_parallel_4tabs"):
                        tasks[tk]["pinchtab"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                    if wiki_open and "T3_snap_wiki_full" in tasks:
                        tasks["T3_snap_wiki_full"]["pinchtab"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                else:
                    pt_tab0 = next((t["id"] for t in pt_tabs_list if t.get("url", "").rstrip("/").endswith("/tab/0")), pt_react_ids[0])

                    # PinchTab T1_tabs
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        sc, out = pt_req("GET", "/tabs")
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if sc == 200 and "/tab/0" in out and "/tab/3" in out:
                            ok += 1
                    tasks["T1_tabs"]["pinchtab"] = summarize(lats, bts, 1, ok, runs)

                    # PinchTab T2_snap_react
                    reset_react_tab()
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        sc, out = pt_req("GET", f"/snapshot?tabId={pt_tab0}&format=compact&filter=interactive")
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if sc == 200 and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                            ok += 1
                    tasks["T2_snap_react"]["pinchtab"] = summarize(lats, bts, 1, ok, runs)

                    # PinchTab T3_snap_wiki_full
                    if wiki_open and "T3_snap_wiki_full" in tasks:
                        if not pt_wiki_id:
                            tasks["T3_snap_wiki_full"]["pinchtab"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                        else:
                            lats, bts, ok = [], [], 0
                            for _ in range(runs):
                                t0 = time.perf_counter()
                                sc, out = pt_req("GET", f"/snapshot?tabId={pt_wiki_id}&format=compact&filter=interactive")
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(len(out.encode()))
                                if sc == 200 and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                                    ok += 1
                            tasks["T3_snap_wiki_full"]["pinchtab"] = summarize(lats, bts, 1, ok, runs)

                    # PinchTab T5_delta_update: use JSON diff=true (true minimal delta, unlike format=compact which dumps all nodes)
                    # and strictly verify the toggled checked state inside PinchTab's own diff payload.
                    reset_react_tab()
                    sc_b, base_pt = pt_req("GET", f"/snapshot?tabId={pt_tab0}&filter=interactive")
                    sw_ref = ""
                    try:
                        if sc_b == 200:
                            base_obj = json.loads(base_pt)
                            sw_ref = next(
                                (str(n.get("ref", "")) for n in (base_obj.get("nodes") or []) if n.get("name") == "Live Alerts"),
                                "",
                            )
                    except Exception as e:
                        results["meta"]["pinchtab_t5_error"] = f"baseline parse failed: {e}"
                    if not sw_ref:
                        results["meta"].setdefault("pinchtab_t5_error", f"Live Alerts ref not found (status={sc_b})")
                        tasks["T5_delta_update"]["pinchtab"] = summarize([0.0] * runs, [0] * runs, 2, 0, runs)
                    else:
                        lats, bts, ok = [], [], 0
                        for i in range(runs):
                            exp_on = (i % 2 == 0)
                            t0 = time.perf_counter()
                            sc1, o1 = pt_req("POST", "/action", {"tabId": pt_tab0, "kind": "click", "ref": sw_ref})
                            sc2, o2 = pt_req("GET", f"/snapshot?tabId={pt_tab0}&filter=interactive&diff=true")
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            bts.append(len((o1 + o2).encode()))
                            if sc1 == 200 and sc2 == 200:
                                try:
                                    d = json.loads(o2)
                                    nodes = (d.get("changed") or []) + (d.get("added") or [])
                                    sw_nodes = [n for n in nodes if n.get("name") == "Live Alerts" and n.get("role") == "switch"]
                                    if sw_nodes:
                                        sn = sw_nodes[0]
                                        has_chk = "checked" in sn
                                        chk = sn.get("checked")
                                        # PinchTab emits checked="true" when on, and either "false"/False or omits "checked" when off; reject null/"mixed".
                                        if exp_on:
                                            state_ok = (chk is True) or (chk == "true")
                                        else:
                                            state_ok = (not has_chk) or (chk is False) or (chk == "false")
                                        if state_ok:
                                            ok += 1
                                except Exception:
                                    pass
                        tasks["T5_delta_update"]["pinchtab"] = summarize(lats, bts, 2, ok, runs)

                    # PinchTab T6_parallel_4tabs (4 concurrent HTTP requests against bridge)
                    def pt_fetch_one(tid: str) -> tuple[int, str]:
                        c = http.client.HTTPConnection("127.0.0.1", pt_port, timeout=15)
                        try:
                            c.request("GET", f"/snapshot?tabId={tid}&format=compact&filter=interactive", headers=pt_hdr)
                            resp = c.getresponse()
                            return resp.status, resp.read().decode("utf-8", "replace")
                        finally:
                            c.close()

                    lats, bts, ok = [], [], 0
                    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            res4 = list(pool.map(pt_fetch_one, pt_react_ids[:4]))
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            joined = "\n---\n".join(txt for _, txt in res4)
                            bts.append(len(joined.encode()))
                            if all(sc == 200 for sc, _ in res4) and joined.count("React 19 Order Console") >= 4:
                                ok += 1
                    tasks["T6_parallel_4tabs"]["pinchtab"] = summarize(lats, bts, 4, ok, runs)
                pt_conn.close()

            # ================================================================
            # Optional Phase C: FGP Browser (Rust + CDP Unix-socket daemon, --channel chrome)
            # Measured via CLI commands against its warm daemon socket on the same React 19 server & live Wikipedia.
            # ================================================================
            if has_fgp:
                fgp_sock = f"{td}/fgp.sock"
                fgp_log_path = Path(td) / "fgp.log"
                fgp_log_f = open(fgp_log_path, "w", encoding="utf-8")
                fgp_proc = subprocess.Popen(
                    [fgp_bin, "start", "-f", "-s", fgp_sock, "--channel", "chrome"],
                    stdout=fgp_log_f, stderr=fgp_log_f, text=True,
                )
                fgp_log_f.close()
                for _ in range(80):
                    if os.path.exists(fgp_sock) or fgp_proc.poll() is not None:
                        break
                    time.sleep(0.05)
                if not os.path.exists(fgp_sock):
                    err_txt = fgp_log_path.read_text(encoding="utf-8", errors="replace").strip() if fgp_log_path.exists() else ""
                    results["meta"]["fgp_error"] = err_txt or "FGP Browser daemon socket did not appear within 4s"
                    tasks["T2_snap_react"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                    tasks["T5_delta_update"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 2, 0, runs)
                    if wiki_open and "T3_snap_wiki_full" in tasks:
                        tasks["T3_snap_wiki_full"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                else:
                    try:
                        p_fo = subprocess.run([fgp_bin, "open", "-s", fgp_sock, tab_urls[0]], capture_output=True, text=True, timeout=20)
                        fgp_open_ok = (p_fo.returncode == 0)
                        fgp_open_err = (p_fo.stderr or p_fo.stdout).strip() or f"exit {p_fo.returncode}"
                    except subprocess.TimeoutExpired:
                        fgp_open_ok = False
                        fgp_open_err = "FGP open timed out after 20s"
                    if not fgp_open_ok:
                        results["meta"]["fgp_error"] = fgp_open_err
                        tasks["T2_snap_react"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                        tasks["T5_delta_update"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 2, 0, runs)
                        if wiki_open and "T3_snap_wiki_full" in tasks:
                            tasks["T3_snap_wiki_full"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                    else:
                        time.sleep(0.25)

                        # FGP T2_snap_react
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            try:
                                p = subprocess.run([fgp_bin, "snapshot", "-s", fgp_sock], capture_output=True, text=True, timeout=15)
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(len(p.stdout.encode()))
                                if p.returncode == 0 and "Customer Name" in p.stdout and "Apply Async" in p.stdout and "Review SKU-1025" in p.stdout:
                                    ok += 1
                            except subprocess.TimeoutExpired:
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(0)
                        tasks["T2_snap_react"]["fgp_browser"] = summarize(lats, bts, 1, ok, runs)

                        # FGP T5_delta_update (click #notify-switch + snapshot)
                        try:
                            subprocess.run([fgp_bin, "click", "-s", fgp_sock, "#reset-app"], capture_output=True, text=True, timeout=10)
                        except subprocess.TimeoutExpired:
                            pass
                        lats, bts, ok = [], [], 0
                        for i in range(runs):
                            exp_on = (i % 2 == 0)
                            t0 = time.perf_counter()
                            try:
                                p1 = subprocess.run([fgp_bin, "click", "-s", fgp_sock, "#notify-switch"], capture_output=True, text=True, timeout=15)
                                p2 = subprocess.run([fgp_bin, "snapshot", "-s", fgp_sock], capture_output=True, text=True, timeout=15)
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(len((p1.stdout + p2.stdout).encode()))
                                if p1.returncode == 0 and p2.returncode == 0 and check_json_ax_switch_state(p2.stdout, exp_on):
                                    ok += 1
                            except subprocess.TimeoutExpired:
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(0)
                        tasks["T5_delta_update"]["fgp_browser"] = summarize(lats, bts, 2, ok, runs)

                        # FGP T3_snap_wiki_full
                        if wiki_open and "T3_snap_wiki_full" in tasks:
                            try:
                                p_wo = subprocess.run([fgp_bin, "open", "-s", fgp_sock, WIKI_URL], capture_output=True, text=True, timeout=30)
                                fgp_wiki_ok = (p_wo.returncode == 0)
                                fgp_wiki_err = (p_wo.stderr or p_wo.stdout).strip() or f"exit {p_wo.returncode}"
                            except subprocess.TimeoutExpired:
                                fgp_wiki_ok = False
                                fgp_wiki_err = "FGP Wikipedia open timed out after 30s"
                            if not fgp_wiki_ok:
                                results["meta"]["fgp_wiki_error"] = fgp_wiki_err
                                tasks["T3_snap_wiki_full"]["fgp_browser"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                            else:
                                time.sleep(0.5)
                                lats, bts, ok = [], [], 0
                                for _ in range(runs):
                                    t0 = time.perf_counter()
                                    try:
                                        p = subprocess.run([fgp_bin, "snapshot", "-s", fgp_sock], capture_output=True, text=True, timeout=25)
                                        lats.append((time.perf_counter() - t0) * 1000.0)
                                        bts.append(len(p.stdout.encode()))
                                        if p.returncode == 0 and WIKI_START_MARKER in p.stdout and WIKI_END_MARKER in p.stdout:
                                            ok += 1
                                    except subprocess.TimeoutExpired:
                                        lats.append((time.perf_counter() - t0) * 1000.0)
                                        bts.append(0)
                                tasks["T3_snap_wiki_full"]["fgp_browser"] = summarize(lats, bts, 1, ok, runs)

                    try:
                        subprocess.run([fgp_bin, "stop", "-s", fgp_sock], capture_output=True, timeout=10)
                    except Exception:
                        pass

            # ================================================================
            # Optional Phase D: browser-ai (phanngoc/browser-ai pure Go + CDP)
            # Run last because browser.NewOnSession applies 1280x900 viewport emulation.
            # Note: browser-ai's snapshot.js extracts viewport-visible actions only.
            # ================================================================
            if has_bai:
                try:
                    bai = BrowserAIWorker(bai_bin, cport)
                except Exception as e:
                    results["meta"]["browser_ai_error"] = str(e)
                    print(f"browser-ai error: {e}", file=sys.stderr)
                    for tk, tc in (("T0_cdp_rtt", 1), ("T1_tabs", 1), ("T2_snap_react", 1), ("T5_delta_update", 2), ("T6_parallel_4tabs", 1)):
                        tasks[tk]["browser_ai"] = summarize([0.0] * runs, [0] * runs, tc, 0, runs)
                    if wiki_open:
                        tasks["T3c_wiki_viewport"] = {"browser_ai": summarize([0.0] * runs, [0] * runs, 1, 0, runs)}
                else:
                    # browser-ai T0_cdp_rtt
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = bai.call({"op": "rtt", "needle": "/tab/0"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and out == "1":
                            ok += 1
                    tasks["T0_cdp_rtt"]["browser_ai"] = summarize(lats, bts, 1, ok, runs)

                    # browser-ai T1_tabs
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = bai.call({"op": "tabs"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and "/tab/0" in out and "/tab/3" in out:
                            ok += 1
                    tasks["T1_tabs"]["browser_ai"] = summarize(lats, bts, 1, ok, runs)

                    # browser-ai T2_snap_react (viewport-visible controls on 1280x900)
                    reset_react_tab()
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = bai.call({"op": "observe", "needle": "/tab/0"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and "Customer Name" in out and "Apply Async" in out and "Live Alerts" in out:
                            ok += 1
                    tasks["T2_snap_react"]["browser_ai"] = summarize(lats, bts, 1, ok, runs)

                    # browser-ai T3c_wiki_viewport (snapshot.js filters strictly to viewport, not full-page footer)
                    if wiki_open:
                        lats, bts, ok = [], [], 0
                        for _ in range(runs):
                            t0 = time.perf_counter()
                            r = bai.call({"op": "observe", "needle": "wikipedia.org"})
                            lats.append((time.perf_counter() - t0) * 1000.0)
                            out = str(r.get("out", ""))
                            bts.append(len(out.encode()))
                            if r.get("ok") and "WebAssembly" in out and '"actions":[' in out:
                                ok += 1
                        tasks["T3c_wiki_viewport"] = {"browser_ai": summarize(lats, bts, 1, ok, runs)}

                    # browser-ai T5_delta_update (Act click + Observe with built-in settleJS; strict verification of checked state)
                    reset_react_tab()
                    bai.call({"op": "observe", "needle": "/tab/0"})
                    lats, bts, ok = [], [], 0
                    for i in range(runs):
                        exp_on = (i % 2 == 0)
                        t0 = time.perf_counter()
                        r = bai.call({"op": "toggle", "needle": "/tab/0", "label": "Live Alerts"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok"):
                            try:
                                pg = json.loads(out)
                                sw = [a for a in (pg.get("actions") or []) if "Live Alerts" in str(a.get("label", ""))]
                                if sw and str(sw[0].get("checked", "")).lower() == ("true" if exp_on else "false"):
                                    ok += 1
                            except Exception:
                                pass
                    tasks["T5_delta_update"]["browser_ai"] = summarize(lats, bts, 2, ok, runs)

                    # browser-ai T6_parallel_4tabs (4 concurrent Go goroutines calling Observe)
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        r = bai.call({"op": "parallel_4", "needle": "/tab/"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        out = str(r.get("out", ""))
                        bts.append(len(out.encode()))
                        if r.get("ok") and r.get("count") == 4 and out.count("React 19 Order Console") >= 4:
                            ok += 1
                    tasks["T6_parallel_4tabs"]["browser_ai"] = summarize(lats, bts, 1, ok, runs)

            # ================================================================
            # Optional Phase E: Kitsuvo (native WebKit + stdio MCP, separate headless profile)
            # Runs against the exact same local React 19 HTTP server & live Wikipedia URL.
            # ================================================================
            if has_kitsuvo and kitsuvo_bin:
                try:
                    kitsuvo = KitsuvoMCPClient(kitsuvo_bin, Path(td) / "kitsuvo.log")
                    results["startup_and_schema"]["kitsuvo"] = {
                        "connect_ms": round(kitsuvo.init_ms, 2),
                        "tool_count": kitsuvo.tool_count,
                        "schema_bytes": kitsuvo.schema_bytes,
                        "schema_tokens_est": kitsuvo.schema_tokens,
                    }
                    k_react_tabs: list[int] = []
                    for u in tab_urls:
                        k_react_tabs.append(kitsuvo.open_tab(u, wait_text="Customer Name", timeout_ms=15000))
                    # Close initial start-page tab 1 so tab count matches Chrome (5 with Wiki, 4 without).
                    close_out, close_ok = kitsuvo.call_tool("browser_tabs", {"action": "close", "tab": 1})
                    if not close_ok:
                        raise RuntimeError(f"kitsuvo failed to close start tab 1: {close_out[:200]}")
                    k_tab0 = k_react_tabs[0]
                    k_wiki_tab: int | None = None
                    if wiki_open and "T3_snap_wiki_full" in tasks:
                        k_wiki_tab = kitsuvo.open_tab(WIKI_URL, wait_text=WIKI_END_MARKER, timeout_ms=30000)

                    # Kitsuvo T0_cdp_rtt (JS eval("1") over stdio MCP)
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        out, is_ok = kitsuvo.call_tool("browser_evaluate", {"tab": k_tab0, "expression": "1", "output": "none"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and out.strip() == "1":
                            ok += 1
                    tasks["T0_cdp_rtt"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Kitsuvo T1_tabs
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        out, is_ok = kitsuvo.call_tool("browser_tabs", {"action": "list"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and all(f"/tab/{j}" in out for j in range(4)) and (not wiki_open or "wikipedia.org" in out):
                            ok += 1
                    tasks["T1_tabs"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Kitsuvo T2_snap_react
                    lats, bts, ok = [], [], 0
                    k_base_snap = ""
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        out, is_ok = kitsuvo.call_tool("browser_snapshot", {"tab": k_tab0, "output": "full"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and "Customer Name" in out and "Apply Async" in out and "Review SKU-1025" in out:
                            ok += 1
                            if not k_base_snap:
                                k_base_snap = out
                    tasks["T2_snap_react"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Kitsuvo T3_snap_wiki_full
                    if wiki_open and "T3_snap_wiki_full" in tasks:
                        if k_wiki_tab is None:
                            tasks["T3_snap_wiki_full"]["kitsuvo"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)
                        else:
                            lats, bts, ok = [], [], 0
                            for _ in range(runs):
                                t0 = time.perf_counter()
                                out, is_ok = kitsuvo.call_tool("browser_snapshot", {"tab": k_wiki_tab, "output": "full", "max_chars": 400000})
                                lats.append((time.perf_counter() - t0) * 1000.0)
                                bts.append(len(out.encode()))
                                if is_ok and WIKI_START_MARKER in out and WIKI_END_MARKER in out:
                                    ok += 1
                            tasks["T3_snap_wiki_full"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Extract stable refs from baseline React snapshot
                    def _kref(pat: str, src: str) -> str:
                        m = re.search(pat, src)
                        if not m:
                            raise RuntimeError(f"kitsuvo ref not found for {pat!r}")
                        return m.group(1)

                    kr_name = _kref(r'textbox "Customer Name" \[ref=(e\d+)\]', k_base_snap)
                    kr_email = _kref(r'textbox "Customer Email" \[ref=(e\d+)\]', k_base_snap)
                    kr_plan = _kref(r'combobox "Plan" \[ref=(e\d+)\]', k_base_snap)
                    kr_exp = _kref(r'radio "Express" \[ref=(e\d+)\]', k_base_snap)
                    kr_terms = _kref(r'checkbox "Agree to terms" \[ref=(e\d+)\]', k_base_snap)
                    kr_notes = _kref(r'textbox "Order Notes" \[ref=(e\d+)\]', k_base_snap)
                    kr_sw = _kref(r'switch "Live Alerts" \[ref=(e\d+)\]', k_base_snap)
                    kr_apply = _kref(r'button "Apply Async" \[ref=(e\d+)\]', k_base_snap)
                    kr_reset = _kref(r'button "Reset" \[ref=(e\d+)\]', k_base_snap)

                    # Kitsuvo T4_react_form_e2e (strongest native 1-call mode: browser_batch + wait_until)
                    lats, bts, ok = [], [], 0
                    for i in range(runs):
                        kitsuvo.call_tool("browser_click", {"tab": k_tab0, "ref": kr_reset, "output": "none"})
                        t0 = time.perf_counter()
                        out, is_ok = kitsuvo.call_tool("browser_batch", {
                            "tab": k_tab0,
                            "output": "changed",
                            "steps": [
                                {"tool": "type", "arguments": {"ref": kr_name, "text": "Ada Lovelace"}},
                                {"tool": "type", "arguments": {"ref": kr_email, "text": "ada@example.com"}},
                                {"tool": "select", "arguments": {"ref": kr_plan, "values": ["pro"]}},
                                {"tool": "click", "arguments": {"ref": kr_exp}},
                                {"tool": "click", "arguments": {"ref": kr_terms}},
                                {"tool": "type", "arguments": {"ref": kr_notes, "text": f"run {i}"}},
                                {"tool": "click", "arguments": {"ref": kr_apply, "wait_until": {"text": "submitted:ORD-"}}},
                            ],
                        })
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and "submitted:ORD-" in out and "Ada Lovelace" in out:
                            ok += 1
                    tasks["T4_react_form_e2e"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Kitsuvo T5_delta_update (1-call browser_click with output="changed")
                    kitsuvo.call_tool("browser_click", {"tab": k_tab0, "ref": kr_reset, "output": "none"})
                    kitsuvo.call_tool("browser_snapshot", {"tab": k_tab0, "output": "full"})
                    lats, bts, ok = [], [], 0
                    for i in range(runs):
                        exp_on = (i % 2 == 0)
                        t0 = time.perf_counter()
                        out, is_ok = kitsuvo.call_tool("browser_click", {"tab": k_tab0, "ref": kr_sw, "output": "changed"})
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        bts.append(len(out.encode()))
                        if is_ok and check_kitsuvo_switch_state(out, exp_on):
                            ok += 1
                    tasks["T5_delta_update"]["kitsuvo"] = summarize(lats, bts, 1, ok, runs)

                    # Kitsuvo T6_parallel_4tabs (4 pipelined browser_snapshot calls)
                    lats, bts, ok = [], [], 0
                    for _ in range(runs):
                        t0 = time.perf_counter()
                        outs = kitsuvo.call_tools_pipelined([("browser_snapshot", {"tab": t, "output": "full"}) for t in k_react_tabs])
                        lats.append((time.perf_counter() - t0) * 1000.0)
                        joined = "\n".join(txt for txt, _ in outs)
                        bts.append(len(joined.encode()))
                        if len(outs) == 4 and all(k and "React 19 Order Console" in txt for txt, k in outs):
                            ok += 1
                    tasks["T6_parallel_4tabs"]["kitsuvo"] = summarize(lats, bts, 4, ok, runs)
                except Exception as e:
                    results["meta"]["kitsuvo_error"] = str(e)
                    print(f"kitsuvo error: {e}", file=sys.stderr)
                    for tk, tc in (
                        ("T0_cdp_rtt", 1), ("T1_tabs", 1), ("T2_snap_react", 1),
                        ("T4_react_form_e2e", 1), ("T5_delta_update", 1), ("T6_parallel_4tabs", 4),
                    ):
                        if tk in tasks and "kitsuvo" not in tasks[tk]:
                            tasks[tk]["kitsuvo"] = summarize([0.0] * runs, [0] * runs, tc, 0, runs)
                    if wiki_open and "T3_snap_wiki_full" in tasks and "kitsuvo" not in tasks["T3_snap_wiki_full"]:
                        tasks["T3_snap_wiki_full"]["kitsuvo"] = summarize([0.0] * runs, [0] * runs, 1, 0, runs)

            results["tasks"] = tasks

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
            for proc in (pt_proc, fgp_proc, ch):
                if proc is not None:
                    try:
                        proc.terminate()
                        proc.wait(timeout=5)
                    except Exception:
                        try:
                            proc.kill()
                        except Exception:
                            pass
            try:
                srv.shutdown()
            except Exception:
                pass

    print("=== COMPETITOR HEAD-TO-HEAD BENCHMARK ===")
    print(f"Versions: {json.dumps(results['meta'].get('versions', {}))}")
    mcp_sc = results["startup_and_schema"].get("chrome_devtools_mcp", {})
    cc_sc = results["startup_and_schema"].get("chrome_ctl_cli", {})
    k_sc = results["startup_and_schema"].get("kitsuvo")
    k_str = f", kitsuvo={k_sc.get('schema_tokens_est')} tok ({k_sc.get('tool_count')} tools)" if k_sc else ""
    print(f"Upfront schema/help: chrome-devtools-mcp={mcp_sc.get('schema_tokens_est')} tok ({mcp_sc.get('tool_count')} tools){k_str}, chrome-ctl --help={cc_sc.get('help_tokens_est')} tok")
    print()
    header = f"{'Task':<20} {'Tool':<20} {'p50ms':>8} {'95% CI':>15} {'p95ms':>8} {'p99ms':>8} {'bytes':>9} {'~tok':>8} {'calls':>5} {'OK':>7}"
    print(header)
    print("-" * len(header))
    for tname, tmap in results["tasks"].items():
        for tool in ALL_TOOLS_ORDER:
            if tool not in tmap:
                continue
            m = tmap[tool]
            ci = f"[{m['p50_ci95_lo_ms']:.2f},{m['p50_ci95_hi_ms']:.2f}]"
            print(f"{tname:<20} {tool:<20} {m['p50_ms']:8.2f} {ci:>15} {m['p95_ms']:8.2f} {m['p99_ms']:8.2f} {m['bytes']:9d} {m['tokens_est']:8d} {m['tool_calls']:5d} {m['ok']:3d}/{m['runs']:<3d}")
        print()

    if args.json_out:
        out_p = Path(args.json_out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")

    failed_cells: list[str] = []
    for tname, tmap in results["tasks"].items():
        for tool, m in tmap.items():
            if m["ok"] != m["runs"]:
                failed_cells.append(f"{tname} {tool} ok={m['ok']}/{m['runs']}")
    if failed_cells:
        for fc in failed_cells:
            print(f"FAIL: {fc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
