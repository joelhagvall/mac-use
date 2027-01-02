"""Offline regression checks for the external task runner."""
import copy
import json
from pathlib import Path
import random
import unittest

import cases
import gate
import live
import run


def request(*args, **options):
    return {"name": "browser", "arguments": {"args": list(args), **options}}


def mini():
    return dict(name="example", suite="miniwob", seed=run.SEED, exit=0, provider=False, timeout=False,
                calls=["snapshot", "click"], completed=2, other=0, result="pass",
                evidence=dict(episode=1, done=True, raw=1, gameTimeout=False, samePage=True))


class Policy(unittest.TestCase):
    def test_live_is_read_only(self):
        for op in gate.ACT | {"eval", "navigate", "open", "close", "batch", "parallel", "wait"}:
            self.assertFalse(gate.allowed(request(op, "active"), True))
        self.assertTrue(gate.allowed(request("snapshot", "active", "--compact"), True))
        self.assertTrue(gate.allowed(request("screenshot", "active", "view.png"), True))
        self.assertTrue(gate.allowed(request("screenshot", "active", "hanoi.png"), False))
        self.assertTrue(gate.allowed(request("screenshot", "active", "view.png", "--selector", "#area"), False))
        self.assertTrue(gate.allowed(request("screenshot", "active", "--selector", "#area", "zoom.png"), False))
        self.assertFalse(gate.allowed(request("screenshot", "active", "../escape.png", "--selector", "#area"), False))
        self.assertFalse(gate.allowed(request("screenshot", "active", "--selector", "#area", "../escape.png"), False))
        self.assertFalse(gate.allowed(request("screenshot", "active", "/tmp/escape.png"), False))
        self.assertFalse(gate.allowed(request("screenshot", "active", "view.png", "../extra"), False))
        self.assertTrue(gate.allowed(request("click", "active", "@e3", "--allow-submit"), False))
        self.assertFalse(gate.allowed(request("click", "active", "@example", "--allow-submit"), False))
        self.assertFalse(gate.allowed(request("click", "active", "@e3", "--allow-submit", "--heal"), False))
        self.assertFalse(gate.allowed(request("click", "active", "#button", "--allow-submit"), False))

    def test_policy_mutations(self):
        rng = random.Random(127)
        for _ in range(500):
            op = rng.choice(sorted(gate.READ))
            bad = rng.choice(("--port", "--wait-until", "--allow-submit", "--click", "--file", "--eval"))
            for msg in (request(op, "active", bad), request(op, "active", stdin="anything"),
                        request(op, "active", backend="safari"), request(op, "another"),
                        request(op, "active", None), request(op+"\0", "active")):
                self.assertFalse(gate.allowed(msg, True))

    def test_screenshot_paths(self):
        for key in ("filePath", "file_path", "path", "unknown"):
            for path in ("view.png", "./view.png", "page-1.png", "../view.png", "bad.txt", None):
                part = dict(tool="read", state=dict(input={key: path}))
                self.assertEqual(run.image_read(part, Path.cwd()),
                                 key != "unknown" and path in ("view.png", "./view.png", "page-1.png"))

    def test_new_primitives_and_playwright_policy(self):
        self.assertTrue(gate.allowed(request("hover", "active", "@e1", "--snapshot", "--diff"), False))
        self.assertTrue(gate.allowed(request("drag", "active", "@e1", "@e2"), False))
        self.assertTrue(gate.allowed(request("click", "active", "@e1", "--hold-ms", "3000"), False))
        self.assertTrue(gate.allowed(request("wait", "active", "--ms", "10500"), False))
        self.assertFalse(gate.allowed(request("wait", "active", "window.secret"), False))
        self.assertFalse(gate.allowed(request("wait", "active", "--ms", "99999"), False))
        self.assertFalse(gate.allowed(request("hover", "active", "@e1"), True))
        # Safe declarative batch allowed locally, blocked on live, dangerous ops blocked
        self.assertTrue(gate.allowed(request("batch", "active", '[{"op":"click","ref":"@e1"},{"op":"click","ref":"@e2"}]', "--snapshot", "--compact"), False))
        self.assertFalse(gate.allowed(request("batch", "active", '[{"op":"click","ref":"@e1"}]'), True))
        self.assertFalse(gate.allowed(request("batch", "active", '[{"op":"eval","js":"1"}]'), False))
        self.assertFalse(gate.allowed(request("batch", "active", '[{"op":"navigate","url":"http://x"}]'), False))
        self.assertFalse(gate.allowed(request("batch", "active", '[{"op":"click","query":"Submit","allowSubmit":true}]'), False))
        self.assertTrue(gate.allowed(request("batch", "active", '[{"op":"click","ref":"@e1","allowSubmit":true}]', "--allow-submit"), False))
        self.assertFalse(gate.allowed(request("batch", "active", '[{"op":"click","ref":"@example","allowSubmit":true}]', "--allow-submit"), False))
        for key, val in (("heal", True), ("fallback", "Submit"), ("selector", "#other"), ("scope", "#other")):
            with self.subTest(disallowed_key=key):
                step = {"op": "click", "ref": "@e1", "allowSubmit": True, key: val}
                self.assertFalse(gate.allowed(request("batch", "active", json.dumps([step]), "--allow-submit"), False))
        self.assertTrue(gate.allowed(request("batch", "active", json.dumps([{"op": "click", "ref": "@e1"}] * 126)), False))
        self.assertFalse(gate.allowed(request("batch", "active", json.dumps([{"op": "click", "ref": "@e1"}] * 257)), False))
        self.assertTrue(gate.allowed(request("batch", "active", '[{"op":"drag","from":"@e1","to":"@e2"},{"op":"hover","ref":"@e3"}]'), False))
        # Playwright policy parity
        self.assertTrue(gate.allowed({"name": "browser_snapshot", "arguments": {}}, True, arm="playwright"))
        self.assertFalse(gate.allowed({"name": "browser_click", "arguments": {}}, True, arm="playwright"))
        self.assertFalse(gate.allowed({"name": "browser_evaluate", "arguments": {}}, False, arm="playwright"))
        self.assertFalse(gate.allowed({"name": "browser_run_code_unsafe", "arguments": {}}, False, arm="playwright"))
        self.assertTrue(gate.allowed({"name": "browser_navigate", "arguments": {"url": "http://127.0.0.1:9/patience"}},
                                     False, arm="playwright", task_url="http://127.0.0.1:9/patience"))
        self.assertFalse(gate.allowed({"name": "browser_navigate", "arguments": {"url": "http://127.0.0.1:9/other"}},
                                      False, arm="playwright", task_url="http://127.0.0.1:9/patience"))


class Verification(unittest.TestCase):
    def test_frozen_sizes(self):
        for group, n in [(cases.MINI, 32), (cases.GAMES, 24), (live.TASKS, 24)]:
            self.assertEqual(len(group), n)
            self.assertEqual(len(set(group)), n)
        self.assertEqual(len({url for url, _ in live.TASKS.values()}), 24)

    def test_route_and_reward(self):
        self.assertEqual(run.score(mini()), "pass")
        for key, value in [("raw", .99), ("done", False), ("episode", 2), ("gameTimeout", True), ("samePage", False)]:
            row = mini()
            row["evidence"][key] = value
            self.assertNotEqual(run.score(row), "pass")
        for key, value in [("calls", []), ("calls", ["eval"]), ("exit", 1), ("provider", True),
                           ("other", 1), ("completed", 0), ("completed", 1), ("timeout", True)]:
            self.assertNotEqual(run.score({**mini(), key: value}), "pass")

    def test_answer_alone_never_wins(self):
        for match in (False, True):
            for visible in (False, True):
                row = dict(mini(), suite="webgames", evidence=dict(match=match, visible=visible, samePage=True))
                self.assertEqual(run.score(row) == "pass", match and visible)

    def test_live_exact_pair(self):
        row = dict(mini(), suite="live", calls=["read"], completed=1)
        for answer in (["Färg", "1.2"], ["1.2", "Färg"], ["Färg"], [], ["Färg", 1.2], ["", ""], {}):
            row["evidence"] = dict(live.verify(["Färg", "1.2"], json.dumps(answer)), samePage=True)
            self.assertEqual(run.score(row) == "pass", answer == ["Färg", "1.2"])
        self.assertIsNone(live.verify(["a", "b"], "plain")["actual"])
        row["calls"] = ["click"]
        row["evidence"] = dict(live.verify(["a", "b"], '["a","b"]'), samePage=True)
        self.assertEqual(run.score(row), "route")

    def test_public_references(self):
        for name, groups, expected in (
                ("hn-news", [["1", "2", "3", "4", "5"]], ["2", "5"]),
                ("wiki-Stockholm", [["A", "B", "C"]], ["A", "B"]),
                ("iana", [["A", "B", "C"]], ["B", "C"]),
                ("riksbank", [["Ränta"], ["1 %"]], ["Ränta", "1 %"])):
            self.assertEqual(live.prepare(*live.TASKS[name], lambda js: groups)[1], expected)
        with self.assertRaises(ValueError):
            live.prepare(*live.TASKS["pypi-requests"], lambda js: [["other 1.0"]])
        with self.assertRaises(ValueError):
            live.prepare(*live.TASKS["wiki-Svalbard"], lambda js: [[]])

    def test_audit_and_repair(self):
        report = dict(suite="miniwob", revision=cases.REVISIONS["miniwob"], limit=run.SECONDS,
                      model=run.MODEL, rows=[mini()])
        self.assertEqual(run.verify(report, ["example"]), 1)
        for changes in (dict(rows=[]), dict(rows=[mini(), mini()]), dict(invalidated=[mini()]),
                        dict(rows=[dict(mini(), seed=0)]), dict(rows=[dict(mini(), result="reward")])):
            with self.assertRaises(ValueError):
                run.verify(dict(report, **changes), ["example"])
        repaired = copy.deepcopy(report)
        repaired["invalidated"] = [dict(mini(), result="infra", infra="executor/KeyError")]
        repaired["rows"][0]["seed"] += 1
        self.assertEqual(run.verify(repaired, ["example"]), 1)

    def test_native_clock_and_matched_seed(self):
        row = dict(mini(), seed=run.SEED+1, episodeMs=10000)
        report = dict(suite="miniwob", revision=cases.REVISIONS["miniwob"], limit=run.SECONDS,
                      model=run.MODEL, rows=[row], nativeTimers=True, matchedSeeds={"example": row["seed"]})
        self.assertEqual(run.verify(report, ["example"]), 1)
        for change in (dict(episodeMs=90000), dict(seed=run.SEED)):
            with self.assertRaises(ValueError):
                run.verify(dict(report, rows=[dict(row, **change)]), ["example"])


if __name__ == "__main__":
    unittest.main()
