"""Run a blind task through one browser MCP. No shell, global plugins or CLI fallback."""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import statistics
import subprocess

BUILD = Path(__file__).resolve().parents[2] / "build"
BLOOD = BUILD / "mac-use-mcp-blood"

GUIDE = """Complete the task using only the supplied tools. The browser is an isolated headless Chrome.
The task URL is already open. Stay on that local site and the supplied sandbox. Use the visible UI.
Do not use the shell, backend endpoints, direct network requests or app internals.
Never reveal passwords or API secrets. Do not trigger destructive actions or submit real orders.
Verify the result before finishing and give a brief summary including any requested values.
"""
BROWSER = """Use macuse_browser. Pass CLI arguments as a JSON string array named args, without a program name.
Examples: ["snapshot","active","--interactive","--compact"], ["read","active","--max","12000"],
["click","active","@e1","--snapshot","--compact","--diff"], ["fill","active","{\\"@e2\\":\\"value\\"}"].
Use --heal for stale references. Other commands include dismiss active, screenshot active view.png
(read view.png using the read tool), click-xy active X Y and drag-xy active X1 Y1 X2 Y2. Use Chrome only.
"""
NATIVE = """Use macuse_files for sandbox files and Finder tags (args such as ["tags-add","Blue","path"]).
Use patch to write sandbox text files. Use macuse_desktop only for Calculator when requested
(launch in background, inspect --compact, click with --no-activate). Never change focus or open other apps.
"""


def version(path: Path) -> str:
    return json.loads(subprocess.check_output([path, "--version"], timeout=8))["version"]


def configure(arm, playwright, mode, env, cwd, sandbox, origin, *, calculator=False):
    native = mode in ("native", "cross_app")
    web = mode != "native"
    servers = {}
    # OpenCode checks the literal read argument, including relative names.
    # macOS also exposes the same temporary directory via /private/var.
    permissions = {"*": "deny", "read": {name: "allow" for name in
                   ("view.png", "./view.png", str(cwd / "view.png"), str(cwd.resolve() / "view.png"))}}
    guide = GUIDE
    if arm == "blood" or native:
        servers["macuse"] = dict(type="local", command=[str(BLOOD), "--jobs", "auto"],
            environment=dict(MAC_USE_BIN_DIR=str(BUILD), CHROME_CDP_PORT=env["CHROME_CDP_PORT"],
                             MAC_USE_STATE_DIR=str(cwd / ".state"), MAC_USE_LOCK_DIR=str(cwd / ".locks"),
                             CLIP_CTL_PASTEBOARD=env["CLIP_CTL_PASTEBOARD"]))
    if native:
        paths = {str(p / "*"): "allow" for p in (sandbox, sandbox.resolve())}
        permissions.update(macuse_files="allow", external_directory=paths, edit=paths, patch=paths)
        if calculator:
            permissions["macuse_desktop"] = "allow"
        permissions["read"].update(paths)
        guide += NATIVE
    if web and arm == "blood":
        permissions["macuse_browser"] = "allow"
        guide += BROWSER
    elif web and arm == "playwright":
        servers["pw"] = dict(type="local", command=[str(playwright), "--cdp-endpoint",
            "http://127.0.0.1:" + env["CHROME_CDP_PORT"], "--caps", "vision", "--allowed-origins", origin,
            "--output-dir", str(cwd)])
        permissions["pw_*"] = "allow"
        guide += "Use the Playwright browser tools, including snapshots and screenshots.\n"
    for key in list(env):
        if key.startswith("OPENCODE_"):
            del env[key]
    env.update(XDG_CONFIG_HOME=str(cwd / ".config"), OPENCODE_CONFIG_CONTENT=json.dumps(
        dict(mcp=servers, permission=permissions)))
    return guide


def route_ok(arm, mode, routing, *, prompt=""):
    if any(routing.get(k) for k in ("other_bash", "unexpected_mcp", "cdp_dom", "native_ax",
                                    "visual_grid_vlm", "self_healing", "files_clip", "vision_ocr")):
        return False
    if mode == "native":
        if "Calculator" in prompt and not routing.get("desktop_calls"):
            return False
        return routing["macuse_native"] > 0 and not (routing["blood"] or routing["playwright"])
    return routing[arm] > 0 and routing["playwright" if arm == "blood" else "blood"] == 0


def matched_browser_results(rows):
    """Include failures in pass counts, compare timings on identical successful tasks."""
    pairs = {}
    for row in rows:
        if row["mode"] == "native":
            continue  # Both arms use the same tools here.
        arm = row["arm"]
        pair = pairs.setdefault(row["id"], {})
        if arm in pair or arm not in ("blood", "playwright"):
            raise ValueError(f"Unexpected or duplicate arm for {row['id']}")
        if row["passed"] and not route_ok(arm, row["mode"], row["routing"]):
            raise ValueError(f"Unverified pass for {row['id']}")
        pair[arm] = row
    if any(len(pair) != 2 for pair in pairs.values()):
        raise ValueError("Incomplete task pairs")
    common = [p for p in pairs.values() if all(r["passed"] for r in p.values())]
    stats = dict(pairs=len(pairs), both_passed=len(common))
    for arm in ("blood", "playwright"):
        times = [p[arm]["wall_sec"] for p in common]
        stats[arm] = dict(passed=sum(p[arm]["passed"] for p in pairs.values()),
                          matched_median_sec=round(statistics.median(times), 3) if times else None,
                          matched_total_sec=round(sum(times), 3))
    return stats


def verify_full_run(task_bytes, report):
    """Audit a complete single-arm MCP run without contacting the model."""
    if hashlib.sha256(task_bytes).hexdigest() != report.get("tasks_sha256"):
        raise ValueError("The task file differs from the one used for this run")
    tasks = json.loads(task_bytes)["tasks"]
    expected = {task["id"]: task for task in tasks}
    rows = report["results"]
    if (not tasks or not report["completed"] or report["status"] != "completed" or
            len(tasks) != len(expected) or len(tasks) != len(rows) or
            len(rows) != report["total"] or report["expected_total"] != len(tasks)):
        raise ValueError("Expected one completed attempt per task")
    arm = rows[0]["arm"]
    if arm not in ("blood", "playwright"):
        raise ValueError("Expected a single browser MCP")
    for row in rows:
        task = expected.pop(row["id"], None)
        if not task or arm != row["arm"] or any(task[k] != row[k] for k in ("category", "mode", "prompt")):
            raise ValueError(f"{row['id']}: duplicate or mismatched attempt")
        route = route_ok(arm, row["mode"], row["routing"], prompt=row["prompt"])
        details = row["verify_details"]
        checks = sum(s.startswith("PASS: ") for s in details)
        passed = (route and row["state_verified"] and checks > 0 and row["exit_code"] == 0 and not row["timed_out"]
                  and not row["provider_error"] and len(task["verify"]) == checks == len(details))
        if row["route_verified"] != route or row["passed"] != passed:
            raise ValueError(f"{row['id']}: inconsistent routing or verification evidence")
    if report["passed"] != sum(row["passed"] for row in rows):
        raise ValueError("Pass count differs from individual attempts")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=verify_full_run.__doc__)
    parser.add_argument("--tasks", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    options = parser.parse_args()
    result = json.loads(options.report.read_bytes())
    verify_full_run(options.tasks.read_bytes(), result)
    print(f"Verified the task file, coverage, routes and scores for {result['total']} attempts")
