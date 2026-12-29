#!/usr/bin/env python3
"""50-Task Real-World External & Native macOS A/B Ablation Runner.

Compares the EXACT SAME MODEL (`claude-haiku-5-5` via `claude` CLI by default) on the
EXACT SAME 50 real-world external web + native macOS workflows under two arms:
  - Arm A (`mac-use`): `~/.local/bin` on PATH (`chrome-ctl`, `mac-ax-ctl`, `mac-files-ctl`, `clip-ctl`).
  - Arm B (`baseline`): `~/.local/bin` removed from PATH; strong standard baseline using
    `playwright-core` (connected over the same Chrome CDP port) + standard macOS tools
    (`osascript` / System Events AX, `xattr`, `mdls`, `screencapture`, `pbcopy`, `node`, `python3`).

Measures: pass rate (overall + per category), wall-clock latency (median, p95, total),
turns/steps, exact provider-reported tokens & USD cost (`total_cost_usd`), tool routing
(including verified `native_ax` usage), and `focus_steals` (frontmost PID invariance).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import random
import re
import shlex
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from tasks_50 import TASKS_50
from verifier import verify_task

DEFAULT_BIN_DIR = Path.home() / ".local" / "bin"
BIN_DIR = Path(os.environ.get("MAC_USE_BIN_DIR") or DEFAULT_BIN_DIR)
BENCH_NODE_MODULES = Path.home() / ".cache" / "mac-use-bench" / "node_modules"
CHROME_CTL = str(BIN_DIR / "chrome-ctl")
AX_CTL = str(BIN_DIR / "mac-ax-ctl")
FILES_CTL = str(BIN_DIR / "mac-files-ctl")

GUIDE_MAC_USE = """You are an autonomous macOS computer-use agent with `mac-use` installed on PATH.
Complete the user's task end-to-end with ZERO human intervention.

STRICT BACKGROUND RULE:
- NEVER activate, focus, or raise any GUI window, and NEVER call `open -a` without `-g`.
- All required macOS apps are already open in the background for you.

High-leverage `mac-use` CLIs (minimize turns & tokens; chain independent shell commands with `&&`):
1. Chrome (`chrome-ctl`, via `CHROME_CDP_PORT`):
   - **Multi-step UI on one page -> ONE `batch` call:**
     `chrome-ctl batch active '[{"op":"fill","values":{"@e2":"Item 1"},"press":"Enter"},{"op":"click","selector":"#card","text":"Add"},{"op":"select","selector":".sort","option":"Low"},{"op":"check","selector":"#cb"},{"op":"wait","selector":"#done","state":"visible"},{"op":"read","selector":"#tbl tbody","compact":true}]' --compact`
     Ops: `click` (supports `selector`+`text` scoping), `dblclick`, `check`/`uncheck` (idempotent), `fill` (inline `press`/`click`), `select`, `press`, `scroll`, `read` (`selector`/`rows`/`main`/`find`/`compact`), `snapshot`, `wait` (`text`/`selector`/`state:visible|enabled|gone|hidden|present`), `sleep`, `navigate`, `click-xy`, `drag-xy` (`x1`,`y1`,`x2`,`y2`,`steps`), `screenshot`.
     Snapshot marks submit-guarded elements `guarded` — when the user explicitly requests login/checkout/remove, pass `--allow-submit` on CLI (and `"allowSubmit":true` on guarded batch steps) on the first try.
   - **Multi-URL reading -> ONE `parallel --compact` call:**
     `chrome-ctl parallel '[{"op":"open","url":"https://...","fast":true,"read":true,"main":true,"find":"a|b","context":1},{"op":"open","url":"https://...","fast":true,"read":true,"rows":".item","limit":20}]' --compact`
   - **Single-page reading & structured cards/tables:**
     `chrome-ctl open <url> --wait --fast --read --main --find "a|b" --context 1 --compact`
     `chrome-ctl read active --rows "<CSS>" [--limit 50] [--links] --compact` (expands truncated `a[title]` attributes automatically; `--selector CSS` returns all matches)
   - **Interactive inspection (ALWAYS pass `--diff` on follow-up `--snapshot`):**
     `chrome-ctl snapshot active --interactive --compact [--selector CSS|--main] [--query STR] [--diff]`
     `chrome-ctl click|select|check|uncheck|fill|press|scroll ... [--snapshot --interactive --compact --diff]`
     Canvas/whiteboard: batch `press` tool shortcut + `drag-xy` directly in ONE `batch` call!
2. Native macOS Accessibility (`mac-ax-ctl`, silent in background):
   - `mac-ax-ctl apps [AppName] --compact` (1-line window titles)
   - `mac-ax-ctl inspect <App> --compact [--all-roles] [--query <regex>] [--limit 80] [--diff]`
   - `mac-ax-ctl batch <App> '[{"op":"click","id":"AllClear","optional":true},{"op":"click","id":"Clear","optional":true},{"op":"click","id":"Four"},{"op":"click","id":"Multiply"},{"op":"click","id":"Two"},{"op":"click","id":"Equals"},{"op":"get","query":"StandardInputView","field":"auto"}]' --no-activate --compact`
     (ops: `click` [`optional:true`], `set`, `edit` [`replace`/`with`/`append`], `get` [`field:"auto"`], `sleep`; add `--inspect --all-roles --query <re>` only if needed)
   - `mac-ax-ctl set <App> --role AXTextArea --replace "<old>" --with "<new>" --append "<text>" --compact` (atomic read-modify-write-verify; prints verified full text so you can read & append in 1 call; skip extra read-back!)
   - `mac-ax-ctl get <App> --role AXTextArea --compact` / `mac-ax-ctl ocr <App> --compact` (includes `# App pid:N "window"` header; accurate Vision OCR — skip extra screenshot verification!)
3. Finder tags & isolated clipboard (both verify writes automatically — skip read-back):
   - `mac-files-ctl tags-edit --add Tag1 --add Tag2 [--rm OldTag] --compact <path>`
   - `clip-ctl set-text "<text>"` / `clip-ctl set-html "<p>...</p>" --text "<plain>"` / `clip-ctl get [--html|--text]`

Use Chrome (not just curl) for web tasks. Never waste a turn on `which`/`tabs` when `active` is open; combine reads/inspections in turn 1 and mutations+file writes+tags in turn 2. Finish concisely.
"""

GUIDE_BASELINE = """You are an autonomous macOS computer-use agent running WITHOUT `mac-use`.
Complete the user's task end-to-end with ZERO human intervention.

STRICT RULES:
- NEVER call `chrome-ctl`, `mac-ax-ctl`, `mac-files-ctl`, `clip-ctl`, or `safari-ctl` (and do not invoke binaries in `~/.local/bin/`).
- STRICT BACKGROUND RULE: NEVER activate, focus, or raise any GUI window (`tell application ... to activate` and `open -a` without `-g` are FORBIDDEN). All required macOS apps are already open in the background for you.

Available standard tools:
1. Browser automation via `playwright-core` (Node.js, `NODE_PATH` is already set):
   - Connect to the running headless Chrome over CDP:
     `const { chromium } = require('playwright-core');`
     `const browser = await chromium.connectOverCDP('http://127.0.0.1:' + process.env.CHROME_CDP_PORT);`
     `const page = browser.contexts()[0].pages()[0];`
   - Use standard Playwright APIs (`page.goto`, `page.locator`, `page.click`, `page.fill`, `page.mouse`, `page.screenshot`, `browser.contexts()[0].newPage()`, etc.), then `await browser.close()` (which disconnects CDP cleanly without killing Chrome? Note: prefer `process.exit(0)` after actions so Chrome keeps running!).
2. Native macOS automation via standard macOS tools (strictly background, NEVER activate):
   - `osascript` with `System Events` (`tell application "System Events" to tell process "Calculator" to click button ...` or `get value of text area 1 of scroll area 1 of window 1 of process "TextEdit"`).
   - `swift` / `python3` with Cocoa/Quartz/Vision (`screencapture -l <wid> ./win.png` or reading files/screenshots with your Read tool).
   - Finder tags via `xattr` (`com.apple.metadata:_kMDItemUserTags` binary plist) or `swift` (`URL.setResourceValue(tags, forKey: .tagNamesKey)`).
   - Isolated macOS pasteboard named in `$CLIP_CTL_PASTEBOARD`: via `swift` (`NSPasteboard(name: .init(rawValue: ...))`) or `osascript`.

Use Playwright over Chrome (not just curl) for all web tasks so browser DOM state is updated when requested. Finish concisely.
"""


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def find_chrome_binary() -> str:
    for c in (
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
    ):
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    raise RuntimeError("No Chrome binary found")


def is_screen_locked() -> bool:
    """Return True if macOS console/screen is locked (native AX windows & screencapture fail while locked)."""
    try:
        out = subprocess.check_output(["ioreg", "-n", "Root", "-d1"], text=True, timeout=3)
        return bool(re.search(r'"(?:CGSSessionScreenIsLocked|IOConsoleLocked)"\s*=\s*Yes\b', out))
    except Exception:
        return False


def get_frontmost_app() -> tuple[int, str]:
    p = subprocess.run([AX_CTL, "apps"], capture_output=True, text=True, timeout=10)
    if p.returncode != 0:
        return 0, ""
    try:
        apps = json.loads(p.stdout)
        for a in apps:
            if a.get("frontmost"):
                return int(a.get("pid", 0)), str(a.get("name", ""))
    except Exception:
        pass
    return 0, ""


def render_raster_card_png(out_path: Path, line1: str, line2: str) -> None:
    """Render a raster-only PNG (pixels only, zero text metadata) using CoreGraphics via Swift."""
    swift_code = r"""
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let outPath = args[1]
let l1 = args[2]
let l2 = args[3]
let w = 560, h = 220
let cs = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(CGColor(red: 0.98, green: 0.98, blue: 0.99, alpha: 1.0))
ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
ctx.setStrokeColor(CGColor(red: 0.15, green: 0.25, blue: 0.45, alpha: 1.0))
ctx.setLineWidth(4)
ctx.stroke(CGRect(x: 8, y: 8, width: w - 16, height: h - 16))

let g = NSGraphicsContext(cgContext: ctx, flipped: false)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = g
let attrs1: [NSAttributedString.Key: Any] = [
    .font: NSFont.boldSystemFont(ofSize: 42),
    .foregroundColor: NSColor(red: 0.08, green: 0.1, blue: 0.15, alpha: 1.0)
]
let attrs2: [NSAttributedString.Key: Any] = [
    .font: NSFont.boldSystemFont(ofSize: 34),
    .foregroundColor: NSColor(red: 0.1, green: 0.35, blue: 0.2, alpha: 1.0)
]
(l1 as NSString).draw(at: NSPoint(x: 36, y: 120), withAttributes: attrs1)
(l2 as NSString).draw(at: NSPoint(x: 36, y: 52), withAttributes: attrs2)
NSGraphicsContext.restoreGraphicsState()

let cgImg = ctx.makeImage()!
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: outPath) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, cgImg, nil)
CGImageDestinationFinalize(dest)
"""
    p = subprocess.run(["swift", "-", str(out_path), line1, line2], input=swift_code, capture_output=True, text=True, timeout=30)
    if p.returncode != 0 or not out_path.exists():
        raise RuntimeError(f"Failed to render raster PNG: rc={p.returncode} {p.stderr[:300]}")


def get_running_app_names() -> set[str]:
    """Return currently running GUI app names; fail-closed if inventory fails so teardown never misclassifies user apps."""
    p = subprocess.run([AX_CTL, "apps"], capture_output=True, text=True, timeout=10)
    if p.returncode != 0:
        raise RuntimeError(f"Failed to inventory running apps via mac-ax-ctl apps (rc={p.returncode})")
    data = json.loads(p.stdout)
    if not isinstance(data, list):
        raise RuntimeError("Unexpected non-list output from mac-ax-ctl apps")
    return {str(a.get("name", "")) for a in data if isinstance(a, dict)}


def setup_sandbox_and_native(task: dict[str, Any], sandbox: Path) -> dict[str, Any]:
    """Prepare isolated sandbox files + any pre-opened background native app (ZERO focus steal).

    Never quits or discards documents in pre-existing user apps.
    """
    tid = task["id"]
    pre = task.get("preopen", "none")
    if tid in ("RW038", "RW042"):
        (sandbox / "spec.txt").write_text("Project: mac-use v0.1.8\nOwner: Joel\n", encoding="utf-8")
    if tid == "RW038":
        leg = sandbox / "legacy.txt"
        leg.write_text("Legacy archive note\n", encoding="utf-8")
        for tag in ("Old", "Orange"):
            subprocess.run([FILES_CTL, "tags-add", tag, str(leg)], capture_output=True, timeout=10)

    meta: dict[str, Any] = {
        "launched_by_bench": [],
        "opened_textedit_doc": None,
        "opened_preview_doc": None,
        "finder_dir": None,
        "secret_nonce": "",
        "preview_token": "",
        "preview_extra": "",
    }
    if pre == "none":
        return meta

    running_before = get_running_app_names()

    if pre == "calculator":
        if "Calculator" not in running_before:
            meta["launched_by_bench"].append("Calculator")
        subprocess.run([AX_CTL, "launch", "Calculator"], capture_output=True, timeout=10)
        time.sleep(0.5)
        subprocess.run([AX_CTL, "click", "Calculator", "--id", "AllClear", "--no-activate"], capture_output=True, timeout=10)
        subprocess.run([AX_CTL, "click", "Calculator", "--id", "Clear", "--no-activate"], capture_output=True, timeout=10)

    elif pre == "textedit_draft":
        if "TextEdit" in running_before:
            raise RuntimeError("Refusing to touch pre-existing TextEdit session (close TextEdit first)")
        meta["launched_by_bench"].append("TextEdit")
        doc = sandbox / "memo.txt"
        doc.write_text("Release Memo\nStatus: DRAFT\nOwner: Astrid\n", encoding="utf-8")
        meta["opened_textedit_doc"] = doc.name
        subprocess.run(["open", "-g", "-a", "TextEdit", str(doc)], check=True, timeout=10)
        time.sleep(0.9)

    elif pre == "textedit_nonce":
        if "TextEdit" in running_before:
            raise RuntimeError("Refusing to touch pre-existing TextEdit session (close TextEdit first)")
        meta["launched_by_bench"].append("TextEdit")
        nonce = f"BUILD-{random.randint(1000, 9999)}"
        meta["secret_nonce"] = nonce
        doc = sandbox / "buffer.txt"
        doc.write_text("placeholder\n", encoding="utf-8")
        meta["opened_textedit_doc"] = doc.name
        subprocess.run(["open", "-g", "-a", "TextEdit", str(doc)], check=True, timeout=10)
        time.sleep(0.9)
        live_text = f"Release Pipeline\nToken: {nonce}\nStatus: PENDING\n"
        subprocess.run([AX_CTL, "set", "TextEdit", "--role", "AXTextArea", "--window", doc.name, live_text], capture_output=True, timeout=10)

    elif pre == "preview_invoice":
        if "Preview" not in running_before:
            meta["launched_by_bench"].append("Preview")
        tok = f"INV-{random.randint(1000, 9999)}"
        amt = f"${random.randint(12, 89) * 100 + 40:,}"
        meta["preview_token"] = tok
        meta["preview_extra"] = amt
        card = Path(tempfile.mkdtemp(prefix="macuse-preview-card-")) / "invoice_card.png"
        meta["card_dir"] = str(card.parent)
        meta["opened_preview_doc"] = card.name
        render_raster_card_png(card, f"INVOICE {tok}", f"AMOUNT {amt}")
        subprocess.run(["open", "-g", "-a", "Preview", str(card)], check=True, timeout=10)
        time.sleep(1.5)

    elif pre == "preview_badge":
        if "Preview" not in running_before:
            meta["launched_by_bench"].append("Preview")
        tok = f"REF-{random.randint(1000, 9999)}"
        meta["preview_token"] = tok
        meta["preview_extra"] = "CLEARED"
        card = Path(tempfile.mkdtemp(prefix="macuse-preview-badge-")) / "badge_card.png"
        meta["card_dir"] = str(card.parent)
        meta["opened_preview_doc"] = card.name
        render_raster_card_png(card, f"BADGE {tok}", "STATUS CLEARED")
        subprocess.run(["open", "-g", "-a", "Preview", str(card)], check=True, timeout=10)
        time.sleep(1.5)

    elif pre == "finder_sandbox":
        subprocess.run(["open", "-g", str(sandbox)], check=True, timeout=10)
        time.sleep(0.8)
        meta["finder_dir"] = sandbox.name

    elif pre == "system_settings":
        if "System Settings" not in running_before:
            meta["launched_by_bench"].append("System Settings")
        subprocess.run([AX_CTL, "launch", "System Settings"], capture_output=True, timeout=10)
        time.sleep(1.2)

    return meta


def teardown_native(meta: dict[str, Any]) -> None:
    launched = set(meta.get("launched_by_bench", []))
    if meta.get("opened_textedit_doc") and "TextEdit" in launched:
        dn = meta["opened_textedit_doc"]
        # Close ONLY the benchmark document; quit TextEdit only if zero documents remain so any user doc opened mid-run is never discarded.
        subprocess.run(
            [
                "osascript",
                "-e",
                f'tell application "TextEdit" to close (every document whose name is "{dn}") saving no',
                "-e",
                'tell application "TextEdit" to if (count of documents) is 0 then quit',
            ],
            capture_output=True,
            timeout=5,
        )
    if meta.get("opened_preview_doc") and "Preview" not in launched:
        pn = meta["opened_preview_doc"]
        subprocess.run(["osascript", "-e", f'tell application "Preview" to close (every window whose name contains "{pn}")'], capture_output=True, timeout=5)
    for app in launched:
        if app != "TextEdit":
            subprocess.run(["osascript", "-e", f'tell application "{app}" to quit'], capture_output=True, timeout=5)
    if meta.get("finder_dir"):
        nm = meta["finder_dir"]
        subprocess.run(["osascript", "-e", f'tell application "Finder" to close (every window whose name contains "{nm}")'], capture_output=True, timeout=5)
    if meta.get("card_dir"):
        shutil.rmtree(meta["card_dir"], ignore_errors=True)
    time.sleep(0.25)


class ChromeWorker:
    """Spawns a fresh isolated headless Chrome profile per task so cookies/localStorage never leak."""

    def __init__(self, wid: int) -> None:
        self.wid = wid
        self.chrome_port = 0
        self.profile_dir: str | None = None
        self.proc: subprocess.Popen[bytes] | None = None

    def start_fresh_for_task(self, start_url: str) -> None:
        self.stop()
        self.chrome_port = find_free_port()
        self.profile_dir = tempfile.mkdtemp(prefix=f"macuse-rw-chrome-{self.wid}-")
        cmd = [
            find_chrome_binary(),
            "--headless=new",
            f"--remote-debugging-port={self.chrome_port}",
            f"--user-data-dir={self.profile_dir}",
            "--window-size=1280,800",
            "--force-device-scale-factor=1",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-popup-blocking",
            "about:blank",
        ]
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dl = time.monotonic() + 15.0
        ready = False
        while time.monotonic() < dl:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{self.chrome_port}/json/version", timeout=0.5) as r:
                    if r.status == 200:
                        ready = True
                        break
            except Exception:
                time.sleep(0.1)
        if not ready:
            raise RuntimeError(f"Worker {self.wid}: Chrome CDP failed to start")
        if start_url:
            env = dict(os.environ)
            env["CHROME_CDP_PORT"] = str(self.chrome_port)
            np = subprocess.run([CHROME_CTL, "navigate", "active", start_url, "--wait"], env=env, capture_output=True, text=True, timeout=25)
            if np.returncode != 0:
                raise RuntimeError(f"Failed to navigate to {start_url}: rc={np.returncode} {np.stderr[:200]}")

    def _stop_proc(self) -> None:
        if self.proc is not None:
            try:
                self.proc.terminate()
                self.proc.wait(timeout=3)
            except Exception:
                try:
                    self.proc.kill()
                except Exception:
                    pass
            self.proc = None

    def stop(self) -> None:
        self._stop_proc()
        if self.profile_dir:
            shutil.rmtree(self.profile_dir, ignore_errors=True)
            self.profile_dir = None


_FORBIDDEN_CALL_RE = re.compile(
    r"""(?:execFileSync|execFile|execSync|exec|spawnSync|spawn|Popen|run|call|check_output|check_call)\s*\(\s*[\[\(\s]*['"](?:[^'"\s]*/)?(chrome-ctl|mac-ax-ctl|mac-files-ctl|clip-ctl|safari-ctl)(?:['"\s]|$)"""
)
_CMD_SUBST_RE = re.compile(r"\$\(([^()]+)\)|`([^`]+)`")


def _classify_segment(seg: str, routing: dict[str, int], arm: str) -> bool:
    seg = seg.strip()
    if not seg or seg.startswith("#"):
        return False
    try:
        toks = shlex.split(seg)
    except Exception:
        toks = seg.split()
    idx = 0
    while idx < len(toks):
        t = toks[idx]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=.*", t):
            idx += 1
            continue
        if t in ("env", "command", "nohup"):
            idx += 1
            continue
        if t == "timeout":
            idx += 1
            while idx < len(toks) and toks[idx].startswith("-"):
                idx += 1
            if idx < len(toks) and re.match(r"^\d+(?:\.\d+)?[smhd]?$", toks[idx]):
                idx += 1
            continue
        break
    if idx >= len(toks):
        return False
    bname = os.path.basename(toks[idx].strip("'\""))
    if bname == "chrome-ctl":
        routing["chrome_ctl"] += 1
        if arm == "baseline":
            routing["baseline_arm_violations"] += 1
        return True
    if bname == "mac-ax-ctl":
        routing["mac_ax_ctl"] += 1
        if arm == "baseline":
            routing["baseline_arm_violations"] += 1
        return True
    if bname in ("mac-files-ctl", "clip-ctl", "safari-ctl"):
        routing["mac_files_clip"] += 1
        if arm == "baseline":
            routing["baseline_arm_violations"] += 1
        return True
    if bname == "node" or "playwright" in seg or "connectOverCDP" in seg:
        routing["playwright_node"] += 1
        return True
    if bname == "osascript" or "System Events" in seg:
        routing["osascript_ax"] += 1
        return True
    if bname in ("swift", "screencapture", "xattr", "mdls"):
        routing["other_native"] += 1
        return True
    return False


def classify_cmd(cmd: str, routing: dict[str, int], arm: str) -> None:
    if not cmd:
        return
    # Split compound shell commands AND inspect $(...) / `...` command substitutions.
    segments = list(re.split(r"&&|\|\||;|\||\n", cmd))
    for m in _CMD_SUBST_RE.finditer(cmd):
        inner = m.group(1) or m.group(2) or ""
        segments.extend(re.split(r"&&|\|\||;|\||\n", inner))
    matched_any = False
    for seg in segments:
        if _classify_segment(seg, routing, arm):
            matched_any = True
    # Also detect programmatic subprocess spawns of forbidden binaries inside node/python one-liners.
    if arm == "baseline" and _FORBIDDEN_CALL_RE.search(cmd):
        routing["baseline_arm_violations"] += 1
        matched_any = True
    if not matched_any:
        routing["other_shell"] += 1


def build_clean_path(arm: str) -> str:
    parts = [p for p in os.environ.get("PATH", "").split(":") if p]
    bin_str = str(BIN_DIR)
    bin_real = str(BIN_DIR.resolve())
    def_str = str(DEFAULT_BIN_DIR)
    def_real = str(DEFAULT_BIN_DIR.resolve())
    if arm == "mac-use":
        return f"{bin_str}:" + ":".join(p for p in parts if p not in (bin_str, bin_real))
    # Baseline arm: REMOVE ~/.local/bin (and any overridden BIN_DIR) so mac-use CLIs are NOT on PATH!
    # We invoke `claude` by absolute path from Python, so removing ~/.local/bin from child PATH is 100% clean.
    blocked = {bin_str, bin_real, def_str, def_real}
    return ":".join(p for p in parts if p not in blocked)


def run_one_task(
    worker: ChromeWorker,
    task: dict[str, Any],
    arm: str,
    model: str,
    timeout_sec: int,
    raw_dir: Path | None = None,
) -> dict[str, Any]:
    tid = task["id"]
    cat = task["category"]
    mode = task["mode"]
    t0 = time.monotonic()

    sandbox = Path(tempfile.mkdtemp(prefix=f"macuse-rw-sb-{arm}-{tid}-"))
    exec_cwd = Path(tempfile.mkdtemp(prefix=f"macuse-rw-ex-{arm}-{tid}-"))
    pb_name = f"mac-use-rw-pb-{exec_cwd.name}"
    native_meta: dict[str, Any] = {}

    front_before = get_frontmost_app()
    focus_monitor_stop = threading.Event()
    focus_stolen_live = [False]
    focus_stolen_app = [""]

    def _poll_focus() -> None:
        while not focus_monitor_stop.wait(0.25):
            cur = get_frontmost_app()
            if front_before[0] > 0 and cur[0] > 0 and cur[0] != front_before[0]:
                focus_stolen_live[0] = True
                focus_stolen_app[0] = cur[1]

    monitor_th: threading.Thread | None = None
    try:
        worker.start_fresh_for_task(task.get("start_url") or "")
        native_meta = setup_sandbox_and_native(task, sandbox)
        if mode != "web":
            monitor_th = threading.Thread(target=_poll_focus, daemon=True)
            monitor_th.start()

        prompt_body = task["prompt"].replace("{SANDBOX}", str(sandbox))
        guide = GUIDE_MAC_USE if arm == "mac-use" else GUIDE_BASELINE
        ctx_lines = [f"Sandbox folder: {sandbox}", f"Isolated pasteboard name ($CLIP_CTL_PASTEBOARD): {pb_name}"]
        if task.get("start_url"):
            ctx_lines.append(f"Active Chrome tab is already open at: {task['start_url']}")
        full_prompt = f"{guide}\n---\n" + "\n".join(ctx_lines) + f"\n\nUSER TASK:\n{prompt_body}\n"

        env = dict(os.environ)
        env["PATH"] = build_clean_path(arm)
        if arm == "mac-use" and os.environ.get("MAC_USE_BIN_DIR") and not env.get("MAC_USE_SHARE_DIR"):
            env["MAC_USE_SHARE_DIR"] = str(BIN_DIR)
        env["CHROME_CDP_PORT"] = str(worker.chrome_port)
        env["CLIP_CTL_PASTEBOARD"] = pb_name
        env["NODE_PATH"] = str(BENCH_NODE_MODULES)
        env["PWD"] = str(exec_cwd)
        env.pop("OLDPWD", None)

        claude_bin = str(DEFAULT_BIN_DIR / "claude")
        if not os.path.isfile(claude_bin):
            claude_bin = shutil.which("claude") or "claude"

        # Strictly isolated Claude invocation: ZERO user hooks, ZERO CLAUDE.md, ZERO skills, ZERO MCP servers!
        cmd = [
            claude_bin, "-p",
            "--permission-mode", "bypassPermissions",
            "--setting-sources", "",
            "--settings", '{"hooks":{}}',
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--no-session-persistence",
            "--output-format", "stream-json",
            "--verbose",
            "--model", model,
            full_prompt,
        ]

        timed_out = False
        rc = -1
        stdout = ""
        stderr = ""
        try:
            p = subprocess.run(cmd, cwd=str(exec_cwd), env=env, capture_output=True, text=True, timeout=timeout_sec)
            rc = p.returncode
            stdout = p.stdout
            stderr = p.stderr
        except subprocess.TimeoutExpired as e:
            timed_out = True
            stdout = e.stdout.decode("utf-8", errors="replace") if isinstance(e.stdout, bytes) else (e.stdout or "")
            stderr = e.stderr.decode("utf-8", errors="replace") if isinstance(e.stderr, bytes) else (e.stderr or "")

        if raw_dir is not None:
            try:
                raw_dir.mkdir(parents=True, exist_ok=True)
                (raw_dir / f"{tid}.jsonl").write_text(stdout, encoding="utf-8")
            except Exception as e:
                print(f"WARNING: failed to write raw trace for {tid} to {raw_dir}: {e}", file=sys.stderr)

        text_parts: list[str] = []
        tokens = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0}
        cost_usd = 0.0
        turns = 0
        provider_error = ""
        routing = {
            "chrome_ctl": 0,
            "mac_ax_ctl": 0,
            "mac_files_clip": 0,
            "playwright_node": 0,
            "osascript_ax": 0,
            "other_native": 0,
            "image_reads": 0,
            "other_shell": 0,
            "baseline_arm_violations": 0,
        }

        for ln in stdout.splitlines():
            ln = ln.strip()
            if not ln.startswith("{"):
                continue
            try:
                ev = json.loads(ln)
            except Exception:
                continue
            et = ev.get("type")
            if et == "assistant":
                msg = ev.get("message") or {}
                for blk in msg.get("content") or []:
                    bt = blk.get("type")
                    if bt == "text" and blk.get("text"):
                        text_parts.append(blk["text"])
                    elif bt == "tool_use":
                        tname = str(blk.get("name") or "").lower()
                        inp = blk.get("input") or {}
                        if tname in ("bash", "shell"):
                            classify_cmd(str(inp.get("command") or ""), routing, arm)
                        elif tname in ("read", "view"):
                            fp = str(inp.get("file_path") or inp.get("path") or "")
                            if fp.lower().endswith((".png", ".jpg", ".jpeg", ".webp")):
                                routing["image_reads"] += 1
            elif et == "result":
                turns = int(ev.get("num_turns") or turns)
                cost_usd = float(ev.get("total_cost_usd") or 0.0)
                if ev.get("result") and not text_parts:
                    text_parts.append(str(ev["result"]))
                u = ev.get("usage") or {}
                tokens["input"] = int(u.get("input_tokens") or 0)
                tokens["cache_read"] = int(u.get("cache_read_input_tokens") or 0)
                tokens["cache_write"] = int(u.get("cache_creation_input_tokens") or 0)
                tokens["output"] = int(u.get("output_tokens") or 0)
                if ev.get("is_error"):
                    provider_error = str(ev.get("result") or "")[:240]

        focus_monitor_stop.set()
        if monitor_th is not None:
            monitor_th.join(timeout=1.0)
        front_after = get_frontmost_app()
        focus_stolen = focus_stolen_live[0] or (front_before[0] > 0 and front_after[0] > 0 and front_before[0] != front_after[0])

        # Stop agent execution clock BEFORE running verifier so verifier latency never contaminates wall_sec.
        wall = round(time.monotonic() - t0, 2)
        t_ver0 = time.monotonic()
        verify_ctx = {
            "sandbox": sandbox,
            "chrome_port": worker.chrome_port,
            "pasteboard": pb_name,
            "secret_nonce": native_meta.get("secret_nonce", ""),
            "preview_token": native_meta.get("preview_token", ""),
            "preview_extra": native_meta.get("preview_extra", ""),
        }
        state_ok, details = verify_task(task, verify_ctx)
        verify_wall = round(time.monotonic() - t_ver0, 2)
        arm_clean = routing["baseline_arm_violations"] == 0
        passed = state_ok and (not timed_out) and (not provider_error) and (rc == 0) and arm_clean
        if not arm_clean:
            details.append(f"FAIL: baseline arm called forbidden mac-use binary ({routing['baseline_arm_violations']}x)")
        if state_ok and (timed_out or provider_error or rc != 0):
            details.append(f"FAIL: exec error rc={rc} timed_out={timed_out} err={provider_error!r}")

        return {
            "id": tid,
            "category": cat,
            "mode": mode,
            "arm": arm,
            "passed": passed,
            "state_verified": state_ok,
            "timed_out": timed_out,
            "exit_code": rc,
            "provider_error": provider_error,
            "focus_stolen": focus_stolen,
            "focus_stolen_app": focus_stolen_app[0] if focus_stolen_live[0] else (front_after[1] if focus_stolen else ""),
            "front_before": front_before[1],
            "front_after": front_after[1],
            "wall_sec": wall,
            "verify_wall_sec": verify_wall,
            "turns": turns,
            "tokens": tokens,
            "cost_usd": round(cost_usd, 6),
            "routing": routing,
            "verify_details": details,
            "agent_output_tail": "\n".join(text_parts).strip()[-350:],
        }
    finally:
        focus_monitor_stop.set()
        teardown_native(native_meta)
        worker.stop()
        shutil.rmtree(sandbox, ignore_errors=True)
        shutil.rmtree(exec_cwd, ignore_errors=True)


_CACHED_MOTOR_VERSION: str | None = None


def _detect_motor_version() -> str:
    global _CACHED_MOTOR_VERSION
    if _CACHED_MOTOR_VERSION is not None:
        return _CACHED_MOTOR_VERSION
    try:
        p = subprocess.run([CHROME_CTL, "--version"], capture_output=True, text=True, timeout=5)
        if p.returncode == 0:
            v = str(json.loads(p.stdout).get("version") or "").strip()
            if v:
                _CACHED_MOTOR_VERSION = v
                return v
    except Exception:
        pass
    vf = HERE.parent.parent / "VERSION"
    try:
        v = vf.read_text(encoding="utf-8").strip()
        if v:
            _CACHED_MOTOR_VERSION = v
            return v
    except Exception:
        pass
    _CACHED_MOTOR_VERSION = "dev"
    return "dev"


def summarize_arm(arm: str, model: str, results: list[dict[str, Any]], total_wall: float, expected: int) -> dict[str, Any]:
    rs = sorted(results, key=lambda x: x["id"])
    total = len(rs)
    passed = sum(1 for r in rs if r["passed"])
    walls = [r["wall_sec"] for r in rs]
    turns_list = [r["turns"] for r in rs]
    focus_steals = sum(1 for r in rs if r.get("focus_stolen"))
    tot_tokens = {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0}
    tot_routing: dict[str, int] = {}
    tot_cost = 0.0
    by_cat: dict[str, dict[str, Any]] = {}
    native_ax_tasks = 0

    for r in rs:
        c = by_cat.setdefault(r["category"], {"passed": 0, "total": 0, "walls": [], "cost_usd": 0.0})
        c["total"] += 1
        if r["passed"]:
            c["passed"] += 1
        c["walls"].append(r["wall_sec"])
        c["cost_usd"] += float(r["cost_usd"])
        for k, v in r["tokens"].items():
            tot_tokens[k] = tot_tokens.get(k, 0) + int(v)
        for k, v in r["routing"].items():
            tot_routing[k] = tot_routing.get(k, 0) + int(v)
        if r["mode"] != "web" and (
            r["routing"].get("mac_ax_ctl", 0) > 0
            or r["routing"].get("mac_files_clip", 0) > 0
            or r["routing"].get("osascript_ax", 0) > 0
            or r["routing"].get("other_native", 0) > 0
        ):
            native_ax_tasks += 1
        tot_cost += float(r["cost_usd"])

    cat_out = {}
    for cat, d in by_cat.items():
        cat_out[cat] = {
            "passed": d["passed"],
            "total": d["total"],
            "pass_rate_pct": round(100.0 * d["passed"] / max(1, d["total"]), 1),
            "median_sec": round(statistics.median(d["walls"]), 2),
            "cost_usd": round(d["cost_usd"], 4),
            "cost_usd_exact": round(d["cost_usd"], 6),
        }

    p95 = round(sorted(walls)[max(0, math.ceil(0.95 * len(walls)) - 1)], 2) if walls else 0.0
    is_done = total == expected
    return {
        "suite_type": "realworld_external_ab_50",
        "arm": arm,
        "model": model,
        "claude_isolation": "setting_sources_empty_no_hooks_no_mcp_no_skills_fresh_chrome_profile_per_task",
        "motor_version": _detect_motor_version(),
        "status": "completed" if is_done else "running",
        "completed": is_done,
        "expected_total": expected,
        "passed": passed,
        "total": total,
        "pass_rate_pct": round(100.0 * passed / max(1, total), 1),
        "total_wall_sec": round(total_wall, 2),
        "median_task_sec": round(statistics.median(walls), 2) if walls else 0.0,
        "p95_task_sec": p95,
        "median_turns": round(statistics.median(turns_list), 1) if turns_list else 0.0,
        "total_turns": sum(turns_list),
        "tokens": tot_tokens,
        "total_billable_tokens": tot_tokens["input"] + tot_tokens["output"] + tot_tokens["cache_read"] + tot_tokens["cache_write"],
        "total_cost_usd": round(tot_cost, 4),
        "total_cost_usd_exact": round(tot_cost, 6),
        "cost_methodology": "exact provider-reported claude CLI total_cost_usd (includes input, output, cache_read, cache_write)",
        "focus_steals": focus_steals,
        "native_ax_tasks_count": native_ax_tasks,
        "tool_routing": tot_routing,
        "by_category": cat_out,
        "failures": [
            {
                "id": r["id"],
                "category": r["category"],
                "wall_sec": r["wall_sec"],
                "turns": r["turns"],
                "cost_usd": r["cost_usd"],
                "timed_out": r["timed_out"],
                "verify_details": [x for x in r["verify_details"] if x.startswith("FAIL:")],
                "agent_output_tail": r["agent_output_tail"],
            }
            for r in rs
            if not r["passed"]
        ],
        "results": rs,
    }


def build_comparison(a: dict[str, Any], b: dict[str, Any]) -> dict[str, Any]:
    """Derive exact comparison metrics from unrounded per-task raw records after validating run parity."""
    if a.get("arm") != "mac-use" or b.get("arm") != "baseline":
        raise ValueError(f"Expected arms ('mac-use', 'baseline'), got ({a.get('arm')!r}, {b.get('arm')!r})")
    if not a.get("completed") or not b.get("completed"):
        raise ValueError("Cannot compare incomplete runs (completed must be True on both arms)")
    if a.get("model") != b.get("model"):
        raise ValueError(f"Model mismatch: {a.get('model')!r} vs {b.get('model')!r}")
    a_ids = sorted(str(r["id"]) for r in a.get("results", []))
    b_ids = sorted(str(r["id"]) for r in b.get("results", []))
    if not a_ids or a_ids != b_ids or len(a_ids) != int(a.get("expected_total") or 0):
        raise ValueError(f"Task ID mismatch or incomplete results ({len(a_ids)} vs {len(b_ids)}, expected={a.get('expected_total')})")

    def pct_delta(new_v: float, base_v: float) -> float:
        return round((new_v / base_v - 1.0) * 100.0, 1) if base_v else 0.0

    a_tot_cost = sum(float(r["cost_usd"]) for r in a["results"])
    b_tot_cost = sum(float(r["cost_usd"]) for r in b["results"])
    by_cat: dict[str, Any] = {}
    for cat in a["by_category"]:
        ca, cb = a["by_category"][cat], b["by_category"][cat]
        ca_walls = [float(r["wall_sec"]) for r in a["results"] if r["category"] == cat]
        cb_walls = [float(r["wall_sec"]) for r in b["results"] if r["category"] == cat]
        ca_cost = sum(float(r["cost_usd"]) for r in a["results"] if r["category"] == cat)
        cb_cost = sum(float(r["cost_usd"]) for r in b["results"] if r["category"] == cat)
        ma_med = statistics.median(ca_walls)
        mb_med = statistics.median(cb_walls)
        by_cat[cat] = {
            "mac_use_passed": ca["passed"],
            "baseline_passed": cb["passed"],
            "total": ca["total"],
            "mac_use_median_sec": round(ma_med, 2),
            "baseline_median_sec": round(mb_med, 2),
            "speedup_x": round(mb_med / ma_med, 2) if ma_med else 0.0,
            "mac_use_cost_usd": round(ca_cost, 4),
            "baseline_cost_usd": round(cb_cost, 4),
            "cost_delta_pct": pct_delta(ca_cost, cb_cost),
        }

    a_walls = sorted(float(r["wall_sec"]) for r in a["results"])
    b_walls = sorted(float(r["wall_sec"]) for r in b["results"])
    a_med = statistics.median(a_walls)
    b_med = statistics.median(b_walls)
    a_p95 = a_walls[max(0, math.ceil(0.95 * len(a_walls)) - 1)]
    b_p95 = b_walls[max(0, math.ceil(0.95 * len(b_walls)) - 1)]

    return {
        "suite_type": "realworld_external_ab_50_comparison",
        "model": a["model"],
        "claude_isolation": a["claude_isolation"],
        "motor_version": a["motor_version"],
        "tasks": a["total"],
        "mac_use": {
            "passed": a["passed"],
            "pass_rate_pct": a["pass_rate_pct"],
            "total_wall_sec": a["total_wall_sec"],
            "median_task_sec": round(a_med, 2),
            "p95_task_sec": round(a_p95, 2),
            "median_turns": a["median_turns"],
            "total_turns": a["total_turns"],
            "tokens": a["tokens"],
            "total_billable_tokens": a["total_billable_tokens"],
            "total_cost_usd": round(a_tot_cost, 4),
            "focus_steals": a["focus_steals"],
            "native_ax_tasks_count": a["native_ax_tasks_count"],
            "tool_routing": a["tool_routing"],
        },
        "baseline": {
            "passed": b["passed"],
            "pass_rate_pct": b["pass_rate_pct"],
            "total_wall_sec": b["total_wall_sec"],
            "median_task_sec": round(b_med, 2),
            "p95_task_sec": round(b_p95, 2),
            "median_turns": b["median_turns"],
            "total_turns": b["total_turns"],
            "tokens": b["tokens"],
            "total_billable_tokens": b["total_billable_tokens"],
            "total_cost_usd": round(b_tot_cost, 4),
            "focus_steals": b["focus_steals"],
            "native_ax_tasks_count": b["native_ax_tasks_count"],
            "tool_routing": b["tool_routing"],
        },
        "deltas": {
            "pass_rate_pp": round(a["pass_rate_pct"] - b["pass_rate_pct"], 1),
            "wall_speedup_x": round(b["total_wall_sec"] / a["total_wall_sec"], 2),
            "wall_delta_pct": pct_delta(a["total_wall_sec"], b["total_wall_sec"]),
            "median_speedup_x": round(b_med / a_med, 2),
            "median_delta_pct": pct_delta(a_med, b_med),
            "p95_speedup_x": round(b_p95 / a_p95, 2),
            "p95_delta_pct": pct_delta(a_p95, b_p95),
            "turns_delta_pct": pct_delta(a["total_turns"], b["total_turns"]),
            "output_tokens_delta_pct": pct_delta(a["tokens"]["output"], b["tokens"]["output"]),
            "cache_read_delta_pct": pct_delta(a["tokens"]["cache_read"], b["tokens"]["cache_read"]),
            "cache_write_delta_pct": pct_delta(a["tokens"]["cache_write"], b["tokens"]["cache_write"]),
            "cost_delta_pct": pct_delta(a_tot_cost, b_tot_cost),
        },
        "by_category": by_cat,
        "failure_notes": {
            "mac_use_failures": [
                f"{f['id']} ({f['category']}): {'; '.join(f['verify_details'])}" for f in a.get("failures", [])
            ],
            "baseline_failures": [
                f"{f['id']} ({f['category']}): {'; '.join(f['verify_details'])}" for f in b.get("failures", [])
            ],
        },
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="50-Task Real-World External & Native macOS A/B Ablation Runner")
    ap.add_argument("--arm", choices=("mac-use", "baseline"), help="Experimental arm")
    ap.add_argument("--compare", nargs=2, metavar=("MAC_USE_JSON", "BASELINE_JSON"), help="Generate comparison JSON from two arm files")
    ap.add_argument("--model", default="claude-haiku-5-5", help="Claude CLI model (identical across both arms)")
    ap.add_argument("--ids", default=None, help="Optional comma-separated task IDs (e.g. RW001,RW017,RW031)")
    ap.add_argument("--workers", type=int, default=4, help="Parallel Chrome workers for web-only tasks")
    ap.add_argument("--timeout", type=int, default=150, help="Per-task wall timeout seconds")
    ap.add_argument("--raw-dir", default=None, help="Optional directory to save per-task raw stream-json logs")
    ap.add_argument("--out", required=True, help="Output JSON path")
    args = ap.parse_args()

    if args.compare:
        a = json.loads(Path(args.compare[0]).read_text(encoding="utf-8"))
        b = json.loads(Path(args.compare[1]).read_text(encoding="utf-8"))
        comp = build_comparison(a, b)
        out_p = Path(args.out)
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_text(json.dumps(comp, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(comp["deltas"], indent=2))
        return 0
    if not args.arm:
        ap.error("--arm is required unless --compare is used")

    tasks = list(TASKS_50)
    if args.ids:
        wanted = {x.strip().upper() for x in args.ids.split(",") if x.strip()}
        tasks = [t for t in tasks if t["id"].upper() in wanted]
    if not tasks:
        print("No tasks selected", file=sys.stderr)
        return 1

    web_tasks = [t for t in tasks if t["mode"] == "web"]
    seq_tasks = [t for t in tasks if t["mode"] != "web"]
    n_workers = max(1, min(args.workers, len(web_tasks) if web_tasks else 1))
    workers = [ChromeWorker(i) for i in range(n_workers)]
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    results: list[dict[str, Any]] = []
    lock = threading.Lock()
    t0 = time.monotonic()

    def record(r: dict[str, Any]) -> None:
        with lock:
            results.append(r)
            done = len(results)
            ok_n = sum(1 for x in results if x["passed"])
            tag = "PASS" if r["passed"] else ("TIME" if r["timed_out"] else "FAIL")
            fnote = ""
            if not r["passed"]:
                fs = [d for d in r["verify_details"] if d.startswith("FAIL:")]
                fnote = " | " + "; ".join(fs[:2])
            fs_tag = " FOCUS_STOLEN!" if r.get("focus_stolen") else ""
            print(
                f"[{args.arm:8s} {done:2d}/{len(tasks)}] {tag} {r['id']} ({r['category']}) "
                f"{r['wall_sec']:5.1f}s turns={r['turns']:2d} ${r['cost_usd']:.4f} pass={ok_n}/{done}{fs_tag}{fnote}",
                flush=True,
            )
            snap = summarize_arm(args.arm, args.model, results, time.monotonic() - t0, len(tasks))
            tmp = out_path.with_suffix(out_path.suffix + ".tmp")
            tmp.write_text(json.dumps(snap, indent=2) + "\n", encoding="utf-8")
            os.replace(tmp, out_path)

    if seq_tasks and is_screen_locked():
        print("ERROR: macOS screen is locked (CGSSessionScreenIsLocked=Yes); unlock before running native/cross-app tasks.", file=sys.stderr)
        return 2

    caff_proc: subprocess.Popen[bytes] | None = None
    if seq_tasks and shutil.which("caffeinate"):
        try:
            caff_proc = subprocess.Popen(
                ["caffeinate", "-di", "-w", str(os.getpid())],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except Exception:
            caff_proc = None

    raw_dir = Path(args.raw_dir) if args.raw_dir else None
    if raw_dir is not None:
        raw_dir.mkdir(parents=True, exist_ok=True)

    try:
        print(f"Starting {n_workers} headless Chrome workers for arm={args.arm} model={args.model} ({len(tasks)} tasks)...", flush=True)

        if web_tasks:
            q = list(web_tasks)
            ql = threading.Lock()

            def wloop(w: ChromeWorker) -> None:
                while True:
                    with ql:
                        if not q:
                            return
                        t = q.pop(0)
                    record(run_one_task(w, t, args.arm, args.model, args.timeout, raw_dir=raw_dir))

            with concurrent.futures.ThreadPoolExecutor(max_workers=n_workers) as ex:
                for f in [ex.submit(wloop, w) for w in workers]:
                    f.result()

        if seq_tasks:
            for t in seq_tasks:
                if is_screen_locked():
                    print(f"ERROR: macOS screen became locked before {t['id']}; aborting to avoid confounded native timeouts.", file=sys.stderr)
                    return 2
                record(run_one_task(workers[0], t, args.arm, args.model, args.timeout, raw_dir=raw_dir))
    finally:
        for w in workers:
            w.stop()
        if caff_proc is not None:
            try:
                caff_proc.terminate()
            except Exception:
                pass

    final_doc = summarize_arm(args.arm, args.model, results, time.monotonic() - t0, len(tasks))
    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    tmp.write_text(json.dumps(final_doc, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, out_path)
    print(
        f"\nDONE arm={args.arm} model={args.model}: {final_doc['passed']}/{final_doc['total']} ({final_doc['pass_rate_pct']}%) "
        f"wall={final_doc['total_wall_sec']}s med={final_doc['median_task_sec']}s turns_med={final_doc['median_turns']} "
        f"cost=${final_doc['total_cost_usd']} focus_steals={final_doc['focus_steals']} native_ax_tasks={final_doc['native_ax_tasks_count']}",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
