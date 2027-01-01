"""Run from the mac-use root after ./build.sh. Only local disposable targets."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import contextlib
import http.server
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "tests"))
import test_all as suite


@contextlib.contextmanager
def process(args, **kwargs):
    with subprocess.Popen(args, **kwargs) as p:
        try:
            yield p
        finally:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    p.kill()
                    p.wait()


def until(predicate, p):
    end = time.monotonic() + 10
    while not predicate():
        if p.poll() is not None:
            raise AssertionError((p.returncode, p.communicate()))
        if time.monotonic() >= end:
            raise TimeoutError("fixture did not reach expected state")
        time.sleep(0.01)


def check(p, code=0, error=None):
    assert p.returncode == code, (p.returncode, p.stdout, p.stderr)
    data = json.loads(p.stdout)
    if error is not None:
        assert data["error"] == error, data
    return data


def chrome():
    # The HTTP gate keeps the renderer inside the click handler. No scheduling
    # assumption about when the other process reads the checkpoint.
    entered, release = threading.Event(), threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path == "/hold":
                entered.set()
                if not release.wait(15):
                    self.send_error(504)
                    return
            body = b'<!doctype html><title>Resume</title><body><script>window.count=0</script></body>'
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, suite._temp_chrome_dir("resume-cdp-") as td:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        env = dict(os.environ, MAC_USE_STATE_DIR=td, SAFARI_CTL_RUNTIME=suite.RUNTIME_JS)
        profile = Path(td) / "profile"
        url = f"http://127.0.0.1:{server.server_port}/"
        try:
            args = [suite._resolve_chrome_bin(), "--remote-debugging-port=0", f"--user-data-dir={profile}",
                    "--headless=new", "--disable-gpu", "--no-first-run", "--no-default-browser-check", "about:blank"]
            with process(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as browser:
                port_file = profile / "DevToolsActivePort"
                until(lambda: port_file.exists() and port_file.stat().st_size > 0, browser)
                port = port_file.read_text().splitlines()[0]
                cli = suite.ChromeCli(port, env)
                timeouts = ("lost", "late", "missing")
                for case in (*timeouts, "crash", "success", "condition", "replace"):
                    entered.clear()
                    release.clear()
                    assert cli.raw("navigate", "active", url, "--wait").returncode == 0
                    steps = json.dumps([{"op": "click", "selector": "#go"}])
                    check(cli.raw("batch", "active", steps, "--checkpoint", case), 3)
                    before = cli("inspect-resume", case)
                    assert before["status"] == "failed" and before["completedSteps"] == 0, before
                    tab = before["tabId"]
                    insert = """(() => {
                        const b = document.createElement('button');
                        b.id='go'; b.innerText='Count';
                        const mode = 'CASE';
                        function hold(){ const r=new XMLHttpRequest(); r.open('GET','/hold',false); r.send(); }
                        b.onclick=()=>{ window.count++; if (mode!=='late' && mode!=='missing') hold(); };
                        if (mode==='late' || mode==='missing') {
                            b.onmousedown=()=>{ hold(); if (mode==='missing') b.disabled=true; };
                        }
                        if (mode==='replace') {
                            document.onmousedown=e=>{
                                if (e.target.id==='go') {
                                    window.count++;
                                    e.target.replaceWith(e.target.cloneNode(true));
                                }
                            };
                        }
                        document.body.appendChild(b); return window.count;
                    })()""".replace("CASE", case)
                    assert cli.raw("eval", tab, insert).stdout.strip() == "0"
                    if case == "replace":
                        first = check(cli.raw("resume", case), 3, "DETACHED")
                        retry = check(cli.raw("resume", case), 3)
                        count = cli.raw("eval", tab, "window.count").stdout.strip()
                        print("Chrome replace", retry["error"], "mousedown effects", count)
                        assert count == "1", ("replayed after mousedown", count)
                        assert first["indeterminate"] and first["clicksDelivered"] == 0, first
                        assert retry["error"] == "CHECKPOINT_INDETERMINATE", retry
                        continue
                    args = [suite.CHROME_CTL_BIN, "--port", port, "resume", case,
                            "--timeout", "1.5" if case in timeouts else "10"]
                    if case == "condition":
                        args += ["--done-when", '{"text":"NOT_READY","timeout":0}']
                    with process(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as owner:
                        until(entered.is_set, owner)
                        assert cli("inspect-resume", case)["status"] == "running"
                        check(cli.raw("resume", case), 3, "CHECKPOINT_LOCKED")
                        if case == "crash":
                            owner.kill()
                        elif case not in timeouts:
                            release.set()
                        out, err = owner.communicate(timeout=6)
                        if case in timeouts:
                            assert owner.returncode == 3 and json.loads(out)["indeterminate"], (out, err)
                        elif case == "crash":
                            assert owner.returncode == -9
                        elif case == "condition":
                            assert owner.returncode == 3 and json.loads(out)["error"] == "DONE_WHEN_FAILED", (out, err)
                        else:
                            assert owner.returncode == 0, (out, err)
                    saved = cli("inspect-resume", case)
                    if case in timeouts or case == "crash":
                        expected = "CHECKPOINT_INDETERMINATE" if case in timeouts else "CHECKPOINT_INTERRUPTED"
                        # Start two new clients together after the original client
                        # loses its reply or exits. Either can encounter the lock.
                        gate = threading.Barrier(2, timeout=5)
                        def retry(_):
                            gate.wait()
                            return check(cli.raw("resume", case), 3)["error"]
                        with ThreadPoolExecutor(max_workers=2) as pool:
                            errors = list(pool.map(retry, range(2)))
                        assert expected in errors and set(errors) <= {expected, "CHECKPOINT_LOCKED"}, errors
                        print("Two concurrent retries", case, *errors)
                        assert saved["nextAction"] == "inspect", saved
                    else:
                        if case == "condition":
                            assert saved["status"] == "done_when_failed" and saved["completedSteps"] == 1, saved
                            assert check(cli.raw("resume", case, "--done-when", '{"text":"Count","timeout":2}'))["ok"]
                        assert check(cli.raw("resume", case))["alreadyCompleted"]
                    release.set()
                    count = cli.raw("eval", tab, "window.count").stdout.strip()
                    assert count == ("0" if case == "missing" else "1"), (case, count)
                    print("Chrome", case, "locked, then", saved["status"], "clicks", count)
        finally:
            release.set()
            server.shutdown()
            worker.join()


def ax():
    suite.ensure_ax_fixture()
    with tempfile.TemporaryDirectory(prefix="resume-ax-") as td:
        journal = Path(td) / "journal.json"
        env = dict(os.environ, MAC_USE_STATE_DIR=td, MAC_AX_CTL_NO_DAEMON="1",
                   MAC_AX_CTL_SOCK_DIR=suite.TEST_AX_SOCK_DIR)
        def run(*args):
            return suite.run([suite.AX_BIN, *args], env=env, timeout=6)[0]
        def hits():
            return int(json.loads(journal.read_text())["events"])
        with process([str(suite.AX_FIXTURE_BIN), str(journal)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as fixture:
            until(Path(str(journal) + ".pid").exists, fixture)
            app = f"pid:{fixture.pid}"
            assert check(run("inspect", app, "--all-panes"))["window"] == "AX Test Fixture"
            assert hits() == 0
            for i, case in enumerate(("crash", "condition", "success"), 1):
                # Produce an actual resumable failure before the click via a missing edit target.
                steps = json.dumps([{"op":"edit", "id":"subject", "replace":"needle", "with":"done"},
                                    {"op":"click", "id":"quote"}])
                p = check(run("batch", app, steps, "--all-panes", "--no-activate", "--checkpoint", case), 3)
                assert p["failedStep"] == 0 and hits() == i-1, p
                assert run("set", app, "needle", "--id", "subject", "--all-panes").returncode == 0
                args = [suite.AX_BIN, "resume", case, "--no-activate"]
                if case != "success":
                    args += ["--done-when", json.dumps({"id":"output", "value":"waiting", "timeout":10 if case=="crash" else 0})]
                with process(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as owner:
                    if case == "crash":
                        until(lambda: hits() == i, owner)
                        assert check(run("inspect-resume", case))["status"] == "running"
                        check(run("resume", case), 3, "CHECKPOINT_LOCKED")
                        owner.kill()
                    out, err = owner.communicate(timeout=6)
                    assert owner.returncode == {"crash":-9,"condition":3,"success":0}[case], (out, err)
                saved = check(run("inspect-resume", case))
                if case == "crash":
                    check(run("resume", case), 3, "CHECKPOINT_INTERRUPTED")
                else:
                    if case == "condition":
                        assert saved["status"] == "done_when_failed" and saved["completedSteps"] == 2, saved
                        assert check(run("resume", case, "--done-when", '{"id":"output","value":"done quote 0","timeout":1}'))["ok"]
                    assert check(run("resume", case))["alreadyCompleted"]
                assert hits() == i, (case, hits(), i)
                print("AX", case, saved["status"], "clicks", hits() - (i-1))


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Run with assertions enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", nargs="?", choices=("chrome", "ax", "both"), default="both")
    target = parser.parse_args().target
    if target in ("both", "chrome"):
        chrome()
    if target in ("both", "ax"):
        ax()
