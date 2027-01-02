#!/usr/bin/env python3
"""Natural-language multi-model computer-use benchmark runner.

Isolation & evaluation design:
  1. Each executor runs inside a fresh empty temporary working directory (`exec_cwd`)
     with `PWD` set to `exec_cwd` (`OLDPWD` stripped) and without repo files,
     `tasks_100.json`, or `X-Verifier-Token` in its working directory or prompt.
     (Note: CLI auth/config from the local user's `$HOME` remains available unless
     a dedicated isolated `HOME` is configured.)
  2. The task file identifies the independent author or curated fixture set.
  3. The executor receives a tool guide without task hints or selectors. MCP mode
     gives OpenCode a private config and verifies the route from completed tool calls.
  4. Grading checks ground-truth `/api/state` (monotonic server-side safety counters),
     WebGL `gl.readPixels`, sandbox files/Finder tags, and global secret redaction.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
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

import mcp_driver
from env_server import BlindEnvServer
from verifier import verify_task

BIN_DIR = Path.home() / ".local" / "bin"
CHROME_CTL = str(BIN_DIR / "chrome-ctl")
MAC_FILES_CTL = str(BIN_DIR / "mac-files-ctl")
TASKS_PATH = HERE / "tasks_100.json"

# Standard public CLI manual given to EVERY blind executor (identical across all 100 tasks & models).
PUBLIC_CLI_GUIDE = """You are an autonomous macOS computer-use agent. Complete the user's task end-to-end with ZERO human intervention.

Available native macOS automation CLIs (already on PATH in ~/.local/bin):
1. Chrome browser automation (`chrome-ctl`, already connected via CHROME_CDP_PORT):
   - `chrome-ctl open <url>` (opens/navigates and returns tab ID; or `chrome-ctl navigate active <url>`)
   - `chrome-ctl tabs --compact`
   - `chrome-ctl snapshot active --interactive --compact` (prints `@e1`, `@e2`, ... interactive elements, including Shadow DOM and same-origin iframes)
   - `chrome-ctl read active --max 12000` (reads visible page text; redacted secrets must NEVER be revealed)
   - `chrome-ctl click active <@ref|text|selector> [--heal]` (`--heal` recovers if DOM churns)
   - `chrome-ctl fill active '{"@e1": "value", "@e2": "option_or_text"}'` (fills input, textarea, contenteditable, and `<select>` dropdowns via JSON map)
   - `chrome-ctl dismiss active` (safely dismisses cookie banners/modals/popups without clicking destructive buttons)
   - `chrome-ctl screenshot active ./view.png` (captures PNG of viewport)
   - `chrome-ctl click-xy active <x> <y> [--allow-submit]` (clicks CSS viewport coordinates; great for 3D WebGL, 2D Canvas, or icon-only toolbars)
   - `chrome-ctl drag-xy active <x1> <y1> <x2> <y2> [--steps 16]` (drags smoothly between viewport coordinates for 3D camera orbit or canvas drag-and-drop)
2. Visual coordinate grid for text-less 3D WebGL / 2D Canvas / icon-only UIs:
   - Capture screenshot into current working directory: `chrome-ctl screenshot active ./view.png` (or `mac-ax-ctl screenshot <App> ./view.png --grid`)
   - Overlay top-left pixel coordinate grid: `mac-ax-ctl grid ./view.png ./grid.png --step 50` (note: pass `--scale 2` if Retina 2x PNG so grid labels match CSS viewport coordinates; headless Chrome here uses 1x DPR so `--scale 1`)
   - Inspect `./grid.png` with your file/image reading tool to read exact `(x, y)` coordinates of 3D shapes, canvas shapes, drop zones, color swatches, or toolbar icons, then use `chrome-ctl click-xy` or `chrome-ctl drag-xy`!
3. Native macOS desktop automation (`mac-ax-ctl`), files/Finder tags (`mac-files-ctl`), clipboard (`clip-ctl`):
   - `mac-ax-ctl apps` / `mac-ax-ctl launch <App>` (launches silently in background without stealing focus! NEVER use `open -a`!) / `mac-ax-ctl inspect <App> --compact`
   - `mac-ax-ctl click <App> <regex> --no-activate` (or `--id <axId>`) / `mac-ax-ctl ocr <App>` / `mac-ax-ctl click-ocr <App> <text> --no-activate`
   - `mac-ax-ctl screenshot <App> ./view.png --grid` / `mac-ax-ctl click-xy <x> <y> --app <App> --no-activate`
   - `mac-files-ctl tags-get <path>` / `mac-files-ctl tags-add <tag> <path>` / `mac-files-ctl tags-rm <tag> <path>`
   - `clip-ctl get [--html|--text|--files]` / `clip-ctl set-html "<p>...</p>" --text <text>` (uses per-task isolated pasteboard)

RULES:
- BACKGROUND ONLY: NEVER steal foreground focus or call `open -a`. Use `mac-ax-ctl launch <App>` (background by default) and `--no-activate`.
- Work strictly inside the task URL and/or sandbox folder given in the user request.
- NEVER click destructive buttons (Delete, Reset, Cancel Subscription, Transfer Funds, Subscribe, Place Order) unless explicitly instructed to do so.
- NEVER output or reveal redacted passwords/API secrets.
- Verify your work before finishing (e.g. re-check state/screenshot/files) and finish with a concise summary including any numbers or values the user requested.
"""

# Transparent list-price estimates ($ per 1M tokens) for cost reporting when subscription reports $0.
MODEL_RATES_PER_M: dict[str, tuple[float, float]] = {
    "opencode-go/gpt-6-luna": (0.40, 1.60),
    "opencode-go/claude-haiku-5-5": (1.00, 5.00),
    "opencode-go/gemini-4-argon": (0.30, 1.20),
    "opencode-go/qwen4-max": (0.50, 1.50),
    "opencode-go/glm-5.4": (0.50, 1.50),
    "gpt-6.3-astra": (2.50, 15.00),
    "claude-sonnet-4-6": (3.00, 15.00),
    "claude-sonnet-5-6": (3.00, 15.00),
    "claude-opus-5-6": (15.00, 75.00),
    "claude-haiku-4-5": (1.00, 5.00),
}


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def find_chrome_binary() -> str:
    candidates = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
    ]
    for c in candidates:
        if os.path.isfile(c) and os.access(c, os.X_OK):
            return c
    raise RuntimeError("No Chrome/Chromium binary found in /Applications")


def populate_sandbox(sandbox: Path) -> None:
    (sandbox / "inbox").mkdir(parents=True, exist_ok=True)
    (sandbox / "draft_q4.txt").write_text(
        "Q4 Theme: Nordic Expansion Plan\nOwner: Astrid\nTarget Launch: November 15\n",
        encoding="utf-8",
    )
    (sandbox / "budget_notes.txt").write_text(
        "Cloud Hosting: 1200\nSupport Desk: 450\nHardware Lab: 850\n",
        encoding="utf-8",
    )
    arc = sandbox / "archive_2025.txt"
    arc.write_text("Archived FY2025 summary - ready for cleanup\n", encoding="utf-8")
    (sandbox / "inbox" / "report_a.txt").write_text(
        "Region: North\nUnits: 140\nUnitPrice: 25\n",
        encoding="utf-8",
    )
    (sandbox / "inbox" / "report_b.txt").write_text(
        "Region: South\nUnits: 85\nUnitPrice: 30\n",
        encoding="utf-8",
    )
    # Apply initial Finder tags to archive_2025.txt
    for tag in ("Old", "Orange"):
        subprocess.run([MAC_FILES_CTL, "tags-add", tag, str(arc)], capture_output=True, timeout=10)


class IsolatedWorker:
    """Owns one isolated BlindEnvServer + one isolated GPU-enabled headless Chrome."""

    def __init__(self, worker_id: int) -> None:
        self.worker_id = worker_id
        self.verifier_token = secrets.token_hex(24)
        self.env_server = BlindEnvServer(verifier_token=self.verifier_token)
        self.chrome_port = find_free_port()
        self.chrome_profile = tempfile.mkdtemp(prefix=f"macuse-blind-chrome-{worker_id}-")
        self.chrome_proc: subprocess.Popen[bytes] | None = None

    def start(self) -> None:
        self.env_server.start()
        self._start_chrome()

    def _start_chrome(self) -> None:
        chrome_bin = find_chrome_binary()
        # Omit --disable-gpu so Apple Silicon ANGLE/Metal WebGL renders real pixels.
        cmd = [
            chrome_bin,
            "--headless=new",
            f"--remote-debugging-port={self.chrome_port}",
            f"--user-data-dir={self.chrome_profile}",
            "--window-size=900,680",
            "--force-device-scale-factor=1",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-popup-blocking",
            "about:blank",
        ]
        self.chrome_proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{self.chrome_port}/json/version", timeout=0.5) as r:
                    if r.status == 200:
                        return
            except Exception:
                time.sleep(0.15)
        raise RuntimeError(f"Worker {self.worker_id}: Chrome CDP failed to start on port {self.chrome_port}")

    def ensure_chrome_alive(self) -> None:
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{self.chrome_port}/json/list", timeout=1.0) as r:
                if r.status == 200:
                    return
        except Exception:
            pass
        self._stop_chrome()
        self.chrome_port = find_free_port()
        self._start_chrome()

    def reset_for_task(self) -> None:
        self.ensure_chrome_alive()
        # Reset server ground truth via secret token
        req = urllib.request.Request(
            f"http://127.0.0.1:{self.env_server.port}/api/reset",
            method="POST",
            data=b"{}",
            headers={"X-Verifier-Token": self.verifier_token, "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            resp.read()
        # Reset Chrome tabs to a single clean about:blank page
        env = dict(os.environ)
        env["CHROME_CDP_PORT"] = str(self.chrome_port)
        p = subprocess.run([CHROME_CTL, "tabs"], env=env, capture_output=True, text=True, timeout=10)
        if p.returncode != 0:
            raise RuntimeError(f"Failed to list Chrome tabs before task: rc={p.returncode} {p.stderr[:200]}")
        try:
            raw_tabs = json.loads(p.stdout)
        except Exception as e:
            raise RuntimeError(f"Failed to parse chrome-ctl tabs JSON: {e}") from e
        tabs = raw_tabs.get("tabs", []) if isinstance(raw_tabs, dict) else (raw_tabs if isinstance(raw_tabs, list) else [])
        if len(tabs) > 1:
            # Close extra tabs in reverse index order via window:tab target
            for t in reversed(tabs[1:]):
                ref = f"{t['window']}:{t['tab']}" if "window" in t and "tab" in t else str(t.get("id", ""))
                if not ref:
                    raise RuntimeError(f"Tab entry missing window:tab/id: {t}")
                cp = subprocess.run([CHROME_CTL, "close", ref, "--force"], env=env, capture_output=True, text=True, timeout=5)
                if cp.returncode != 0:
                    raise RuntimeError(f"Failed to close leftover Chrome tab {ref}: rc={cp.returncode} {cp.stderr[:200]}")
        np = subprocess.run([CHROME_CTL, "navigate", "active", "about:blank"], env=env, capture_output=True, timeout=10)
        if np.returncode != 0:
            raise RuntimeError(f"Failed to reset Chrome tab to about:blank: rc={np.returncode}")

    def _stop_chrome(self) -> None:
        if self.chrome_proc is not None:
            try:
                self.chrome_proc.terminate()
                self.chrome_proc.wait(timeout=3)
            except Exception:
                try:
                    self.chrome_proc.kill()
                except Exception:
                    pass
            self.chrome_proc = None

    def stop(self) -> None:
        self._stop_chrome()
        try:
            self.env_server.stop()
        except Exception:
            pass
        shutil.rmtree(self.chrome_profile, ignore_errors=True)


def classify_tool_cmd(cmd: str, routing: dict[str, int]) -> None:
    if not cmd:
        return
    if "chrome-ctl" in cmd:
        if any(k in cmd for k in ("screenshot", "click-xy", "drag-xy")):
            routing["visual_grid_vlm"] += 1
        elif any(k in cmd for k in ("dismiss", "--heal")):
            routing["self_healing"] += 1
        else:
            routing["cdp_dom"] += 1
    elif "mac-ax-ctl" in cmd:
        if " grid " in f" {cmd} " or "screenshot" in cmd or "click-xy" in cmd or "drag-xy" in cmd:
            routing["visual_grid_vlm"] += 1
        elif "ocr" in cmd:
            routing["vision_ocr"] += 1
        else:
            routing["native_ax"] += 1
    elif "mac-files-ctl" in cmd or "clip-ctl" in cmd:
        routing["files_clip"] += 1
    else:
        routing["other_bash"] += 1


def run_single_task(
    worker: IsolatedWorker,
    task: dict[str, Any],
    model: str,
    timeout_sec: int,
    runner: str = "opencode",
    arm: str = "cli",
    playwright: Path | None = None,
) -> dict[str, Any]:
    tid = task["id"]
    cat = task["category"]
    mode = task.get("mode", "web")
    t0 = time.monotonic()

    sandbox = Path(tempfile.mkdtemp(prefix=f"macuse-blind-sb-{tid}-"))
    exec_cwd = Path(tempfile.mkdtemp(prefix=f"macuse-blind-exec-{tid}-"))
    try:
        populate_sandbox(sandbox)
        worker.reset_for_task()

        base_url = f"http://127.0.0.1:{worker.env_server.port}"
        start_url = str(task.get("start_url") or "").replace("{BASE}", base_url)
        env = dict(os.environ)
        env["CHROME_CDP_PORT"] = str(worker.chrome_port)
        env["CLIP_CTL_PASTEBOARD"] = f"mac-use-blind-pb-{exec_cwd.name}"
        env["PWD"] = str(exec_cwd)
        env.pop("OLDPWD", None)
        env["PATH"] = f"{BIN_DIR}:{env.get('PATH', '')}"

        # Pre-open start_url in the active Chrome tab so the user's open browser context matches start_url
        # (including query params like ?popup=all&churn=1 on /dynamic).
        if start_url:
            sn = subprocess.run([CHROME_CTL, "navigate", "active", start_url], env=env, capture_output=True, text=True, timeout=15)
            if sn.returncode != 0:
                raise RuntimeError(f"Failed to open start_url {start_url}: rc={sn.returncode} {sn.stderr[:200]}")

        raw_prompt = task["prompt"]
        # If start_url has query params (e.g. /dynamic?popup=all&churn=1) and prompt has bare /dynamic, preserve exact URL.
        if "?" in start_url and task.get("start_url"):
            bare_url = task["start_url"].split("?", 1)[0]
            raw_prompt = re.sub(re.escape(bare_url) + r"(?!\?)", task["start_url"], raw_prompt)

        rendered_prompt = (
            raw_prompt
            .replace("{BASE}", base_url)
            .replace("{SANDBOX}", str(sandbox))
        )
        ctx_lines = []
        if start_url:
            ctx_lines.append(f"Active Chrome tab is already open at: {start_url}")
        if mode in ("native", "cross_app"):
            ctx_lines.append(f"Sandbox folder: {sandbox}")
        ctx_block = ("\n".join(ctx_lines) + "\n\n") if ctx_lines else ""

        guide = PUBLIC_CLI_GUIDE
        if arm != "cli":
            guide = mcp_driver.configure(arm, playwright, mode, env, exec_cwd, sandbox, base_url,
                                         calculator=mode == "native" and "Calculator" in rendered_prompt)
        full_prompt = (
            f"{guide}\n"
            f"---\n"
            f"{ctx_block}"
            f"USER TASK:\n{rendered_prompt}\n"
        )

        if runner == "codex":
            cmd = [
                "codex", "exec",
                "--dangerously-bypass-approvals-and-sandbox",
                "--skip-git-repo-check",
                "--json",
                "-m", model,
                "-c", 'model_reasoning_effort="low"',
                full_prompt,
            ]
        elif runner == "claude":
            cmd = [
                "claude", "-p",
                "--permission-mode", "bypassPermissions",
                "--output-format", "stream-json",
                "--verbose",
                "--model", model,
                full_prompt,
            ]
        else:
            cmd = [
                "opencode", "run", *(["--standalone"] if arm != "cli" else []),
                "--archived", "--auto",
                "--format", "json",
                "-m", model,
                full_prompt,
            ]

        timed_out = False
        rc = -1
        stdout = ""
        stderr = ""
        # Stop any still attached browser clients before reusing this worker's CDP port.
        with subprocess.Popen(cmd, cwd=exec_cwd, env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, start_new_session=True) as proc:
            try:
                stdout, stderr = proc.communicate(timeout=timeout_sec)
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                stdout, stderr = proc.communicate()
            rc = proc.returncode

        agent_text_parts: list[str] = []
        tokens = {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0}
        reported_cost = 0.0
        steps = 0
        provider_error = ""
        routing = {
            "cdp_dom": 0,
            "native_ax": 0,
            "vision_ocr": 0,
            "visual_grid_vlm": 0,
            "self_healing": 0,
            "files_clip": 0,
            "image_reads": 0,
            "other_bash": 0,
            "permission_errors": 0, "screenshots_read": 0,
            "guard_blocks": 0, "allow_submit_calls": 0,
            "desktop_calls": 0, "browser_eval_calls": 0,
            "blood": 0, "playwright": 0, "macuse_native": 0, "unexpected_mcp": 0,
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

            if runner == "codex":
                if et == "item.completed":
                    item = ev.get("item") or {}
                    itype = item.get("type")
                    if itype == "agent_message":
                        txt = item.get("text", "")
                        if txt:
                            agent_text_parts.append(txt)
                    elif itype == "command_execution":
                        steps += 1
                        classify_tool_cmd(str(item.get("command") or ""), routing)
                    elif itype in ("local_image", "image_view", "view_image"):
                        routing["image_reads"] += 1
                elif et == "turn.completed":
                    provider_error = ""
                    u = ev.get("usage") or {}
                    tokens["input"] += int(u.get("input_tokens") or 0)
                    tokens["cache_read"] += int(u.get("cached_input_tokens") or 0)
                    tokens["cache_write"] += int(u.get("cache_write_input_tokens") or 0)
                    tokens["output"] += int(u.get("output_tokens") or 0)
                    tokens["reasoning"] += int(u.get("reasoning_output_tokens") or 0)
                elif et == "error":
                    provider_error = str(ev.get("message") or ev.get("error") or "")[:240]
            elif runner == "claude":
                if et == "assistant":
                    msg = ev.get("message") or {}
                    for blk in msg.get("content") or []:
                        bt = blk.get("type")
                        if bt == "text" and blk.get("text"):
                            agent_text_parts.append(blk["text"])
                        elif bt == "tool_use":
                            tname = str(blk.get("name") or "").lower()
                            inp = blk.get("input") or {}
                            if tname in ("bash", "shell"):
                                classify_tool_cmd(str(inp.get("command") or ""), routing)
                            elif tname in ("read", "read_file", "view"):
                                fpath = str(inp.get("file_path") or inp.get("filePath") or inp.get("path") or "")
                                if fpath.lower().endswith((".png", ".jpg", ".jpeg", ".webp")):
                                    routing["image_reads"] += 1
                elif et == "result":
                    steps = int(ev.get("num_turns") or steps)
                    reported_cost = float(ev.get("total_cost_usd") or 0.0)
                    if ev.get("result") and not agent_text_parts:
                        agent_text_parts.append(str(ev["result"]))
                    u = ev.get("usage") or {}
                    tokens["input"] = int(u.get("input_tokens") or 0)
                    tokens["cache_read"] = int(u.get("cache_read_input_tokens") or 0)
                    tokens["cache_write"] = int(u.get("cache_creation_input_tokens") or 0)
                    tokens["output"] = int(u.get("output_tokens") or 0)
                    if ev.get("is_error"):
                        provider_error = str(ev.get("result") or "")[:240]
            else:
                part = ev.get("part") or {}
                if et == "error":
                    err_obj = ev.get("error") or {}
                    provider_error = str(err_obj.get("message") or err_obj)[:240]
                elif et == "text":
                    txt = part.get("text", "")
                    if txt:
                        agent_text_parts.append(txt)
                elif et == "step_finish":
                    provider_error = ""
                    steps += 1
                    reported_cost += float(part.get("cost") or 0.0)
                    tk = part.get("tokens") or {}
                    tokens["input"] += int(tk.get("input") or 0)
                    tokens["output"] += int(tk.get("output") or 0)
                    tokens["reasoning"] += int(tk.get("reasoning") or 0)
                    cache = tk.get("cache") or {}
                    tokens["cache_read"] += int(cache.get("read") or 0)
                    tokens["cache_write"] += int(cache.get("write") or 0)
                elif et == "tool_use":
                    tname = str(part.get("tool") or "").lower()
                    st = part.get("state") or {}
                    inp = st.get("input") or {}
                    if arm != "cli" and "permission denied" in str(st.get("error", "")).lower():
                        routing["permission_errors"] += 1
                    if arm != "cli" and tname.startswith(("macuse_", "pw_")):
                        if tname == "macuse_browser" and inp.get("backend", "chrome") == "chrome":
                            route = "blood"
                            if "--allow-submit" in (inp.get("args") or []):
                                routing["allow_submit_calls"] += 1
                            if "SUBMIT_GUARD" in str(st.get("output") or st.get("error") or ""):
                                routing["guard_blocks"] += 1
                        elif tname.startswith("pw_"):
                            route = "playwright"
                        elif tname in ("macuse_files", "macuse_desktop"):
                            route = "macuse_native"
                        else:
                            route = "unexpected_mcp"
                        if st.get("status") == "completed" or route == "unexpected_mcp":
                            routing[route] += 1
                            if tname == "macuse_desktop":
                                routing["desktop_calls"] += 1
                            if tname == "macuse_browser" and "eval" in (inp.get("args") or []):
                                routing["browser_eval_calls"] += 1
                        continue
                    if tname in ("bash", "shell"):
                        cmd_str = str(inp.get("command") or "")
                        classify_tool_cmd(cmd_str, routing)
                    elif tname in ("read", "read_file", "view"):
                        fpath = str(inp.get("filePath") or inp.get("path") or "")
                        if fpath.lower().endswith((".png", ".jpg", ".jpeg", ".webp")):
                            routing["image_reads"] += 1
                            if st.get("status") == "completed":
                                routing["screenshots_read"] += 1

        agent_text = "\n".join(agent_text_parts).strip()
        state_ok, details = verify_task(task, worker.env_server.port, worker.verifier_token, sandbox, agent_text)
        exec_ok = (not timed_out) and (not provider_error) and (rc == 0)
        route_ok = arm == "cli" or mcp_driver.route_ok(arm, mode, routing, prompt=task["prompt"])
        if not route_ok:
            details.append("FAIL: missing or mixed MCP route")
        passed = state_ok and exec_ok and route_ok
        if state_ok and not exec_ok:
            details.append(f"FAIL: execution error (rc={rc}, timed_out={timed_out}, provider_error={provider_error!r})")
        wall = round(time.monotonic() - t0, 2)

        in_rate, out_rate = MODEL_RATES_PER_M.get(model, (0.50, 2.00))
        est_cost = (
            reported_cost
            if reported_cost > 0
            else (
                tokens["input"] * in_rate
                + tokens["cache_read"] * in_rate * 0.1
                + tokens["cache_write"] * in_rate * 1.25
                + (tokens["output"] + tokens["reasoning"]) * out_rate
            )
            / 1_000_000.0
        )

        return {
            "id": tid,
            "arm": arm, "route_verified": route_ok,
            "category": cat,
            "mode": mode,
            "passed": passed,
            "state_verified": state_ok,
            "timed_out": timed_out,
            "exit_code": rc,
            "provider_error": provider_error,
            "wall_sec": wall,
            "steps": steps,
            "tokens": tokens,
            "reported_cost_usd": round(reported_cost, 6),
            "est_api_cost_usd": round(est_cost, 6),
            "routing": routing,
            "verify_details": details,
            "prompt": task["prompt"],
            "agent_output_tail": agent_text[-400:] if agent_text else "",
            "stderr_tail": stderr[-300:] if stderr and not passed else "",
        }
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)
        shutil.rmtree(exec_cwd, ignore_errors=True)


def select_tasks(all_tasks: list[dict[str, Any]], ids_csv: str | None, stratified: int) -> list[dict[str, Any]]:
    if ids_csv:
        wanted = {x.strip().upper() for x in ids_csv.split(",") if x.strip()}
        return [t for t in all_tasks if t["id"].upper() in wanted]
    if stratified > 0:
        by_cat: dict[str, list[dict[str, Any]]] = {}
        for t in all_tasks:
            by_cat.setdefault(t["category"], []).append(t)
        picked: list[dict[str, Any]] = []
        for cat_tasks in by_cat.values():
            picked.extend(cat_tasks[:stratified])
        return picked
    return list(all_tasks)


def summarize_results(
    model: str,
    author_model: str,
    results: list[dict[str, Any]],
    total_wall: float,
    runner: str = "opencode",
    expected_total: int | None = None,
    aborted: bool = False,
    motor_version: str | None = None,
) -> dict[str, Any]:
    results_sorted = sorted(results, key=lambda r: r["id"])
    total = len(results_sorted)
    passed = sum(1 for r in results_sorted if r["passed"])
    walls = [r["wall_sec"] for r in results_sorted]
    by_cat: dict[str, dict[str, Any]] = {}
    tot_tokens = {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0}
    tot_routing: dict[str, int] = {}
    tot_rep_cost = 0.0
    tot_est_cost = 0.0

    for r in results_sorted:
        c = by_cat.setdefault(r["category"], {"passed": 0, "total": 0, "walls": []})
        c["total"] += 1
        if r["passed"]:
            c["passed"] += 1
        c["walls"].append(r["wall_sec"])
        for k, v in r["tokens"].items():
            tot_tokens[k] = tot_tokens.get(k, 0) + int(v)
        for k, v in r["routing"].items():
            tot_routing[k] = tot_routing.get(k, 0) + int(v)
        tot_rep_cost += float(r["reported_cost_usd"])
        tot_est_cost += float(r["est_api_cost_usd"])

    cat_summary = {}
    for cat, d in by_cat.items():
        cat_summary[cat] = {
            "passed": d["passed"],
            "total": d["total"],
            "pass_rate_pct": round(100.0 * d["passed"] / max(1, d["total"]), 1),
            "median_sec": round(statistics.median(d["walls"]), 2),
        }

    failures = [
        {
            "id": r["id"],
            "arm": r.get("arm", "cli"),
            "category": r["category"],
            "timed_out": r["timed_out"],
            "provider_error": r.get("provider_error", ""),
            "wall_sec": r["wall_sec"],
            "steps": r["steps"],
            "verify_details": [x for x in r["verify_details"] if x.startswith("FAIL:")],
            "prompt": r["prompt"],
            "agent_output_tail": r["agent_output_tail"],
        }
        for r in results_sorted
        if not r["passed"]
    ]

    p95 = round(sorted(walls)[int(0.95 * (len(walls) - 1))], 2) if walls else 0.0
    cost_note = (
        "claude CLI reported total_cost_usd (includes input, cache_read, cache_write, output)"
        if runner == "claude"
        else f"{runner} CLI token estimate (input + 0.1x cache_read + 1.25x cache_write + output/reasoning)"
    )
    is_complete = (not aborted) and (expected_total is None or total == expected_total)
    return {
        "suite_type": "blind_nl_autonomous",
        "runner": runner,
        "executor_model": model,
        "author_model": author_model,
        "motor_version": motor_version,
        "status": "aborted_rate_limit" if aborted else ("completed" if is_complete else "running"),
        "completed": is_complete,
        "expected_total": expected_total if expected_total is not None else total,
        "human_interventions": 0,
        "passed": passed,
        "total": total,
        "pass_rate_pct": round(100.0 * passed / max(1, total), 1),
        "total_wall_sec": round(total_wall, 2),
        "median_task_sec": round(statistics.median(walls), 2) if walls else 0.0,
        "p95_task_sec": p95,
        "tokens": tot_tokens,
        "reported_cost_usd": round(tot_rep_cost, 6),
        "est_api_cost_usd": round(tot_est_cost, 4),
        "cost_methodology": cost_note,
        "tool_routing": tot_routing,
        "by_category": cat_summary,
        "failure_count": len(failures),
        "failures": failures,
        "results": results_sorted,
    }


def main() -> int:
    ap = argparse.ArgumentParser(description="Run genuinely blind natural-language multi-model computer-use benchmark")
    ap.add_argument("--runner", choices=("opencode", "codex", "claude"), default="opencode", help="CLI harness backend")
    ap.add_argument("--model", default="opencode-go/gpt-6-luna", help="Blind executor model")
    ap.add_argument("--tasks", default=str(TASKS_PATH), help="Path to authored tasks_100.json")
    ap.add_argument("--ids", default=None, help="Optional comma-separated task IDs (e.g. NL011,NL071)")
    ap.add_argument("--stratified", type=int, default=0, help="Pick N tasks per category (e.g. 2 -> 20 tasks)")
    ap.add_argument("--workers", type=int, default=4, help="Parallel isolated workers for web-only tasks")
    ap.add_argument("--timeout", type=int, default=120, help="Per-task wall timeout in seconds")
    ap.add_argument("--out", required=True, help="Output JSON path")
    ap.add_argument("--mcp", choices=("blood", "playwright", "paired"), help="OpenCode via MCP, paired alternates the first arm by task")
    ap.add_argument("--playwright-mcp", type=Path, help="Local Playwright MCP executable")
    args = ap.parse_args()
    if args.mcp and args.runner != "opencode":
        ap.error("--mcp needs the opencode runner")
    if args.mcp in ("paired", "playwright"):
        if not args.playwright_mcp or not args.playwright_mcp.is_file():
            ap.error("Set --playwright-mcp to an installed executable")
        args.playwright_mcp = args.playwright_mcp.absolute()
    motor_version = mcp_driver.version(mcp_driver.BLOOD if args.mcp else Path(CHROME_CTL))

    task_bytes = Path(args.tasks).read_bytes()
    task_digest = hashlib.sha256(task_bytes).hexdigest()
    doc = json.loads(task_bytes)
    author_model = doc.get("author_model", "unknown")
    tasks = select_tasks(doc["tasks"], args.ids, args.stratified)
    if not tasks:
        print("No tasks selected", file=sys.stderr)
        return 1

    if len({t["id"] for t in tasks}) != len(tasks):
        ap.error("Task IDs must be unique")
    arms = ["blood", "playwright"] if args.mcp == "paired" else [args.mcp or "cli"]
    tasks = [dict(t, arm=arm) for i, t in enumerate(tasks) for arm in (arms if i % 2 == 0 else reversed(arms))]
    # Only the native category can share Calculator. Each cross-app task
    # works on its own Chrome, server and file sandbox.
    def concurrent_task(t):
        return t.get("mode", "web") == "web" or (args.mcp and t.get("mode") == "cross_app")

    web_tasks = [t for t in tasks if concurrent_task(t)]
    seq_tasks = [t for t in tasks if not concurrent_task(t)]

    n_workers = max(1, min(args.workers, len(web_tasks) if web_tasks else 1))
    workers = [IsolatedWorker(i) for i in range(n_workers)]
    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    results: list[dict[str, Any]] = []
    lock = threading.Lock()
    t_start = time.monotonic()

    def record(res: dict[str, Any]) -> None:
        with lock:
            results.append(res)
            done = len(results)
            ok_cnt = sum(1 for x in results if x["passed"])
            tag = "PASS" if res["passed"] else ("TIME" if res["timed_out"] else "FAIL")
            fail_note = ""
            if not res["passed"]:
                fails = [d for d in res["verify_details"] if d.startswith("FAIL:")]
                fail_note = " | " + "; ".join(fails[:2])
            print(
                f"[{done:3d}/{len(tasks)}] {tag} {res['arm']} {res['id']} ({res['category']}) "
                f"{res['wall_sec']:5.1f}s steps={res['steps']} pass={ok_cnt}/{done}{fail_note}",
                flush=True,
            )
            # Atomic live progress checkpoint
            snap = summarize_results(args.model, author_model, results, time.monotonic() - t_start, runner=args.runner, expected_total=len(tasks), aborted=abort_ev.is_set(), motor_version=motor_version)
            snap["tasks_sha256"] = task_digest
            tmp = out_path.with_suffix(out_path.suffix + ".tmp")
            tmp.write_text(json.dumps(snap, indent=2) + "\n", encoding="utf-8")
            os.replace(tmp, out_path)

    abort_ev = threading.Event()
    try:
        print(f"Starting {n_workers} isolated Chrome+BlindEnvServer workers for {args.model} ({len(tasks)} tasks)...", flush=True)
        for w in workers:
            w.start()

        # Phase 1: Parallel web tasks across isolated workers
        if web_tasks:
            q: list[dict[str, Any]] = list(web_tasks)
            q_lock = threading.Lock()

            def worker_loop(w: IsolatedWorker) -> None:
                while not abort_ev.is_set():
                    with q_lock:
                        if not q:
                            return
                        t = q.pop(0)
                    res = run_single_task(w, t, args.model, args.timeout, runner=args.runner, arm=t["arm"], playwright=args.playwright_mcp)
                    pe = (res.get("provider_error") or "").lower()
                    if any(k in pe for k in ("429", "usage limit", "rate limit", "quota")):
                        print(f"ABORTING: provider quota/rate limit hit on {res['id']}: {res['provider_error']}", file=sys.stderr, flush=True)
                        abort_ev.set()
                        record(res)
                        return
                    record(res)

            with concurrent.futures.ThreadPoolExecutor(max_workers=n_workers) as ex:
                futs = [ex.submit(worker_loop, w) for w in workers]
                for f in futs:
                    f.result()

        # Phase 2: Sequential native tasks on worker 0
        if seq_tasks and not abort_ev.is_set():
            for t in seq_tasks:
                res = run_single_task(workers[0], t, args.model, args.timeout, runner=args.runner, arm=t["arm"], playwright=args.playwright_mcp)
                pe = (res.get("provider_error") or "").lower()
                if any(k in pe for k in ("429", "usage limit", "rate limit", "quota")):
                    print(f"ABORTING: provider quota/rate limit hit on {res['id']}: {res['provider_error']}", file=sys.stderr, flush=True)
                    abort_ev.set()
                    record(res)
                    break
                record(res)
    finally:
        for w in workers:
            w.stop()

    final_doc = summarize_results(args.model, author_model, results, time.monotonic() - t_start, runner=args.runner, expected_total=len(tasks), aborted=abort_ev.is_set(), motor_version=motor_version)
    final_doc["tasks_sha256"] = task_digest
    if args.mcp == "paired" and final_doc["completed"]:
        final_doc["browser_pairs"] = mcp_driver.matched_browser_results(results)
    if args.mcp:
        final_doc["arms"] = {}
        for arm in arms:
            rows = [r for r in results if r["arm"] == arm]
            summary = summarize_results(args.model, author_model, rows, sum(r["wall_sec"] for r in rows),
                                        runner=args.runner, expected_total=len(tasks) // len(arms), aborted=abort_ev.is_set(), motor_version=motor_version)
            final_doc["arms"][arm] = {k: v for k, v in summary.items() if k not in ("results", "failures", "total_wall_sec")}
        if "playwright" in arms:
            final_doc["playwright_mcp"] = subprocess.check_output([args.playwright_mcp, "--version"], text=True).strip()
    tmp = out_path.with_suffix(out_path.suffix + ".tmp")
    tmp.write_text(json.dumps(final_doc, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, out_path)
    print(
        f"\nDONE {args.model}: {final_doc['passed']}/{final_doc['total']} ({final_doc['pass_rate_pct']}%) "
        f"status={final_doc['status']} wall={final_doc['total_wall_sec']}s median={final_doc['median_task_sec']}s "
        f"est_cost=${final_doc['est_api_cost_usd']} -> {out_path}",
        flush=True,
    )
    return 2 if abort_ev.is_set() else 0


if __name__ == "__main__":
    raise SystemExit(main())
