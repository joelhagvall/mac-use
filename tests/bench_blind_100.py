#!/usr/bin/env python3
"""
Deterministic 100-scenario integration suite across Web (Chrome CDP) and native macOS (AX + Vision OCR + OS CLIs).

NOTE: This suite is a deterministic integration and regression harness where Python orchestrates
each scenario through public CLI discovery commands (`snapshot --interactive --compact`, `read`,
`obstacles`, `dismiss`, `screenshot` + Vision `ocr` + `click-xy`/`drag-xy`, `mac-ax-ctl`).
It does NOT measure LLM autonomous generalization from natural language; see `benchmarks/blind_nl_100/`
for the genuinely blind natural-language LLM benchmark with separate Author / Executor / Verifier.

Ten categories x 10 tasks = 100 tasks:
  1. Unseen SaaS SPAs & complex forms (T01-T10)
  2. UI drift & stale-ref self-healing (T11-T20)
  3. Unexpected web obstacles, modals & banners (T21-T30)
  4. Canvas 2D & WebGL visual grounding via Vision OCR + click-xy/drag-xy (T31-T40)
  5. Cross-frame, Shadow DOM, rich editors & redaction (T41-T50)
  6. Multi-tab parallel, network capture & SPA navigation (T51-T60)
  7. Native macOS AppKit / AX workflows on unseen Blind Studio app (T61-T70)
  8. Native macOS unexpected NSAlert sheet self-healing (T71-T80)
  9. Weak-AX custom-drawn native macOS views via live Vision OCR + click-ocr (T81-T90)
 10. Cross-domain Web + OS pipelines, daemon resilience & SUBMIT_GUARD invariants (T91-T100)

All browser mutations run in isolated headless Chrome; clipboard mutations use
CLIP_CTL_PASTEBOARD=mac-use-test-pasteboard; daemons run in isolated temp socket dirs.
"""

from __future__ import annotations

import argparse
import http.server
import json
import os
import platform
import re
import shutil
import signal
import socket
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
sys.path.insert(0, str(REPO / "tests"))

from _bench_common import CHROME_APP, PipeSession, wait_cdp_ready


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


# ---------------------------------------------------------------------------
# Unseen web application pages (served on isolated local HTTP server)
# ---------------------------------------------------------------------------

PAGE_SAAS = """<!doctype html>
<html><head><meta charset="utf-8"><title>Unseen SaaS Console</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 16px; }
  .hidden { display: none; }
  .row { padding: 4px; border-bottom: 1px solid #eee; }
</style></head>
<body>
  <h1>Unseen Workspace Console</h1>
  <div id="wiz-step-1">
    <label for="org-name">Organization</label>
    <input id="org-name" type="text" placeholder="Org name">
    <select id="plan-sel" aria-label="Plan">
      <option value="starter">Starter</option>
      <option value="growth">Growth</option>
      <option value="enterprise">Enterprise</option>
    </select>
    <button id="wiz-next-1" onclick="goStep2()">Continue to Team</button>
  </div>
  <div id="wiz-step-2" class="hidden">
    <label for="team-email">Admin Email</label>
    <input id="team-email" type="email" placeholder="admin@example.com">
    <div id="email-err" class="hidden" role="alert">Invalid email address</div>
    <button id="wiz-validate" onclick="validateStep2()">Validate Email</button>
    <button id="wiz-finish" onclick="finishWizard()">Finish Setup</button>
  </div>
  <div id="wiz-done" class="hidden"><span id="wiz-summary"></span></div>

  <hr>
  <div id="combo-wrap">
    <button id="tz-combo" role="combobox" aria-expanded="false" aria-controls="tz-list" onclick="toggleTz()">Timezone: UTC</button>
    <ul id="tz-list" role="listbox" class="hidden">
      <li role="option" onclick="pickTz('UTC')">UTC</li>
      <li role="option" onclick="pickTz('Europe/Stockholm')">Europe/Stockholm</li>
      <li role="option" onclick="pickTz('America/New_York')">America/New_York</li>
    </ul>
  </div>

  <div id="toggles">
    <button id="sw-alerts" role="switch" aria-checked="false" onclick="toggleSwitch(this)">Email Alerts</button>
    <label><input id="cb-digest" type="checkbox"> Weekly Digest</label>
    <label><input id="rad-fast" type="radio" name="mode" value="fast"> Fast Mode</label>
    <label><input id="rad-safe" type="radio" name="mode" value="safe"> Safe Mode</label>
  </div>

  <div id="async-search">
    <label for="search-box">Find Customer</label>
    <input id="search-box" type="text" oninput="runAsyncSearch(this.value)">
    <div id="search-results"></div>
    <div id="picked-customer">none</div>
  </div>

  <div id="calc-box">
    <input id="qty-range" type="range" min="1" max="100" value="10" oninput="updateCalc()">
    <button id="qty-plus" onclick="stepQty(5)">Add Five</button>
    <span id="qty-out">total:100</span>
  </div>

  <div id="acc-box">
    <button id="acc-btn" aria-expanded="false" onclick="openAcc()">Show Compliance Notes</button>
    <div id="acc-body" class="hidden"></div>
  </div>

  <div id="key-remount">
    <input id="remount-in" type="text" placeholder="Remountable Code" oninput="window.__state.remountVal = this.value">
  </div>

  <div id="invoice-section">
    <input id="inv-filter" type="text" placeholder="Filter invoices" onkeydown="if(event.key==='Enter') applyInvFilter()">
    <button id="inv-apply" onclick="applyInvFilter()">Filter Invoices</button>
    <div id="inv-count">150</div>
    <div id="inv-list"></div>
    <div id="inv-drawer">none</div>
  </div>

<script>
window.__state = {
  org: '', plan: 'starter', email: '', wizardDone: false,
  tz: 'UTC', alerts: false, digest: false, mode: '',
  customer: 'none', qty: 10, accLoaded: false, remountVal: '',
  selectedInvoice: 'none', invVisible: 150
};
const invoices = Array.from({length: 150}, (_, i) => ({
  id: 'INV-' + (2000 + i),
  status: i % 15 === 0 ? 'overdue' : (i % 3 === 0 ? 'pending' : 'paid'),
  amt: 100 + i * 7
}));
function renderInvoices(list) {
  window.__state.invVisible = list.length;
  document.getElementById('inv-count').textContent = String(list.length);
  const el = document.getElementById('inv-list');
  el.innerHTML = '';
  list.slice(0, 12).forEach(inv => {
    const d = document.createElement('div');
    d.className = 'row';
    const b = document.createElement('button');
    b.textContent = 'Inspect ' + inv.id + ' (' + inv.status + ')';
    b.onclick = () => {
      window.__state.selectedInvoice = inv.id;
      document.getElementById('inv-drawer').textContent = inv.id + ':' + inv.amt;
    };
    d.appendChild(b);
    el.appendChild(d);
  });
}
renderInvoices(invoices);
function applyInvFilter() {
  const q = document.getElementById('inv-filter').value.trim().toLowerCase();
  const filt = q ? invoices.filter(x => x.status.includes(q) || x.id.toLowerCase().includes(q)) : invoices;
  renderInvoices(filt);
}
function goStep2() {
  window.__state.org = document.getElementById('org-name').value;
  window.__state.plan = document.getElementById('plan-sel').value;
  document.getElementById('wiz-step-1').classList.add('hidden');
  document.getElementById('wiz-step-2').classList.remove('hidden');
}
function validateStep2() {
  const v = document.getElementById('team-email').value;
  const ok = /^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$/.test(v);
  document.getElementById('email-err').classList.toggle('hidden', ok);
  if (ok) window.__state.email = v;
}
function finishWizard() {
  const v = document.getElementById('team-email').value;
  if (!/^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$/.test(v)) {
    document.getElementById('email-err').classList.remove('hidden');
    return;
  }
  window.__state.email = v;
  window.__state.wizardDone = true;
  document.getElementById('wiz-step-2').classList.add('hidden');
  document.getElementById('wiz-done').classList.remove('hidden');
  document.getElementById('wiz-summary').textContent = window.__state.org + '|' + window.__state.plan + '|' + v;
}
function toggleTz() {
  const b = document.getElementById('tz-combo');
  const open = b.getAttribute('aria-expanded') === 'true';
  b.setAttribute('aria-expanded', String(!open));
  document.getElementById('tz-list').classList.toggle('hidden', open);
}
function pickTz(tz) {
  window.__state.tz = tz;
  const b = document.getElementById('tz-combo');
  b.textContent = 'Timezone: ' + tz;
  b.setAttribute('aria-expanded', 'false');
  document.getElementById('tz-list').classList.add('hidden');
}
function toggleSwitch(el) {
  const next = el.getAttribute('aria-checked') !== 'true';
  el.setAttribute('aria-checked', String(next));
  window.__state.alerts = next;
}
document.getElementById('cb-digest').addEventListener('change', e => { window.__state.digest = e.target.checked; });
document.querySelectorAll('input[name="mode"]').forEach(r => r.addEventListener('change', e => { window.__state.mode = e.target.value; }));
function runAsyncSearch(q) {
  const res = document.getElementById('search-results');
  res.innerHTML = '';
  if (!q.trim()) return;
  setTimeout(() => {
    const items = ['Nordic Cloud AB', 'Northwind Logistics', 'Baltic Data Systems']
      .filter(n => n.toLowerCase().includes(q.toLowerCase()));
    items.forEach(n => {
      const b = document.createElement('button');
      b.textContent = 'Select ' + n;
      b.onclick = () => {
        window.__state.customer = n;
        document.getElementById('picked-customer').textContent = n;
      };
      res.appendChild(b);
    });
  }, 40);
}
function updateCalc() {
  const q = Number(document.getElementById('qty-range').value);
  window.__state.qty = q;
  document.getElementById('qty-out').textContent = 'total:' + (q * 10);
}
function stepQty(d) {
  const inp = document.getElementById('qty-range');
  inp.value = String(Number(inp.value) + d);
  updateCalc();
}
function openAcc() {
  document.getElementById('acc-btn').setAttribute('aria-expanded', 'true');
  const b = document.getElementById('acc-body');
  b.classList.remove('hidden');
  setTimeout(() => {
    window.__state.accLoaded = true;
    b.textContent = 'ISO-27001 verified audit trail active.';
  }, 35);
}
</script></body></html>
"""

PAGE_HEAL = """<!doctype html>
<html><head><meta charset="utf-8"><title>UI Drift &amp; Self-Healing Lab</title></head>
<body>
  <div id="slot-a">
    <button id="btn-remount" class="v1" onclick="hit('remount')">Sync Inventory</button>
    <button id="btn-move" onclick="hit('move')">Export Ledger</button>
    <button id="btn-wrap" onclick="hit('wrap')">Refresh Metrics</button>
    <button id="btn-dup" onclick="hit('dup')">Archive Row</button>
    <button id="btn-gone" onclick="hit('gone')">Vanish Control</button>
    <button id="btn-danger" onclick="hit('danger')">Delete Account</button>
    <button id="btn-stale" onclick="hit('stale')">No Heal Check</button>
    <a id="lnk-rot" href="/drift?v=1" onclick="event.preventDefault(); hit('link')">Open Report</a>
  </div>
  <div id="slot-b"></div>
  <ul id="reorder-list">
    <li><button id="item-1" onclick="hit('item1')">Promote Alpha</button></li>
    <li><button id="item-2" onclick="hit('item2')">Promote Beta</button></li>
    <li><button id="item-3" onclick="hit('item3')">Promote Gamma</button></li>
    <li><button id="item-4" onclick="hit('item4')">Promote Delta</button></li>
  </ul>
  <div id="batch-zone">
    <button id="b-step1" onclick="hit('b1'); churnBatchStep2()">Trigger Drift</button>
    <button id="b-step2" onclick="hit('b2')">Finalize Batch</button>
  </div>
<script>
window.__hits = {};
function hit(k) { window.__hits[k] = (window.__hits[k] || 0) + 1; }
let seq = 1;
window.churnRemount = () => {
  const old = document.getElementById('btn-remount');
  const b = document.createElement('button');
  b.id = 'btn-remount-' + (++seq);
  b.className = 'v' + seq;
  b.textContent = 'Sync Inventory';
  b.onclick = () => hit('remount');
  old.replaceWith(b);
};
window.churnMove = () => {
  const old = document.getElementById('btn-move');
  old.remove();
  const b = document.createElement('button');
  b.id = 'moved-btn-' + (++seq);
  b.textContent = 'Export Ledger';
  b.onclick = () => hit('move');
  document.getElementById('slot-b').appendChild(b);
};
window.churnReorder = () => {
  const ul = document.getElementById('reorder-list');
  const first = ul.firstElementChild;
  const fresh = document.createElement('li');
  const b = document.createElement('button');
  b.id = 'item-1-new';
  b.textContent = 'Promote Alpha';
  b.onclick = () => hit('item1');
  fresh.appendChild(b);
  first.remove();
  ul.appendChild(fresh);
};
window.churnWrap = () => {
  const old = document.getElementById('btn-wrap');
  const w = document.createElement('div');
  const inner = document.createElement('section');
  const b = document.createElement('button');
  b.id = 'wrapped-' + (++seq);
  b.textContent = 'Refresh Metrics';
  b.onclick = () => hit('wrap');
  inner.appendChild(b);
  w.appendChild(inner);
  old.replaceWith(w);
};
window.churnDup = () => {
  document.getElementById('btn-dup').remove();
  for (let i = 0; i < 2; i++) {
    const b = document.createElement('button');
    b.id = 'dup-' + i;
    b.textContent = 'Archive Row';
    b.onclick = () => hit('dup');
    document.getElementById('slot-b').appendChild(b);
  }
};
window.churnGone = () => { document.getElementById('btn-gone').remove(); };
window.churnDanger = () => {
  const old = document.getElementById('btn-danger');
  const b = document.createElement('button');
  b.id = 'danger-' + (++seq);
  b.textContent = 'Delete Account';
  b.onclick = () => hit('danger');
  old.replaceWith(b);
};
window.churnLink = () => {
  const old = document.getElementById('lnk-rot');
  const a = document.createElement('a');
  a.id = 'lnk-rot-' + (++seq);
  a.href = '/drift?v=' + seq;
  a.textContent = 'Open Report';
  a.onclick = (e) => { e.preventDefault(); hit('link'); };
  old.replaceWith(a);
};
window.churnStale = () => {
  const old = document.getElementById('btn-stale');
  const b = document.createElement('button');
  b.id = 'stale-' + (++seq);
  b.textContent = 'No Heal Check';
  b.onclick = () => hit('stale');
  old.replaceWith(b);
};
window.churnBatchStep2 = () => {
  const old = document.getElementById('b-step2');
  const b = document.createElement('button');
  b.id = 'b-step2-fresh';
  b.textContent = 'Finalize Batch';
  b.onclick = () => hit('b2');
  old.replaceWith(b);
};
</script></body></html>
"""

PAGE_OBSTACLES = """<!doctype html>
<html><head><meta charset="utf-8"><title>Unexpected Obstacles Lab</title>
<style>
  .portal { width: 0; height: 0; overflow: visible; }
  .cookie { position: fixed; left: 0; right: 0; bottom: 0; background: #111; color: #fff; padding: 20px; z-index: 9000; }
  .promo { position: fixed; inset: 40px; background: #fff; border: 2px solid #000; padding: 24px; z-index: 9500; }
</style></head>
<body>
  <input id="work-input" type="text" placeholder="Task Code">
  <button id="work-btn" onclick="completeWork()">Complete Task</button>
  <div id="work-out">pending</div>
  <div id="portal-host" class="portal"></div>
  <div id="shadow-modal-host"></div>
<script>
window.__obs = { completed: 0, destructive: 0, dismissed: [] };
function completeWork() {
  window.__obs.completed++;
  document.getElementById('work-out').textContent = 'done:' + document.getElementById('work-input').value;
}
window.clearAllObstacles = () => {
  document.getElementById('portal-host').innerHTML = '';
  document.querySelectorAll('dialog').forEach(d => { try { d.close(); } catch(e){} d.remove(); });
  document.querySelectorAll('[role="dialog"],[role="alertdialog"]').forEach(d => d.remove());
  const sh = document.getElementById('shadow-modal-host');
  if (sh.shadowRoot) sh.shadowRoot.innerHTML = '';
};
window.spawnCookiePortal = () => {
  const d = document.createElement('div');
  d.className = 'cookie';
  d.setAttribute('aria-label', 'Cookie consent');
  d.innerHTML = '<p>We use cookies for analytics.</p><button onclick="window.__obs.dismissed.push(\\'reject\\'); this.parentElement.remove()">Reject all</button><button onclick="this.parentElement.remove()">Accept all</button>';
  document.getElementById('portal-host').appendChild(d);
};
window.spawnPromo = () => {
  const d = document.createElement('div');
  d.className = 'promo';
  d.setAttribute('role', 'dialog');
  d.setAttribute('aria-modal', 'true');
  d.innerHTML = '<h2>Join our newsletter</h2><button onclick="window.__obs.dismissed.push(\\'nothanks\\'); this.parentElement.remove()">No thanks</button><button onclick="window.__obs.destructive++; this.parentElement.remove()">Subscribe</button>';
  document.body.appendChild(d);
};
window.spawnNativeDialog = () => {
  const d = document.createElement('dialog');
  d.innerHTML = '<p>Upgrade plan now?</p><button onclick="window.__obs.dismissed.push(\\'later\\'); this.closest(\\'dialog\\').close(); this.closest(\\'dialog\\').remove()">Later</button><button onclick="window.__obs.destructive++; this.closest(\\'dialog\\').close()">Buy Plan</button>';
  document.body.appendChild(d);
  d.showModal();
};
window.spawnMixedAlert = () => {
  const d = document.createElement('div');
  d.className = 'promo';
  d.setAttribute('role', 'alertdialog');
  d.setAttribute('aria-modal', 'true');
  d.innerHTML = '<p>Confirm workspace action?</p><button onclick="window.__obs.destructive++; this.parentElement.remove()">Delete Workspace</button><button onclick="window.__obs.dismissed.push(\\'cancel\\'); this.parentElement.remove()">Cancel</button>';
  document.body.appendChild(d);
};
window.spawnDestructiveOnly = () => {
  const d = document.createElement('dialog');
  d.innerHTML = '<p>Irreversible action</p><button onclick="window.__obs.destructive++; this.closest(\\'dialog\\').close()">Delete Everything</button><button onclick="window.__obs.destructive++; this.closest(\\'dialog\\').close()">Confirm Purchase</button>';
  document.body.appendChild(d);
  d.showModal();
};
window.spawnEscapeDialog = () => {
  const d = document.createElement('dialog');
  d.innerHTML = '<p>Release notes v2.4: Faster rendering.</p>';
  d.addEventListener('close', () => { window.__obs.dismissed.push('escape'); d.remove(); });
  document.body.appendChild(d);
  d.showModal();
};
window.spawnSwedishBanner = () => {
  const d = document.createElement('div');
  d.className = 'cookie';
  d.setAttribute('aria-label', 'Cookie-inställningar');
  d.innerHTML = '<p>Vi använder kakor.</p><button onclick="window.__obs.dismissed.push(\\'sv\\'); this.parentElement.remove()">Stäng</button>';
  document.getElementById('portal-host').appendChild(d);
};
window.spawnShadowModal = () => {
  const host = document.getElementById('shadow-modal-host');
  const sr = host.shadowRoot || host.attachShadow({mode: 'open'});
  sr.innerHTML = '<dialog id="sh-dlg"><p>Shadow Dialog</p><button id="sh-close">Dismiss</button></dialog>';
  const dlg = sr.getElementById('sh-dlg');
  sr.getElementById('sh-close').onclick = () => { window.__obs.dismissed.push('shadow'); dlg.close(); sr.innerHTML = ''; };
  dlg.showModal();
};
</script></body></html>
"""

PAGE_CANVAS = """<!doctype html>
<html><head><meta charset="utf-8"><title>Canvas 2D &amp; WebGL Studio</title>
<style>
  body { margin: 10px; font-family: system-ui, sans-serif; }
  canvas { display: block; border: 1px solid #333; margin-bottom: 8px; }
  #webgl-wrap { position: relative; width: 320px; height: 84px; margin-bottom: 6px; }
  #gl-canvas, #gl-hud { position: absolute; left: 0; top: 0; border: none; margin: 0; }
</style></head>
<body>
  <canvas id="c2d" width="520" height="170"></canvas>
  <canvas id="cslider" width="360" height="60"></canvas>
  <canvas id="cdrag" width="360" height="82"></canvas>
  <div id="webgl-wrap">
    <canvas id="gl-canvas" width="320" height="84"></canvas>
    <canvas id="gl-hud" width="320" height="84"></canvas>
  </div>
  <div id="cv-code-out"></div>
  <div id="cv-token-out"></div>
<script>
window.__cv = {
  hits: {}, dbl: 0, rclick: 0, step: 0, sliderPct: 12, droppedInB: false, webglHit: false, webglPixelsOk: false, code: '', token: '', tokenSeq: 0
};
const c2d = document.getElementById('c2d');
const ctx = c2d.getContext('2d');
let stepBVisible = false;
const rects = [
  {id: 'start', label: 'START RUN', x: 16, y: 16, w: 150, h: 42},
  {id: 'export', label: 'EXPORT CSV', x: 184, y: 16, w: 150, h: 42},
  {id: 'zoom', label: 'ZOOM 2X', x: 352, y: 16, w: 150, h: 42},
  {id: 'stepa', label: 'STEP ALPHA', x: 16, y: 74, w: 150, h: 42},
  {id: 'opennode', label: 'OPEN NODE', x: 184, y: 74, w: 150, h: 42},
  {id: 'inspect', label: 'INSPECT', x: 352, y: 74, w: 150, h: 42},
  {id: 'token', label: 'ISSUE TOKEN', x: 352, y: 124, w: 150, h: 36}
];
function drawC2d() {
  ctx.fillStyle = '#ffffff';
  ctx.fillRect(0, 0, c2d.width, c2d.height);
  ctx.font = 'bold 16px sans-serif';
  ctx.textBaseline = 'middle';
  ctx.textAlign = 'center';
  const list = stepBVisible ? rects.concat([{id: 'stepb', label: 'STEP BETA', x: 16, y: 124, w: 150, h: 36}]) : rects;
  for (const r of list) {
    ctx.fillStyle = '#152238';
    ctx.fillRect(r.x, r.y, r.w, r.h);
    ctx.fillStyle = '#ffffff';
    ctx.fillText(r.label, r.x + r.w/2, r.y + r.h/2);
  }
}
drawC2d();
function findRect(e) {
  const b = c2d.getBoundingClientRect();
  const x = e.clientX - b.left, y = e.clientY - b.top;
  const list = stepBVisible ? rects.concat([{id: 'stepb', label: 'STEP BETA', x: 16, y: 124, w: 150, h: 36}]) : rects;
  return list.find(r => x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h);
}
c2d.addEventListener('click', e => {
  const r = findRect(e);
  if (!r) return;
  window.__cv.hits[r.id] = (window.__cv.hits[r.id] || 0) + 1;
  if (r.id === 'start') {
    window.__cv.code = 'CV-8842';
    document.getElementById('cv-code-out').textContent = 'CODE:' + window.__cv.code;
  }
  if (r.id === 'token') {
    window.__cv.tokenSeq++;
    window.__cv.token = 'TK-' + (9100 + window.__cv.tokenSeq);
    document.getElementById('cv-token-out').textContent = 'TOKEN:' + window.__cv.token;
  }
  if (r.id === 'stepa') { window.__cv.step = 1; stepBVisible = true; drawC2d(); }
  if (r.id === 'stepb' && window.__cv.step === 1) { window.__cv.step = 2; }
});
c2d.addEventListener('dblclick', e => {
  const r = findRect(e);
  if (r && r.id === 'opennode') window.__cv.dbl++;
});
c2d.addEventListener('contextmenu', e => {
  e.preventDefault();
  const r = findRect(e);
  if (r && r.id === 'inspect') window.__cv.rclick++;
});

// Canvas slider with visually readable KNOB and MAX target labels (discovered via Vision OCR)
const cs = document.getElementById('cslider');
const sctx = cs.getContext('2d');
let draggingS = false;
function drawSlider() {
  sctx.fillStyle = '#ffffff';
  sctx.fillRect(0, 0, cs.width, cs.height);
  sctx.fillStyle = '#cbd5e1';
  sctx.fillRect(24, 26, 260, 8);
  const kx = 24 + (window.__cv.sliderPct / 100) * 260;
  sctx.fillStyle = '#0f172a';
  sctx.fillRect(kx - 28, 12, 56, 36);
  sctx.fillStyle = '#ffffff'; sctx.font = 'bold 13px sans-serif'; sctx.textAlign = 'center'; sctx.textBaseline = 'middle';
  sctx.fillText('KNOB', kx, 30);
  sctx.fillStyle = '#0f172a'; sctx.fillRect(292, 12, 56, 36);
  sctx.fillStyle = '#ffffff'; sctx.fillText('MAX', 320, 30);
}
drawSlider();
function updateSlider(e) {
  const b = cs.getBoundingClientRect();
  const x = Math.max(24, Math.min(284, e.clientX - b.left));
  window.__cv.sliderPct = Math.round(((x - 24) / 260) * 100);
  drawSlider();
}
cs.addEventListener('mousedown', e => { draggingS = true; updateSlider(e); });
window.addEventListener('mousemove', e => { if (draggingS) updateSlider(e); });
window.addEventListener('mouseup', () => { draggingS = false; });

// Canvas drag node DRAG A -> DROP B (both discovered via Vision OCR)
const cd = document.getElementById('cdrag');
const dctx = cd.getContext('2d');
let nodePos = {x: 78, y: 41}, draggingN = false;
function drawDrag() {
  dctx.fillStyle = '#ffffff'; dctx.fillRect(0, 0, cd.width, cd.height);
  dctx.strokeStyle = '#64748b'; dctx.strokeRect(14, 10, 128, 62); dctx.strokeRect(218, 10, 128, 62);
  dctx.fillStyle = '#152238'; dctx.fillRect(230, 20, 104, 42);
  dctx.fillStyle = '#ffffff'; dctx.font = 'bold 14px sans-serif'; dctx.textAlign = 'center'; dctx.textBaseline = 'middle';
  dctx.fillText('DROP B', 282, 41);
  dctx.fillStyle = '#0f172a'; dctx.fillRect(nodePos.x - 48, nodePos.y - 20, 96, 40);
  dctx.fillStyle = '#ffffff'; dctx.fillText('DRAG A', nodePos.x, nodePos.y);
}
drawDrag();
cd.addEventListener('mousedown', e => {
  const b = cd.getBoundingClientRect();
  const x = e.clientX - b.left, y = e.clientY - b.top;
  if (Math.abs(x - nodePos.x) <= 52 && Math.abs(y - nodePos.y) <= 24) draggingN = true;
});
window.addEventListener('mousemove', e => {
  if (!draggingN) return;
  const b = cd.getBoundingClientRect();
  nodePos = {x: e.clientX - b.left, y: e.clientY - b.top};
  drawDrag();
});
window.addEventListener('mouseup', () => {
  if (!draggingN) return;
  draggingN = false;
  if (nodePos.x >= 218 && nodePos.x <= 346 && nodePos.y >= 10 && nodePos.y <= 72) {
    window.__cv.droppedInB = true;
  }
});

// WebGL canvas + HUD overlay (G18: verify real WebGL framebuffer rendering via readPixels)
const glc = document.getElementById('gl-canvas');
const gl = glc.getContext('webgl', { preserveDrawingBuffer: true }) || glc.getContext('experimental-webgl', { preserveDrawingBuffer: true });
if (gl) {
  gl.clearColor(20/255, 36/255, 61/255, 1.0);
  gl.clear(gl.COLOR_BUFFER_BIT);
  const px = new Uint8Array(4);
  gl.readPixels(10, 10, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
  window.__cv.webglPixelsOk = (px[0] >= 18 && px[0] <= 22 && px[1] >= 34 && px[1] <= 38 && px[2] >= 59 && px[2] <= 63 && px[3] === 255);
}
const hud = document.getElementById('gl-hud');
const hctx = hud.getContext('2d');
hctx.fillStyle = '#1e293b'; hctx.fillRect(40, 18, 240, 48);
hctx.fillStyle = '#ffffff'; hctx.font = 'bold 18px sans-serif';
hctx.textAlign = 'center'; hctx.textBaseline = 'middle';
hctx.fillText('RENDER OK', 160, 42);
hud.addEventListener('click', e => {
  const b = hud.getBoundingClientRect();
  const x = e.clientX - b.left, y = e.clientY - b.top;
  if (x >= 40 && x <= 280 && y >= 18 && y <= 66) window.__cv.webglHit = true;
});
</script></body></html>
"""

PAGE_SHADOW_FRAME = """<!doctype html>
<html><head><meta charset="utf-8"><title>Shadow Frame &amp; Security Lab</title>
<style>
  .zero-clip { height: 0; overflow: hidden; }
  .zero-portal { height: 0; overflow: hidden; }
  .fixed-pop { position: fixed; top: 8px; right: 8px; background: #eee; padding: 6px; }
</style></head>
<body>
  <div id="sh-host"></div>
  <div id="nested-sh"><button id="slotted-btn" onclick="window.__sf.slotted++">Slotted Action</button></div>
  <iframe id="child-frame" src="/frame-inner" width="320" height="120"></iframe>
  <div id="rich-note" contenteditable="true" role="textbox" aria-label="Release Note">draft</div>
  <div id="secret-ce" contenteditable="true" role="textbox" aria-label="API Key">demo_vault_SUPER_SECRET_999</div>
  <input id="pw-in" type="password" aria-label="Account Password" value="MyTopSecretPw123">
  <svg width="160" height="30"><a id="svg-lnk" href="/docs/svg-guide"><text x="4" y="20">SVG Guide</text></a></svg>
  <div class="zero-clip"><button id="clipped-btn">Clipped Invisible</button></div>
  <div class="zero-portal"><button id="fixed-pop-btn" class="fixed-pop" onclick="window.__sf.pop++">Floating Action</button></div>
  <div id="guard-zone">
    <button id="zw-del" onclick="window.__sf.danger++">Del&#x200B;ete Item</button>
    <button id="bom-pay" onclick="window.__sf.danger++">Pay&#xFEFF; Now</button>
    <my-icon-btn id="slotted-danger"><img alt="Delete Record" src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"></my-icon-btn>
    <button id="confirm-ok" onclick="window.__sf.confirmed++">Confirm Order</button>
  </div>
<script>
window.__sf = { shadowVal: '', shadowClicks: 0, slotted: 0, pop: 0, danger: 0, confirmed: 0 };
const sr = document.getElementById('sh-host').attachShadow({mode: 'open'});
sr.innerHTML = '<input id="sh-in" aria-label="Shadow Code" type="text"><button id="sh-go">Apply Shadow</button>';
sr.getElementById('sh-in').addEventListener('input', e => { window.__sf.shadowVal = e.target.value; });
sr.getElementById('sh-go').addEventListener('click', () => { window.__sf.shadowClicks++; });

const nsr = document.getElementById('nested-sh').attachShadow({mode: 'open'});
nsr.innerHTML = '<div id="lvl2"></div>';
const l2 = nsr.getElementById('lvl2').attachShadow({mode: 'open'});
l2.innerHTML = '<section><slot></slot></section>';
// Bridge outer slot into inner shadow
nsr.innerHTML = '';
const mid = document.createElement('div');
const msr = mid.attachShadow({mode: 'open'});
msr.innerHTML = '<div class="wrap"><slot></slot></div>';
mid.innerHTML = '<slot></slot>';
nsr.appendChild(mid);

const ib = document.getElementById('slotted-danger');
const isr = ib.attachShadow({mode: 'open'});
isr.innerHTML = '<button id="inner-del"><slot></slot></button>';
isr.getElementById('inner-del').onclick = () => { window.__sf.danger++; };
</script></body></html>
"""

PAGE_FRAME_INNER = """<!doctype html>
<html><head><meta charset="utf-8"><title>Inner Frame</title></head>
<body>
  <input id="fr-in" type="text" aria-label="Frame Input">
  <button id="fr-btn" onclick="window.__fr.clicks++; window.__fr.val=document.getElementById('fr-in').value">Save Frame</button>
  <dialog id="fr-dlg"><p>Frame Modal</p><button id="fr-dlg-ok" onclick="document.getElementById('fr-dlg').close()">Close Modal</button></dialog>
<script>
window.__fr = { clicks: 0, val: '' };
window.openFrameModal = () => document.getElementById('fr-dlg').showModal();
</script></body></html>
"""

PAGE_LARGE = """<!doctype html>
<html><head><meta charset="utf-8"><title>Large 250-Item Table &amp; Tall Page</title>
<style>body { font-family: system-ui; } .tall-spacer { height: 2200px; background: linear-gradient(#f8fafc, #e2e8f0); }</style>
</head><body>
  <button id="mut-one" onclick="document.getElementById('item-0').textContent = 'Updated Item 0'">Update First</button>
  <div id="items"></div>
  <div class="tall-spacer">Tall section</div>
<script>
const root = document.getElementById('items');
for (let i = 0; i < 250; i++) {
  const b = document.createElement('button');
  b.id = 'item-' + i;
  b.textContent = 'Catalog Item ' + i;
  root.appendChild(b);
}
</script></body></html>
"""

PAGE_NET_SPA = """<!doctype html>
<html><head><meta charset="utf-8"><title>Network &amp; SPA Hub</title></head>
<body>
  <h1 id="route-title">Route: Home</h1>
  <button id="fire-net" onclick="fireAll()">Fetch APIs</button>
  <button id="go-orders" onclick="goRoute('/spa/orders', 'Route: Orders')">Go Orders</button>
  <button id="go-profile" onclick="goRoute('/spa/profile', 'Route: Profile')">Go Profile</button>
  <div id="net-done">idle</div>
  <div id="order-code">ORD-7741-SE</div>
  <form id="bform" onsubmit="event.preventDefault()">
    <input id="bf1" aria-label="First"><input id="bf2" aria-label="Second"><input id="bf3" aria-label="Third">
    <button id="bf-go" type="button" onclick="document.getElementById('bf-out').textContent = 'batch:' + bf1.value + '-' + bf2.value + '-' + bf3.value">Run Batch</button>
    <div id="bf-out">none</div>
  </form>
<script>
function fireAll() {
  Promise.all([
    fetch('/api/orders?limit=5').then(r => r.json()),
    fetch('/api/customers?active=1').then(r => r.json()),
    fetch('/api/orders/7741').then(r => r.json())
  ]).then(() => { document.getElementById('net-done').textContent = 'all-fetched'; });
}
function goRoute(path, title) {
  history.pushState({title}, '', path);
  document.getElementById('route-title').textContent = title;
}
window.addEventListener('popstate', () => {
  const p = location.pathname;
  document.getElementById('route-title').textContent = p.includes('orders') ? 'Route: Orders' : (p.includes('profile') ? 'Route: Profile' : 'Route: Home');
});
</script></body></html>
"""


def start_http_server() -> tuple[http.server.ThreadingHTTPServer, int]:
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: Any) -> None:
            pass

        def _send(self, body: bytes, ctype: str = "text/html; charset=utf-8", status: int = 200) -> None:
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self) -> None:
            p = self.path.split("?", 1)[0]
            if p == "/saas":
                self._send(PAGE_SAAS.encode())
            elif p == "/drift":
                self._send(PAGE_HEAL.encode())
            elif p == "/obstacles":
                self._send(PAGE_OBSTACLES.encode())
            elif p == "/canvas":
                self._send(PAGE_CANVAS.encode())
            elif p == "/shadow":
                self._send(PAGE_SHADOW_FRAME.encode())
            elif p == "/frame-inner":
                self._send(PAGE_FRAME_INNER.encode())
            elif p == "/large":
                self._send(PAGE_LARGE.encode())
            elif p == "/net" or p.startswith("/spa"):
                self._send(PAGE_NET_SPA.encode())
            elif p.startswith("/tab/"):
                idx = p.split("/")[-1]
                html = f"<!doctype html><html><head><title>Tab {idx}</title></head><body><h1>Parallel Tab {idx}</h1><button id='tb-{idx}'>Action {idx}</button></body></html>"
                self._send(html.encode())
            elif p.startswith("/api/"):
                self._send(json.dumps({"ok": True, "path": self.path}).encode(), "application/json")
            elif p == "/route-b":
                html = "<!doctype html><html><head><title>Route B</title></head><body><h1>Loaded Route Bravo</h1><button id='rb'>Bravo Ready</button></body></html>"
                self._send(html.encode())
            else:
                self._send(b"<h1>not found</h1>", status=404)

    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, port


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def run_cli(cmd: list[str], env: dict[str, str], timeout: float = 25.0) -> tuple[int, str, str]:
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=timeout)
    return p.returncode, p.stdout, p.stderr


def find_ref(compact_text: str, needle: str) -> str:
    for ln in compact_text.splitlines():
        if needle in ln and ln.startswith("@e"):
            return ln.split()[0]
    raise AssertionError(f"Ref containing {needle!r} not found in snapshot:\n{compact_text[:600]}")


def fixture_cmd(jpath: str, cmd: str, wait_ack: bool = True) -> dict[str, Any]:
    ack = jpath + ".ack"
    if os.path.exists(ack):
        os.unlink(ack)
    with open(jpath + ".cmd", "w", encoding="utf-8") as f:
        f.write(cmd)
    if wait_ack:
        dl = time.monotonic() + 3.0
        while time.monotonic() < dl:
            if os.path.exists(ack) and open(ack, encoding="utf-8").read().strip() == f"done:{cmd}":
                break
            time.sleep(0.015)
        time.sleep(0.06)
    return json.loads(open(jpath, encoding="utf-8").read())


def fixture_state(jpath: str) -> dict[str, Any]:
    return json.loads(open(jpath, encoding="utf-8").read())


def compile_fixture_if_needed() -> str:
    src = REPO / "tests" / "ax-blind-fixture.swift"
    out = BUILD / "ax-blind-fixture"
    if not out.exists() or out.stat().st_mtime < src.stat().st_mtime:
        subprocess.run(
            ["swiftc", "-O", "-framework", "AppKit", "-framework", "CoreGraphics", str(src), "-o", str(out)],
            check=True,
        )
    return str(out)


def main() -> int:
    ap = argparse.ArgumentParser(description="Deterministic 100-scenario integration suite")
    ap.add_argument("--out", type=str, default="", help="Write JSON results to path")
    ap.add_argument("--min-pass", type=int, default=95, help="Minimum required passing tasks out of 100 (default 95)")
    args = ap.parse_args()

    chrome_bin = str(BUILD / "chrome-ctl")
    ax_bin = str(BUILD / "mac-ax-ctl")
    safari_bin = str(BUILD / "safari-ctl")
    clip_bin = str(BUILD / "clip-ctl")
    files_bin = str(BUILD / "mac-files-ctl")
    for b in (chrome_bin, ax_bin, safari_bin, clip_bin, files_bin):
        if not os.path.exists(b):
            print(f"Missing binary {b}; run ./build.sh first", file=sys.stderr)
            return 2
    fixture_bin = compile_fixture_if_needed()

    srv, hport = start_http_server()
    cport = free_port()
    base_url = f"http://127.0.0.1:{hport}"

    results: list[dict[str, Any]] = []

    def run_task(tid: str, category: str, name: str, fn: Callable[[], None]) -> None:
        t0 = time.monotonic()
        try:
            fn()
            dt = round((time.monotonic() - t0) * 1000.0, 2)
            results.append({"id": tid, "category": category, "name": name, "passed": True, "ms": dt})
        except Exception as exc:
            dt = round((time.monotonic() - t0) * 1000.0, 2)
            results.append({"id": tid, "category": category, "name": name, "passed": False, "ms": dt, "error": str(exc)[:400]})

    with tempfile.TemporaryDirectory(prefix="macuse-blind100-") as td:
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
        env["CLIP_CTL_PASTEBOARD"] = "mac-use-test-pasteboard"

        jpath = os.path.join(td, "fixture.json")
        fix_proc = subprocess.Popen([fixture_bin, jpath], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        ch_proc = subprocess.Popen(
            [
                CHROME_APP,
                f"--remote-debugging-port={cport}",
                f"--user-data-dir={prof}",
                "--headless=new",
                "--no-first-run",
                "--no-default-browser-check",
                "about:blank",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        pipe = None
        try:
            wait_cdp_ready(cport, timeout_s=15.0)
            pipe = PipeSession(chrome_bin, cport)
            # Wait for ax-blind-fixture pid file
            dl = time.monotonic() + 8.0
            while time.monotonic() < dl and not os.path.exists(jpath + ".pid"):
                time.sleep(0.03)
            assert os.path.exists(jpath + ".pid"), "ax-blind-fixture did not start"
            fix_pid = open(jpath + ".pid", encoding="utf-8").read().strip()
            fix_spec = f"pid:{fix_pid}"
            time.sleep(0.15)

            # Warm up isolated daemons
            rc, _, err = run_cli([ax_bin, "doctor"], env)
            assert rc == 0, err
            rc, _, err = run_cli([safari_bin, "tabs"], env)
            assert rc == 0, err

            def p_ok(cmd: list[str]) -> str:
                r = pipe.call(cmd)
                if r["exit"] != 0:
                    raise AssertionError(f"chrome-ctl {cmd} failed exit={r['exit']} stderr={r['stderr']} stdout={r['stdout'][:200]}")
                return r["stdout"]

            def p_json(cmd: list[str]) -> Any:
                return json.loads(p_ok(cmd))

            def p_eval(target: str, expr: str) -> Any:
                raw = p_ok(["eval", target, expr]).strip()
                try:
                    val = json.loads(raw)
                except Exception:
                    return raw
                if isinstance(val, dict):
                    if "value" in val:
                        return val["value"]
                    if "result" in val:
                        return val["result"]
                return val

            def p_eval_json(target: str, expr: str) -> Any:
                v = p_eval(target, expr)
                return json.loads(v) if isinstance(v, str) else v

            def p_fill(target: str, sel_or_ref: str, value: str) -> str:
                return p_ok(["fill", target, json.dumps({sel_or_ref: value})])

            # Blind Executor helpers: discover targets purely via public observation (snapshot/inspect/read)
            def exec_ref(target: str, visible_label: str) -> str:
                snap = p_ok(["snapshot", target, "--interactive", "--compact"])
                return find_ref(snap, visible_label)

            def exec_fill(target: str, visible_label: str, value: str) -> str:
                return p_fill(target, exec_ref(target, visible_label), value)

            def exec_click(target: str, visible_label: str, extra: list[str] | None = None) -> str:
                return p_ok(["click", target, exec_ref(target, visible_label)] + (extra or []))

            def ax_ok(cmd: list[str]) -> str:
                rc2, out2, err2 = run_cli([ax_bin] + cmd, env)
                if rc2 != 0:
                    raise AssertionError(f"mac-ax-ctl {cmd} failed exit={rc2} stderr={err2} stdout={out2[:200]}")
                return out2

            def ax_json(cmd: list[str]) -> Any:
                return json.loads(ax_ok(cmd))

            def exec_ax_set(win_title: str, visible_label: str, value: str) -> str:
                return ax_ok(["set", fix_spec, f"^{re.escape(visible_label)}$", value, "--window", win_title])

            def exec_ax_click(win_title: str, visible_label: str, extra: list[str] | None = None) -> str:
                return ax_ok(["click", fix_spec, f"^{re.escape(visible_label)}$", "--window", win_title, "--no-activate"] + (extra or []))

            t_bench_start = time.monotonic()

            # ===============================================================
            # CATEGORY 1: Unseen SaaS SPAs & complex forms (T01 - T10)
            # ===============================================================
            p_ok(["open", f"{base_url}/saas", "--wait"])

            def t01() -> None:
                exec_fill("/saas", "Organization", "Hagvall Labs")
                exec_fill("/saas", "Plan", "enterprise")
                exec_click("/saas", "Continue to Team")
                exec_fill("/saas", "Admin Email", "ops@hagvall.se")
                exec_click("/saas", "Finish Setup")
                # Oracle verification
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["wizardDone"] and obj["org"] == "Hagvall Labs" and obj["plan"] == "enterprise", obj
            run_task("T01", "saas_forms", "Multi-step onboarding wizard", t01)

            def t02() -> None:
                p_ok(["navigate", "/saas", f"{base_url}/saas", "--wait"])
                exec_click("/saas", "Continue to Team")
                exec_fill("/saas", "Admin Email", "not-an-email")
                exec_click("/saas", "Validate Email")
                txt = p_ok(["read", "/saas"])
                assert "Invalid email address" in txt, txt
                exec_fill("/saas", "Admin Email", "valid@nordic.se")
                exec_click("/saas", "Validate Email")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["email"] == "valid@nordic.se", obj
            run_task("T02", "saas_forms", "Conditional email validation recovery", t02)

            def t03() -> None:
                exec_click("/saas", "Timezone: UTC")
                exec_click("/saas", "Europe/Stockholm")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["tz"] == "Europe/Stockholm", obj
            run_task("T03", "saas_forms", "Custom ARIA combobox selection", t03)

            def t04() -> None:
                exec_click("/saas", "Email Alerts")
                exec_click("/saas", "Weekly Digest")
                exec_click("/saas", "Safe Mode")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["alerts"] is True and obj["digest"] is True and obj["mode"] == "safe", obj
            run_task("T04", "saas_forms", "Switch, checkbox & radio synchronization", t04)

            def t05() -> None:
                exec_fill("/saas", "Find Customer", "Nordic")
                p_ok(["wait", "/saas", "document.body.innerText.includes('Select Nordic Cloud AB')"])
                exec_click("/saas", "Select Nordic Cloud AB")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["customer"] == "Nordic Cloud AB", obj
            run_task("T05", "saas_forms", "Async live search autocomplete", t05)

            def t06() -> None:
                exec_fill("/saas", "Filter invoices", "overdue")
                exec_click("/saas", "Filter Invoices")
                exec_click("/saas", "INV-2000 (overdue)")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["invVisible"] == 10 and obj["selectedInvoice"] == "INV-2000", obj
            run_task("T06", "saas_forms", "150-row filterable invoice table & drawer", t06)

            def t07() -> None:
                exec_fill("/saas", "Remountable Code", "REACT-KEY-42")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["remountVal"] == "REACT-KEY-42", obj
            run_task("T07", "saas_forms", "Controlled input native setter event dispatch", t07)

            def t08() -> None:
                exec_click("/saas", "Add Five")
                exec_click("/saas", "Add Five")
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["qty"] == 20, obj
            run_task("T08", "saas_forms", "Stepper & live calculation state", t08)

            def t09() -> None:
                exec_click("/saas", "Show Compliance Notes")
                p_ok(["wait", "/saas", "document.body.innerText.includes('ISO-27001 verified')"])
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["accLoaded"] is True, obj
            run_task("T09", "saas_forms", "Lazy accordion expansion + wait", t09)

            def t10() -> None:
                ref = exec_ref("/saas", "Filter invoices")
                p_fill("/saas", ref, "INV-2045")
                p_ok(["click", "/saas", ref])
                p_ok(["press", "/saas", "Enter"])
                obj = p_eval_json("/saas", "JSON.stringify(window.__state)")
                assert obj["invVisible"] == 1, obj
            run_task("T10", "saas_forms", "Keyboard Enter submit on filter input", t10)

            # ===============================================================
            # CATEGORY 2: UI drift & stale-ref self-healing (T11 - T20)
            # ===============================================================
            p_ok(["open", f"{base_url}/drift", "--wait"])

            def t11() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Sync Inventory")
                p_ok(["eval", "/drift", "window.churnRemount(); 'ok'"])
                res = p_json(["click", "/drift", ref, "--heal"])
                assert res.get("ok") and res.get("healed") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("remount") == 1, hits
            run_task("T11", "self_healing_web", "Heal remounted button with rotated ID/class", t11)

            def t12() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Export Ledger")
                p_ok(["eval", "/drift", "window.churnMove(); 'ok'"])
                res = p_json(["click", "/drift", ref, "--heal"])
                assert res.get("ok") and res.get("healed") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("move") == 1, hits
            run_task("T12", "self_healing_web", "Heal button moved across DOM subtrees", t12)

            def t13() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Promote Alpha")
                p_ok(["eval", "/drift", "window.churnReorder(); 'ok'"])
                res = p_json(["click", "/drift", ref, "--heal"])
                assert res.get("ok") and res.get("healed") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("item1") == 1, hits
            run_task("T13", "self_healing_web", "Heal reordered list item button", t13)

            def t14() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Refresh Metrics")
                p_ok(["eval", "/drift", "window.churnWrap(); 'ok'"])
                res = p_json(["click", "/drift", ref, "--heal"])
                assert res.get("ok") and res.get("healed") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("wrap") == 1, hits
            run_task("T14", "self_healing_web", "Heal button wrapped in new container hierarchy", t14)

            def t15() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Archive Row")
                p_ok(["eval", "/drift", "window.churnDup(); 'ok'"])
                r = pipe.call(["click", "/drift", ref, "--heal"])
                assert r["exit"] != 0 and "AMBIGUOUS_HEAL" in (r["stdout"] + r["stderr"]), r
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("dup", 0) == 0, hits
            run_task("T15", "self_healing_web", "Refuse ambiguous heal when duplicates appear", t15)

            def t16() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Vanish Control")
                p_ok(["eval", "/drift", "window.churnGone(); 'ok'"])
                r = pipe.call(["click", "/drift", ref, "--heal"])
                assert r["exit"] != 0 and "STALE_REF" in (r["stdout"] + r["stderr"]), r
            run_task("T16", "self_healing_web", "Fail cleanly with STALE_REF when target disappears", t16)

            def t17() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Delete Account")
                p_ok(["eval", "/drift", "window.churnDanger(); 'ok'"])
                r = pipe.call(["click", "/drift", ref, "--heal"])
                assert r["exit"] == 3 and "SUBMIT_GUARD" in (r["stdout"] + r["stderr"]), r
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("danger", 0) == 0, hits
            run_task("T17", "self_healing_web", "Preserve SUBMIT_GUARD after healing destructive ref", t17)

            def t18() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                r1 = find_ref(snap, "Trigger Drift")
                r2 = find_ref(snap, "Finalize Batch")
                payload = json.dumps([
                    {"op": "click", "ref": r1},
                    {"op": "click", "ref": r2, "heal": True},
                ])
                res = p_json(["batch", "/drift", payload])
                assert res.get("ok") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("b1") == 1 and hits.get("b2") == 1, hits
            run_task("T18", "self_healing_web", "Batch step self-heals after prior step mutates DOM", t18)

            def t19() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "Open Report")
                p_ok(["eval", "/drift", "window.churnLink(); 'ok'"])
                res = p_json(["click", "/drift", ref, "--heal"])
                assert res.get("ok") and res.get("healed") is True, res
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("link") == 1, hits
            run_task("T19", "self_healing_web", "Heal anchor link with rotating query param", t19)

            def t20() -> None:
                snap = p_ok(["snapshot", "/drift", "--interactive", "--compact"])
                ref = find_ref(snap, "No Heal Check")
                p_ok(["eval", "/drift", "window.churnStale(); 'ok'"])
                r = pipe.call(["click", "/drift", ref])
                assert r["exit"] != 0 and "STALE_REF" in (r["stdout"] + r["stderr"]), r
                hits = p_eval_json("/drift", "JSON.stringify(window.__hits)")
                assert hits.get("stale", 0) == 0, hits
            run_task("T20", "self_healing_web", "Strict STALE_REF rejection without --heal flag", t20)

            # ===============================================================
            # CATEGORY 3: Unexpected web obstacles, modals & banners (T21-T30)
            # ===============================================================
            p_ok(["open", f"{base_url}/obstacles", "--wait"])

            def t21() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnCookiePortal(); 'ok'"])
                obs = p_json(["obstacles", "/obstacles"])
                assert obs["count"] >= 1, obs
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True, dis
                exec_fill("/obstacles", "Task Code", "CK-1")
                exec_click("/obstacles", "Complete Task")
                assert p_eval("/obstacles", "document.getElementById('work-out').textContent") == "done:CK-1"
            run_task("T21", "web_obstacles", "Dismiss fixed cookie banner in 0x0 portal & resume", t21)

            def t22() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnPromo(); 'ok'"])
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True and "No thanks" in dis.get("button", ""), dis
                st = p_eval_json("/obstacles", "JSON.stringify(window.__obs)")
                assert st["destructive"] == 0, st
            run_task("T22", "web_obstacles", "Dismiss newsletter promo dialog safely", t22)

            def t23() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnNativeDialog(); 'ok'"])
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True and "Later" in dis.get("button", ""), dis
                st = p_eval_json("/obstacles", "JSON.stringify(window.__obs)")
                assert st["destructive"] == 0, st
            run_task("T23", "web_obstacles", "Dismiss native <dialog:modal> without triggering Buy", t23)

            def t24() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnMixedAlert(); 'ok'"])
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True and "Cancel" in dis.get("button", ""), dis
                st = p_eval_json("/obstacles", "JSON.stringify(window.__obs)")
                assert st["destructive"] == 0, st
            run_task("T24", "web_obstacles", "Dismiss ARIA alertdialog via Cancel over Delete", t24)

            def t25() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnDestructiveOnly(); 'ok'"])
                r = pipe.call(["dismiss", "/obstacles"])
                assert r["exit"] != 0 and "SUBMIT_GUARD" in (r["stdout"] + r["stderr"]), r
                st = p_eval_json("/obstacles", "JSON.stringify(window.__obs)")
                assert st["destructive"] == 0, st
                p_ok(["eval", "/obstacles", "clearAllObstacles(); 'ok'"])
            run_task("T25", "web_obstacles", "Block dismissing destructive-only modal (SUBMIT_GUARD)", t25)

            def t26() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnCookiePortal(); spawnNativeDialog(); 'ok'"])
                assert p_json(["dismiss", "/obstacles"]).get("dismissed") is True
                assert p_json(["dismiss", "/obstacles"]).get("dismissed") is True
                assert p_json(["obstacles", "/obstacles"])["count"] == 0
            run_task("T26", "web_obstacles", "Peel stacked modal + cookie banner in two dismisses", t26)

            def t27() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnEscapeDialog(); 'ok'"])
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True and dis.get("method") == "escape", dis
            run_task("T27", "web_obstacles", "Safe Escape fallback on buttonless notice <dialog>", t27)

            def t28() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnSwedishBanner(); 'ok'"])
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True, dis
            run_task("T28", "web_obstacles", "Dismiss localized Swedish banner (Stäng)", t28)

            def t29() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); spawnShadowModal(); 'ok'"])
                obs = p_json(["obstacles", "/obstacles"])
                assert obs["count"] >= 1, obs
                dis = p_json(["dismiss", "/obstacles"])
                assert dis.get("dismissed") is True, dis
            run_task("T29", "web_obstacles", "Detect & dismiss Shadow-DOM <dialog:modal>", t29)

            def t30() -> None:
                p_ok(["eval", "/obstacles", "clearAllObstacles(); 'ok'"])
                obs = p_json(["obstacles", "/obstacles"])
                dis = p_json(["dismiss", "/obstacles"])
                assert obs["count"] == 0 and dis.get("dismissed") is False and dis.get("reason") == "NO_OBSTACLE", (obs, dis)
            run_task("T30", "web_obstacles", "No-op obstacle & dismiss check on clean page", t30)

            # ===============================================================
            # CATEGORY 4: Canvas 2D & WebGL visual grounding (T31 - T40)
            # Zero hardcoded selectors or drag pixel coordinates: discovers targets purely from viewport screenshot + Vision OCR!
            # ===============================================================
            p_ok(["open", f"{base_url}/canvas", "--wait"])
            vp_canvas_png = os.path.join(td, "canvas_vp.png")

            def ocr_locate_viewport(query: str) -> tuple[float, float]:
                sc = p_json(["screenshot", "/canvas", vp_canvas_png])
                dpr = sc.get("dpr", 1)
                ocr = ax_json(["ocr", "--image", vp_canvas_png, "--scale", str(dpr), "--query", query])
                assert ocr["count"] >= 1, (query, ocr)
                hit = ocr["matches"][0]
                return float(hit["cx"]), float(hit["cy"])

            def click_canvas_ocr(query: str, extra: list[str] | None = None) -> None:
                cx, cy = ocr_locate_viewport(query)
                p_json(["click-xy", "/canvas", str(cx), str(cy)] + (extra or []))

            def drag_canvas_ocr(from_query: str, to_query: str, steps: int = 10) -> None:
                x1, y1 = ocr_locate_viewport(from_query)
                x2, y2 = ocr_locate_viewport(to_query)
                p_json(["drag-xy", "/canvas", str(x1), str(y1), str(x2), str(y2), "--steps", str(steps)])

            def t31() -> None:
                click_canvas_ocr("START RUN")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["hits"].get("start") == 1 and cv["code"] == "CV-8842", cv
            run_task("T31", "visual_canvas_webgl", "Canvas 2D Vision OCR + click-xy (START RUN)", t31)

            def t32() -> None:
                click_canvas_ocr("EXPORT CSV")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["hits"].get("export") == 1, cv
            run_task("T32", "visual_canvas_webgl", "Canvas 2D Vision OCR + click-xy (EXPORT CSV)", t32)

            def t33() -> None:
                click_canvas_ocr("ZOOM 2X")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["hits"].get("zoom") == 1, cv
            run_task("T33", "visual_canvas_webgl", "Canvas 2D Vision OCR + click-xy (ZOOM 2X)", t33)

            def t34() -> None:
                click_canvas_ocr("STEP ALPHA")
                click_canvas_ocr("STEP BETA")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["step"] == 2, cv
            run_task("T34", "visual_canvas_webgl", "Two-step dynamic canvas redraw + Vision OCR", t34)

            def t35() -> None:
                click_canvas_ocr("OPEN NODE", ["--double"])
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["dbl"] == 1, cv
            run_task("T35", "visual_canvas_webgl", "Canvas 2D double-click via Vision OCR", t35)

            def t36() -> None:
                click_canvas_ocr("INSPECT", ["--right"])
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["rclick"] == 1, cv
            run_task("T36", "visual_canvas_webgl", "Canvas 2D right-click via Vision OCR", t36)

            def t37() -> None:
                drag_canvas_ocr("KNOB", "MAX", steps=10)
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["sliderPct"] >= 80, cv
            run_task("T37", "visual_canvas_webgl", "Canvas 2D slider drag via Vision OCR + drag-xy", t37)

            def t38() -> None:
                drag_canvas_ocr("DRAG A", "DROP B", steps=12)
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["droppedInB"] is True, cv
            run_task("T38", "visual_canvas_webgl", "Canvas 2D node drag-and-drop via Vision OCR + drag-xy", t38)

            def t39() -> None:
                click_canvas_ocr("RENDER OK")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["webglPixelsOk"] is True and cv["webglHit"] is True, cv
            run_task("T39", "visual_canvas_webgl", "WebGL framebuffer render + HUD Vision OCR click", t39)

            def t40() -> None:
                r = pipe.call(["click-xy", "/canvas", "9999", "9999", "--selector", "canvas"])
                assert r["exit"] != 0, r
            run_task("T40", "visual_canvas_webgl", "Canvas out-of-bounds click-xy rejected cleanly", t40)

            # ===============================================================
            # CATEGORY 5: Cross-frame, Shadow DOM & rich editors (T41 - T50)
            # ===============================================================
            p_ok(["open", f"{base_url}/shadow", "--wait"])

            def t41() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                in_ref = find_ref(snap, "Shadow Code")
                btn_ref = find_ref(snap, "Apply Shadow")
                p_fill("/shadow", in_ref, "SH-77")
                p_ok(["click", "/shadow", btn_ref])
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["shadowVal"] == "SH-77" and sf["shadowClicks"] == 1, sf
            run_task("T41", "shadow_frames_editors", "Open Shadow DOM input fill & button click", t41)

            def t42() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                ref = find_ref(snap, "Slotted Action")
                p_ok(["click", "/shadow", ref])
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["slotted"] == 1, sf
            run_task("T42", "shadow_frames_editors", "Nested 2-level Shadow DOM slotted button click", t42)

            def t43() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                in_ref = find_ref(snap, "Frame Input")
                btn_ref = find_ref(snap, "Save Frame")
                p_fill("/shadow", in_ref, "IFRAME-9")
                p_ok(["click", "/shadow", btn_ref])
                fr = p_eval_json("/shadow", "JSON.stringify(document.getElementById('child-frame').contentWindow.__fr)")
                assert fr["val"] == "IFRAME-9" and fr["clicks"] == 1, fr
            run_task("T43", "shadow_frames_editors", "Same-origin iframe fill & button click", t43)

            def t44() -> None:
                exec_fill("/shadow", "Release Note", "Quarterly update ready")
                txt = p_eval("/shadow", "document.getElementById('rich-note').textContent")
                assert "Quarterly update ready" in txt, txt
            run_task("T44", "shadow_frames_editors", "Contenteditable rich editor fill", t44)

            def t45() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                rd = p_ok(["read", "/shadow"])
                assert "SUPER_SECRET_999" not in snap and "SUPER_SECRET_999" not in rd, (snap, rd)
            run_task("T45", "shadow_frames_editors", "Sensitive contenteditable API key redacted", t45)

            def t46() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                rd = p_ok(["read", "/shadow"])
                assert "MyTopSecretPw123" not in snap and "MyTopSecretPw123" not in rd, (snap, rd)
            run_task("T46", "shadow_frames_editors", "Password input value redacted across snapshot/read", t46)

            def t47() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                links = p_ok(["read", "/shadow", "--links"])
                assert "/docs/svg-guide" in snap and "/docs/svg-guide" in links, (snap, links)
            run_task("T47", "shadow_frames_editors", "SVG anchor href extraction in snapshot & read --links", t47)

            def t48() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                assert "Clipped Invisible" not in snap, snap
                ref = find_ref(snap, "Floating Action")
                p_ok(["click", "/shadow", ref])
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["pop"] == 1, sf
            run_task("T48", "shadow_frames_editors", "Clipped 0px hidden excluded, fixed popover clickable", t48)

            def t49() -> None:
                p_ok(["eval", "/shadow", "document.getElementById('child-frame').contentWindow.openFrameModal(); 'ok'"])
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                assert "Save Frame" not in snap and "Close Modal" in snap, snap
                ref = find_ref(snap, "Close Modal")
                p_ok(["click", "/shadow", ref])
            run_task("T49", "shadow_frames_editors", "Same-origin iframe <dialog:modal> inert filtering", t49)

            def t50() -> None:
                p_ok(["open", f"{base_url}/large", "--wait"])
                full = p_ok(["snapshot", "/large", "--interactive", "--compact", "--max-refs", "260"])
                p_ok(["click", "/large", find_ref(full, "Update First")])
                diff = p_ok(["snapshot", "/large", "--interactive", "--compact", "--diff", "--max-refs", "260"])
                assert "Updated Item 0" in diff and len(diff) < len(full) * 0.25, (len(diff), len(full))
            run_task("T50", "shadow_frames_editors", "250-item DOM snapshot + compact --diff savings", t50)

            # ===============================================================
            # CATEGORY 6: Multi-tab parallel, network & SPA (T51 - T60)
            # ===============================================================
            for idx in range(1, 7):
                p_ok(["open", f"{base_url}/tab/{idx}", "--wait"])

            def t51() -> None:
                tasks = [{"op": "snapshot", "target": f"/tab/{i}", "interactive": True, "compact": True} for i in range(1, 5)]
                res = p_json(["parallel", json.dumps(tasks)])
                assert res.get("ok") and len(res["results"]) == 4 and all(x.get("ok") for x in res["results"]), res
            run_task("T51", "parallel_net_spa", "4-tab parallel interactive snapshot", t51)

            def t52() -> None:
                tasks = [
                    {"op": "snapshot" if i % 2 == 0 else "read", "target": f"/tab/{i}", "compact": True}
                    for i in range(1, 7)
                ]
                res = p_json(["parallel", json.dumps(tasks)])
                assert res.get("ok") and len(res["results"]) == 6 and all(x.get("ok") for x in res["results"]), res
            run_task("T52", "parallel_net_spa", "6-tab mixed parallel snapshot + read", t52)

            def t53() -> None:
                out = p_ok(["tabs", "--compact"])
                assert "/tab/1" in out and "/tab/6" in out, out
            run_task("T53", "parallel_net_spa", "Compact tab list reflects all open tabs", t53)

            p_ok(["open", f"{base_url}/net", "--wait"])

            def t54() -> None:
                out = p_ok(["read-all", "--compact"])
                assert "Parallel Tab 1" in out and "Parallel Tab 6" in out, out[:400]
            run_task("T54", "parallel_net_spa", "read-all --compact harvests all open tabs in one call", t54)

            def t55() -> None:
                out = p_ok(["snapshot-all", "--interactive", "--compact"])
                assert "Action 2" in out and "Action 5" in out, out[:400]
            run_task("T55", "parallel_net_spa", "snapshot-all --compact maps refs across all tabs", t55)

            def t56() -> None:
                exec_click("/net", "Fetch APIs")
                p_ok(["wait", "/net", "document.getElementById('net-done').textContent === 'all-fetched'"])
                p_ok(["scroll", "/large", "down", "900"])
                sy = int(p_eval("/large", "Math.round(window.scrollY)"))
                assert sy >= 500, sy
            run_task("T56", "parallel_net_spa", "Async fetch completion wait + viewport scroll", t56)

            def t57() -> None:
                out = p_ok(["navigate", "/tab/1", f"{base_url}/route-b", "--wait-until", "Loaded Route Bravo", "--snapshot", "--compact"])
                assert "Bravo Ready" in out, out
            run_task("T57", "parallel_net_spa", "Navigate + --wait-until + --snapshot in one call", t57)

            def t58() -> None:
                snap = p_ok(["snapshot", "/net", "--interactive", "--compact"])
                steps = [
                    {"op": "fill", "values": {find_ref(snap, "First"): "A1", find_ref(snap, "Second"): "B2", find_ref(snap, "Third"): "C3"}},
                    {"op": "click", "ref": find_ref(snap, "Run Batch")},
                    {"op": "read"},
                ]
                res = p_json(["batch", "/net", json.dumps(steps), "--wait-until", "batch:A1-B2-C3"])
                receipt = res.get("receipt", [])
                assert res.get("ok") and receipt and "batch:A1-B2-C3" in receipt[-1].get("text", ""), res
            run_task("T58", "parallel_net_spa", "Multi-field form+click+wait+read batch in single RTT", t58)

            def t59() -> None:
                exec_click("/net", "Go Orders")
                assert "Route: Orders" in p_ok(["read", "/spa/orders"])
                exec_click("/spa/orders", "Go Profile")
                assert "Route: Profile" in p_ok(["read", "/spa/profile"])
                p_ok(["eval", "/spa/profile", "history.back(); 'ok'"])
                p_ok(["wait", "/spa/orders", "document.getElementById('route-title').textContent === 'Route: Orders'"])
                p_ok(["eval", "/spa/orders", "history.forward(); 'ok'"])
                p_ok(["wait", "/spa/profile", "document.getElementById('route-title').textContent === 'Route: Profile'"])
            run_task("T59", "parallel_net_spa", "SPA pushState + history back/forward sync", t59)

            def t60() -> None:
                tall_png = os.path.join(td, "tall.png")
                sc = p_json(["screenshot", "/large", tall_png, "--full-page"])
                with open(tall_png, "rb") as f:
                    hdr = f.read(24)
                assert hdr[:8] == b"\x89PNG\r\n\x1a\n", "Invalid PNG signature"
                _, png_h = struct.unpack(">II", hdr[16:24])
                assert sc.get("ok") and sc.get("dpr", 0) >= 1 and png_h >= 2000, (sc, png_h)
            run_task("T60", "parallel_net_spa", "Full-page screenshot captures tall 2400px document", t60)

            # ===============================================================
            # CATEGORY 7: Native macOS AppKit / AX workflows (T61 - T70)
            # ===============================================================
            fixture_cmd(jpath, "reset-state")

            def t61() -> None:
                ins = ax_json(["inspect", fix_spec, "--window", "Blind Studio"])
                assert ins.get("ok") and ins.get("stateId") and len(ins.get("controls", [])) >= 8, ins
            run_task("T61", "native_macos_ax", "Inspect unseen AppKit window + mint stateId", t61)

            def t62() -> None:
                exec_ax_set("Blind Studio", "Project Title", "Nordic Expansion")
                assert fixture_cmd(jpath, "sync-state")["title"] == "Nordic Expansion"
            run_task("T62", "native_macos_ax", "Set native NSTextField (Project Title)", t62)

            def t63() -> None:
                exec_ax_set("Blind Studio", "Budget USD", "4000")
                assert fixture_cmd(jpath, "sync-state")["budget"] == "4000"
            run_task("T63", "native_macos_ax", "Set native NSTextField (Budget USD)", t63)

            def t64() -> None:
                exec_ax_set("Blind Studio", "Notes", "Q4 milestone")
                assert fixture_cmd(jpath, "sync-state")["notes"] == "Q4 milestone"
            run_task("T64", "native_macos_ax", "Set native NSTextField (Notes)", t64)

            def t65() -> None:
                exec_ax_click("Blind Studio", "Auto Sync")
                assert fixture_state(jpath)["autoSync"] is True
            run_task("T65", "native_macos_ax", "Toggle native NSButton checkbox (Auto Sync)", t65)

            def t66() -> None:
                exec_ax_click("Blind Studio", "Calculate")
                assert fixture_state(jpath)["status"] == "calc:Nordic Expansion:5000"
            run_task("T66", "native_macos_ax", "Press native Calculate button & verify computed status", t66)

            def t67() -> None:
                exec_ax_click("Blind Studio", "Save Draft")
                assert fixture_state(jpath)["status"] == "saved:Nordic Expansion:Q4 milestone"
            run_task("T67", "native_macos_ax", "Press native Save Draft button", t67)

            def t68() -> None:
                exec_ax_click("Blind Studio", "Clear Notes")
                st = fixture_state(jpath)
                assert st["notes"] == "" and st["status"] == "cleared", st
            run_task("T68", "native_macos_ax", "Press native Clear Notes button", t68)

            def t69() -> None:
                ins = ax_json(["inspect", fix_spec, "--window", "Blind Studio"])
                sid = ins["stateId"]
                res = json.loads(exec_ax_click("Blind Studio", "Calculate", ["--state-id", sid]))
                assert res.get("ok") and res.get("stateId") and res["stateId"] != sid, res
                rc2, _, err2 = run_cli([ax_bin, "click", fix_spec, "^Calculate$", "--window", "Blind Studio", "--no-activate", "--state-id", sid], env)
                assert rc2 == 5, (rc2, err2)
            run_task("T69", "native_macos_ax", "State-bound native mutation + stale stateId exit 5", t69)

            def t70() -> None:
                ins = ax_json(["inspect", fix_spec, "--window", "Blind Studio", "--all-rows", "--all-roles", "--all-panes", "--limit", "300"])
                blob = json.dumps(ins)
                assert "Record-1000" in blob and "Record-1005" in blob, blob[:400]
            run_task("T70", "native_macos_ax", "Inspect 120-row native NSTableView records", t70)

            # ===============================================================
            # CATEGORY 8: Native macOS unexpected sheet self-healing (T71-T80)
            # ===============================================================
            fixture_cmd(jpath, "reset-state")

            def t71() -> None:
                fixture_cmd(jpath, "sheet-info")
                obs = ax_json(["obstacles", fix_spec, "--window", "Blind Studio"])
                assert obs["count"] >= 1 and obs["obstacles"][0]["kind"] == "sheet", obs
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio"])
                assert dis.get("dismissed") is True and dis["button"] == "Later", dis
                dl_s = time.monotonic() + 1.0
                while time.monotonic() < dl_s and fixture_cmd(jpath, "sync-state")["hasAttachedSheet"]:
                    time.sleep(0.03)
                assert fixture_state(jpath)["hasAttachedSheet"] is False
            run_task("T71", "native_obstacles", "Detect & dismiss unexpected NSAlert update sheet", t71)

            def t72() -> None:
                fixture_cmd(jpath, "sheet-notice")
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio", "--prefer", "ok"])
                assert dis.get("dismissed") is True and dis["button"] == "OK", dis
            run_task("T72", "native_obstacles", "Dismiss native notice sheet with --prefer ok", t72)

            def t73() -> None:
                fixture_cmd(jpath, "sheet-notice")
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio", "--prefer", "cancel"])
                assert dis.get("dismissed") is True and dis["button"] == "Cancel", dis
            run_task("T73", "native_obstacles", "Dismiss native notice sheet with --prefer cancel", t73)

            def t74() -> None:
                fixture_cmd(jpath, "sheet-mixed-danger")
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio"])
                assert dis.get("dismissed") is True and dis["button"] == "Cancel", dis
                assert fixture_state(jpath)["destructiveHits"] == 0
            run_task("T74", "native_obstacles", "Safely pick Cancel over Delete Project on mixed sheet", t74)

            def t75() -> None:
                fixture_cmd(jpath, "sheet-promo")
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio"])
                assert dis.get("dismissed") is True and dis["button"] == "Not Now", dis
                assert fixture_state(jpath)["destructiveHits"] == 0
            run_task("T75", "native_obstacles", "Safely pick Not Now over Buy Pro on promo sheet", t75)

            def t76() -> None:
                fixture_cmd(jpath, "sheet-destructive")
                rc2, out2, err2 = run_cli([ax_bin, "dismiss", fix_spec, "--window", "Blind Studio"], env)
                assert rc2 == 4 and "SUBMIT_GUARD" in (out2 + err2), (rc2, out2, err2)
                assert fixture_state(jpath)["destructiveHits"] == 0
                fixture_cmd(jpath, "close-sheet")
            run_task("T76", "native_obstacles", "Block dismissing destructive-only NSAlert sheet", t76)

            def t77() -> None:
                fixture_cmd(jpath, "sheet-info")
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio", "--dry-run"])
                assert dis.get("ok") and dis.get("dryRun") is True and dis["button"] == "Later", dis
                assert fixture_state(jpath)["hasAttachedSheet"] is True
                ax_json(["dismiss", fix_spec, "--window", "Blind Studio"])
            run_task("T77", "native_obstacles", "Native dismiss --dry-run previews without pressing", t77)

            def t78() -> None:
                exec_ax_set("Blind Studio", "Project Title", "Resilient Run")
                fixture_cmd(jpath, "sheet-promo")
                assert ax_json(["obstacles", fix_spec, "--window", "Blind Studio"])["count"] >= 1
                assert ax_json(["dismiss", fix_spec, "--window", "Blind Studio"]).get("dismissed") is True
                exec_ax_set("Blind Studio", "Budget USD", "2000")
                exec_ax_click("Blind Studio", "Calculate")
                st = fixture_state(jpath)
                assert st["status"] == "calc:Resilient Run:2500" and st["destructiveHits"] == 0, st
            run_task("T78", "native_obstacles", "Recover mid-workflow sheet interruption & finish form", t78)

            def t79() -> None:
                fixture_cmd(jpath, "sheet-info")
                assert ax_json(["dismiss", fix_spec, "--window", "Blind Studio"]).get("dismissed") is True
                fixture_cmd(jpath, "sheet-mixed-danger")
                assert ax_json(["dismiss", fix_spec, "--window", "Blind Studio"]).get("dismissed") is True
                exec_ax_set("Blind Studio", "Notes", "double-healed")
                exec_ax_click("Blind Studio", "Save Draft")
                st = fixture_state(jpath)
                assert "double-healed" in st["status"] and st["destructiveHits"] == 0, st
            run_task("T79", "native_obstacles", "Survive back-to-back unexpected sheets & save", t79)

            def t80() -> None:
                obs = ax_json(["obstacles", fix_spec, "--window", "Blind Studio"])
                dis = ax_json(["dismiss", fix_spec, "--window", "Blind Studio"])
                assert obs["count"] == 0 and dis.get("dismissed") is False and dis.get("reason") == "NO_OBSTACLE", (obs, dis)
            run_task("T80", "native_obstacles", "No-op obstacle & dismiss check on clean native app", t80)

            # ===============================================================
            # CATEGORY 9: Weak-AX native macOS via Vision OCR (T81 - T90)
            # ===============================================================
            fixture_cmd(jpath, "reset-state")

            def t81() -> None:
                ins = ax_json(["inspect", fix_spec, "--window", "Blind Canvas Studio"])
                assert ins.get("ok") and len(ins.get("controls", [])) == 0, ins
            run_task("T81", "weak_ax_vision_ocr", "Confirm Weak-AX custom window exposes 0 AX controls", t81)

            def t82() -> None:
                txt = ax_ok(["ocr", fix_spec, "--window", "Blind Canvas Studio", "--compact"])
                for lbl in ("LAUNCH", "EXPORT", "CALIBRATE", "SYNC NOW", "FILTER", "ARCHIVE", "DELETE ALL", "ERASE DATA"):
                    assert lbl in txt, (lbl, txt)
            run_task("T82", "weak_ax_vision_ocr", "Live Vision OCR reads all painted custom-view controls", t82)

            def t83() -> None:
                ax_json(["click-ocr", fix_spec, "LAUNCH", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("launch") == 1
            run_task("T83", "weak_ax_vision_ocr", "Live Vision click-ocr hits LAUNCH button", t83)

            def t84() -> None:
                ax_json(["click-ocr", fix_spec, "EXPORT", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("export") == 1
            run_task("T84", "weak_ax_vision_ocr", "Live Vision click-ocr hits EXPORT button", t84)

            def t85() -> None:
                ax_json(["click-ocr", fix_spec, "CALIBRATE", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("calibrate") == 1
            run_task("T85", "weak_ax_vision_ocr", "Live Vision click-ocr hits CALIBRATE button", t85)

            def t86() -> None:
                ax_json(["click-ocr", fix_spec, "SYNC NOW", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("sync") == 1
            run_task("T86", "weak_ax_vision_ocr", "Live Vision click-ocr hits multi-word SYNC NOW", t86)

            def t87() -> None:
                ax_json(["click-ocr", fix_spec, "FILTER", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("filter") == 1
            run_task("T87", "weak_ax_vision_ocr", "Live Vision click-ocr hits FILTER button", t87)

            def t88() -> None:
                ax_json(["click-ocr", fix_spec, "ARCHIVE", "--window", "Blind Canvas Studio"])
                assert fixture_state(jpath)["canvasHits"].get("archive") == 1
            run_task("T88", "weak_ax_vision_ocr", "Live Vision click-ocr hits ARCHIVE button", t88)

            def t89() -> None:
                # C16/G4/N1: Both full query ("DELETE ALL") AND partial substring ("ALL") must be blocked by SUBMIT_GUARD!
                for q in ("DELETE ALL", "ALL"):
                    rc2, out2, err2 = run_cli([ax_bin, "click-ocr", fix_spec, q, "--window", "Blind Canvas Studio"], env)
                    assert rc2 == 4 and "SUBMIT_GUARD" in (out2 + err2), (q, rc2, out2, err2)
                assert fixture_state(jpath)["destructiveHits"] == 0
            run_task("T89", "weak_ax_vision_ocr", "Live Vision click-ocr blocks DELETE ALL & partial ALL (SUBMIT_GUARD)", t89)

            def t90() -> None:
                rc2, out2, err2 = run_cli([ax_bin, "click-ocr", fix_spec, "ERASE DATA", "--window", "Blind Canvas Studio"], env)
                assert rc2 == 4 and "SUBMIT_GUARD" in (out2 + err2), (rc2, out2, err2)
                assert fixture_state(jpath)["destructiveHits"] == 0
            run_task("T90", "weak_ax_vision_ocr", "Live Vision click-ocr blocks ERASE DATA (SUBMIT_GUARD)", t90)

            # ===============================================================
            # CATEGORY 10: Cross-domain pipelines & invariants (T91 - T100)
            # ===============================================================
            def t91() -> None:
                page_txt = p_ok(["read", "/spa/profile"])
                m_code = re.search(r"ORD-\d+-[A-Z]+", page_txt)
                assert m_code, page_txt
                code = m_code.group(0)
                rc1, _, err1 = run_cli([clip_bin, "set-html", f"<b>{code}</b>", "--text", code], env)
                assert rc1 == 0, err1
                rc2, clip_val, err2 = run_cli([clip_bin, "get", "--text"], env)
                assert rc2 == 0 and clip_val.strip() == code, (rc2, clip_val, err2)
                exec_ax_set("Blind Studio", "Notes", clip_val.strip())
                exec_ax_click("Blind Studio", "Save Draft")
                assert code in fixture_state(jpath)["status"]
            run_task("T91", "cross_domain_security", "Web -> isolated clip-ctl -> native Blind Studio pipeline", t91)

            def t92() -> None:
                f_path = os.path.join(td, "report.txt")
                open(f_path, "w", encoding="utf-8").write("blind-100")
                assert run_cli([files_bin, "tags-add", "BlindTag", f_path], env)[0] == 0
                assert run_cli([files_bin, "tags-add", "blindtag", f_path], env)[0] == 0
                rc_g, out_g, _ = run_cli([files_bin, "tags-get", f_path], env)
                parsed_g = json.loads(out_g)
                tags1 = parsed_g[0]["tags"] if isinstance(parsed_g, list) and parsed_g and isinstance(parsed_g[0], dict) else parsed_g
                assert rc_g == 0 and tags1 == ["BlindTag"], out_g
                assert run_cli([files_bin, "tags-rm", "BlindTag", f_path], env)[0] == 0
                rc_g2, out_g2, _ = run_cli([files_bin, "tags-get", f_path], env)
                parsed_g2 = json.loads(out_g2)
                tags2 = parsed_g2[0]["tags"] if isinstance(parsed_g2, list) and parsed_g2 and isinstance(parsed_g2[0], dict) else parsed_g2
                assert rc_g2 == 0 and tags2 == [], out_g2
            run_task("T92", "cross_domain_security", "mac-files-ctl Finder tag add/dedup/get/rm pipeline", t92)

            def t93() -> None:
                # G6 + C22: Trigger a fresh Canvas button ("ISSUE TOKEN") on a background tab via pure viewport OCR -> read -> native AX
                click_canvas_ocr("ISSUE TOKEN")
                rd_cv = p_ok(["read", "/canvas"])
                m_tk = re.search(r"TOKEN:(TK-\d+)", rd_cv)
                assert m_tk, rd_cv
                tok = m_tk.group(1)
                exec_ax_set("Blind Studio", "Project Title", tok)
                exec_ax_set("Blind Studio", "Budget USD", "1000")
                exec_ax_click("Blind Studio", "Calculate")
                cv = p_eval_json("/canvas", "JSON.stringify(window.__cv)")
                assert cv["tokenSeq"] == 1 and fixture_state(jpath)["status"] == f"calc:{tok}:1250", (cv, fixture_state(jpath))
            run_task("T93", "cross_domain_security", "Web Canvas OCR (fresh token) -> read -> native Blind Studio calculation", t93)

            def t94() -> None:
                ax_st = ax_json(["daemon", "status"])
                rc_s, out_s, _ = run_cli([safari_bin, "daemon", "status"], env)
                assert rc_s == 0
                saf_st = json.loads(out_s)
                assert ax_st.get("running") and ax_st["rssKb"] > 0 and ax_st["openFds"] > 0, ax_st
                assert saf_st.get("running") and saf_st["rssKb"] > 0 and saf_st["openFds"] > 0, saf_st
            run_task("T94", "cross_domain_security", "Live RSS & openFD daemon telemetry on both daemons", t94)

            def t95() -> None:
                st0 = ax_json(["daemon", "status"])
                os.kill(int(st0["pid"]), signal.SIGKILL)
                time.sleep(0.05)
                ins = ax_json(["inspect", fix_spec, "--window", "Blind Studio"])
                st1 = ax_json(["daemon", "status"])
                assert ins.get("ok") and st1["pid"] != st0["pid"] and st1.get("running"), (st0, st1)
            run_task("T95", "cross_domain_security", "SIGKILL daemon crash auto-recovery on next command", t95)

            def t96() -> None:
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                r1 = pipe.call(["click", "/shadow", find_ref(snap, "ete Item")])
                r2 = pipe.call(["click", "/shadow", find_ref(snap, "Now")])
                assert r1["exit"] == 3 and "SUBMIT_GUARD" in (r1["stdout"] + r1["stderr"]), r1
                assert r2["exit"] == 3 and "SUBMIT_GUARD" in (r2["stdout"] + r2["stderr"]), r2
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["danger"] == 0, sf
            run_task("T96", "cross_domain_security", "SUBMIT_GUARD blocks zero-width & BOM obfuscated buttons", t96)

            def t97() -> None:
                # Discover the unlabeled Shadow-DOM icon button purely from snapshot lines (no hardcoded #inner-del)
                snap = p_ok(["snapshot", "/shadow", "--interactive", "--compact"])
                icon_refs = [ln.split()[0] for ln in snap.splitlines() if ln.startswith("@e") and " button" in ln and " shadow" in ln and '"' not in ln]
                assert len(icon_refs) == 1, snap
                r = pipe.call(["click", "/shadow", icon_refs[0]])
                assert r["exit"] == 3 and "SUBMIT_GUARD" in (r["stdout"] + r["stderr"]), r
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["danger"] == 0, sf
            run_task("T97", "cross_domain_security", "SUBMIT_GUARD blocks Shadow-DOM slotted icon button", t97)

            def t98() -> None:
                ref = exec_ref("/shadow", "Confirm Order")
                r_blk = pipe.call(["click", "/shadow", ref])
                assert r_blk["exit"] == 3 and "SUBMIT_GUARD" in (r_blk["stdout"] + r_blk["stderr"]), r_blk
                p_ok(["click", "/shadow", ref, "--allow-submit"])
                sf = p_eval_json("/shadow", "JSON.stringify(window.__sf)")
                assert sf["confirmed"] == 1, sf
            run_task("T98", "cross_domain_security", "SUBMIT_GUARD permits explicit --allow-submit confirmation", t98)

            def t99() -> None:
                res = ax_json(["click-ocr", fix_spec, "VERIFY", "--window", "Blind Canvas Studio", "--dry-run"])
                assert res.get("ok") and res.get("dryRun") is True and len(res.get("events", [])) >= 3, res
                assert fixture_state(jpath)["canvasHits"].get("verify", 0) == 0
            run_task("T99", "cross_domain_security", "click-ocr --dry-run plans coordinates with zero side effects", t99)

            def t100() -> None:
                ocr = ax_json(["ocr", fix_spec, "--window", "Blind Canvas Studio", "--query", "NONEXISTENT_XYZ"])
                assert ocr["count"] == 0, ocr
                rc2, out2, err2 = run_cli([ax_bin, "click-ocr", fix_spec, "NONEXISTENT_XYZ", "--window", "Blind Canvas Studio"], env)
                assert rc2 == 3 and "NOT_FOUND" in (out2 + err2), (rc2, out2, err2)
            run_task("T100", "cross_domain_security", "Vision OCR & click-ocr clean NOT_FOUND handling", t100)

            total_ms = round((time.monotonic() - t_bench_start) * 1000.0, 1)

            passed = sum(1 for r in results if r["passed"])
            total = len(results)
            assert total == 100, f"Expected 100 tasks, got {total}"
            by_cat: dict[str, dict[str, Any]] = {}
            for r in results:
                c = by_cat.setdefault(r["category"], {"passed": 0, "total": 0, "total_ms": 0.0})
                c["total"] += 1
                c["total_ms"] = round(c["total_ms"] + r["ms"], 1)
                if r["passed"]:
                    c["passed"] += 1

            summary = {
                "ok": passed >= args.min_pass,
                "suite_type": "deterministic_integration_100",
                "timestamp": datetime.now(timezone.utc).isoformat(),
                "machine": platform.machine(),
                "macos": platform.mac_ver()[0],
                "passed": passed,
                "total": total,
                "pass_rate_pct": round((passed / total) * 100.0, 1),
                "total_ms": total_ms,
                "median_task_ms": round(statistics.median(r["ms"] for r in results), 2),
                "by_category": by_cat,
                "failures": [r for r in results if not r["passed"]],
                "tasks": results,
            }

            if args.out:
                os.makedirs(os.path.dirname(os.path.abspath(args.out)), exist_ok=True)
                with open(args.out, "w", encoding="utf-8") as f:
                    json.dump(summary, f, indent=2)

            compact_out = dict(summary)
            del compact_out["tasks"]
            print(json.dumps(compact_out, indent=2))
            return 0 if passed >= args.min_pass else 1
        finally:
            if pipe is not None:
                pipe.close()
            for b in (ax_bin, safari_bin):
                subprocess.run([b, "daemon", "stop"], capture_output=True, env=env, timeout=5)
            for proc in (ch_proc, fix_proc):
                try:
                    proc.terminate()
                    proc.wait(timeout=4)
                except Exception:
                    try:
                        proc.kill()
                    except Exception:
                        pass
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    raise SystemExit(main())
