"""Restrict a benchmark client to one tab. Relay actual MCP responses unchanged."""
import json
import os
import re
import subprocess
import sys
import threading
from pathlib import Path

REF_RE = re.compile(r"^@e[0-9]+$")

READ = {"read", "snapshot", "screenshot"}
ACT = {"click", "fill", "press", "select", "check", "uncheck", "click-xy", "drag-xy",
       "drag", "hover", "scroll", "reload", "wait", "batch"}
BATCH_OPS = {"click", "dblclick", "check", "uncheck", "fill", "select", "press",
             "scroll", "sleep", "click-xy", "drag-xy", "drag", "hover", "snapshot", "read"}
FLAGS = {"--main", "--interactive", "--compact", "--diff", "--max", "--rows", "--limit",
         "--find", "--context", "--meta", "--query", "--selector", "--full-page"}
LOCAL = {"--snapshot", "--heal", "--double", "--css", "--press", "--click", "--set",
         "--shift", "--alt", "--ctrl", "--meta", "--allow-submit",
         "--hold-ms", "--count", "--steps", "--ms", "--wait"}

PW_READ = {"browser_snapshot", "browser_take_screenshot", "browser_find"}
PW_ACT = {"browser_click", "browser_hover", "browser_drag", "browser_type", "browser_fill_form",
          "browser_select_option", "browser_press_key", "browser_mouse_move_xy",
          "browser_mouse_click_xy", "browser_mouse_drag_xy", "browser_mouse_down",
          "browser_mouse_up", "browser_mouse_wheel", "browser_wait_for", "browser_handle_dialog",
          "browser_navigate"}


def allowed(params, live, arm="blood", task_url=""):
    if not isinstance(params, dict):
        return False
    if arm == "playwright":
        name = params.get("name")
        data = params.get("arguments")
        if data is None:
            data = {}
        if not isinstance(data, dict):
            return False
        if live:
            return name in PW_READ
        if name == "browser_navigate":
            # Only allow reloading the exact task page, never navigating elsewhere.
            return bool(task_url) and data.get("url") == task_url
        return name in (PW_READ | PW_ACT)
    if params.get("name") != "browser":
        return False
    data = params.get("arguments")
    if not isinstance(data, dict) or data.keys() - {"backend", "args", "timeoutSec"}:
        return False
    a = data.get("args")
    if (data.get("backend", "chrome") != "chrome" or not isinstance(a, list)
            or not all(isinstance(s, str) and "\x00" not in s for s in a)
            or len(a) < 2 or a[1] != "active" or a[0] not in (READ if live else READ | ACT)):
        return False
    if a[0] == "screenshot":
        rest = a[2:]
        name = None
        i = 0
        while i < len(rest):
            tok = rest[i]
            if tok == "--full-page":
                i += 1
            elif tok == "--selector":
                if i + 1 >= len(rest) or not rest[i + 1] or rest[i + 1].startswith("-"):
                    return False
                i += 2
            elif tok.startswith("-") or name is not None:
                return False
            else:
                name = tok
                i += 1
        if not name or not name.endswith(".png") or Path(name).name != name or name.startswith(".") or "/" in name or "\\" in name:
            return False
        return True
    if a[0] == "wait":
        # Only allow bounded sleep (`wait active --ms N`), never arbitrary JS evaluation.
        return len(a) == 4 and a[2] == "--ms" and a[3].isdigit() and 1 <= int(a[3]) <= 30000
    if a[0] == "batch":
        if len(a) < 3 or a[2] == "-":
            return False
        try:
            steps = json.loads(a[2])
        except ValueError:
            return False
        if not isinstance(steps, list) or not (1 <= len(steps) <= 256):
            return False
        for step in steps:
            if not isinstance(step, dict) or step.get("op") not in BATCH_OPS:
                return False
            if step.get("allowSubmit"):
                ref_val = str(step.get("ref") or step.get("query") or "")
                ok_sub = (step.get("op") == "click" and bool(REF_RE.fullmatch(ref_val))
                          and not step.get("heal") and not step.get("fallback")
                          and not step.get("selector") and not step.get("scope"))
                if not ok_sub:
                    return False
            if step.get("op") == "sleep":
                ms = step.get("ms")
                if not isinstance(ms, (int, float)) or not (0 <= ms <= 15000):
                    return False
        return all(not v.startswith("--") or v in (FLAGS | LOCAL) for v in a[3:])
    if any(v.startswith("--") and v not in (FLAGS if live else FLAGS | LOCAL) for v in a[2:]):
        return False
    if "--allow-submit" in a and (a[0] != "click" or len(a) < 3 or not REF_RE.fullmatch(a[2]) or "--heal" in a):
        return False
    return True


def main():
    args = sys.argv[1:]
    arm = "blood"
    if len(args) >= 2 and args[0] == "--arm":
        arm = args[1]
        args = args[2:]
    live = args[0] == "live"
    task_url = os.environ.get("BENCH_TASK_URL", "")
    lock = threading.Lock()
    out_lock = threading.Lock()
    pending = {}

    def emit(obj):
        with out_lock:
            print(json.dumps(obj), flush=True)

    with subprocess.Popen(args[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as server:
        def pump_stdout():
            for raw in server.stdout:
                if not raw.strip():
                    continue
                response = json.loads(raw)
                # Forward notifications and server-initiated requests (e.g. roots/list) immediately.
                if "method" in response or "id" not in response:
                    emit(response)
                    continue
                rid = response["id"]
                with lock:
                    info = pending.pop(rid, None)
                if info is not None:
                    method, op_name = info
                    result = response.get("result", {})
                    if method == "tools/list" and isinstance(result, dict) and isinstance(result.get("tools"), list):
                        if arm == "playwright":
                            keep = PW_READ if live else (PW_READ | PW_ACT)
                            result["tools"] = [t for t in result["tools"] if t["name"] in keep]
                        else:
                            result["tools"] = [t for t in result["tools"] if t["name"] == "browser"]
                    if method == "tools/call" and op_name and isinstance(result, dict) and result.get("content") and not result.get("isError"):
                        with Path(".calls").open("a") as out:
                            print(op_name, file=out)
                emit(response)

        reader = threading.Thread(target=pump_stdout, daemon=True)
        reader.start()
        try:
            for line in sys.stdin.buffer:
                if not line.strip():
                    continue
                message = json.loads(line)
                method = message.get("method")
                if method is None or method in ("notifications/initialized", "notifications/cancelled") or "id" not in message:
                    server.stdin.write(line)
                    server.stdin.flush()
                    continue
                call = method == "tools/call"
                if method not in ("initialize", "ping", "tools/list") and not (
                        call and allowed(message.get("params"), live, arm=arm, task_url=task_url)):
                    emit(dict(jsonrpc="2.0", id=message["id"],
                              error=dict(code=-32602, message="Outside the benchmark tool policy")))
                    continue
                op_name = None
                if call:
                    params = message.get("params") or {}
                    op_name = params.get("name") if arm == "playwright" else params["arguments"]["args"][0]
                with lock:
                    pending[message["id"]] = (method, op_name)
                server.stdin.write(line)
                server.stdin.flush()
        finally:
            try:
                server.stdin.close()
            except Exception:
                pass
            reader.join(timeout=5)
            try:
                server.stdout.close()
            except Exception:
                pass


if __name__ == "__main__":
    main()
