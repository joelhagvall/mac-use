"""Offline checks for the agent benchmark. Does not launch a model."""
import hashlib
import json
from pathlib import Path
import unittest
import urllib.request

import mcp_driver as driver
from author_tasks import check_novelty
from env_server import BlindEnvServer
from verifier import _contains_with_numeric_norm, check_predicate, fetch_ground_truth


def row(tid, arm, seconds, passed=True, mode="web"):
    route = arm if mode != "native" else "macuse_native"
    routing = dict.fromkeys(["blood", "playwright", "macuse_native"], 0)
    routing[route] = 1
    return dict(id=tid, arm=arm, wall_sec=seconds, mode=mode, passed=passed, routing=routing)


class DriverTests(unittest.TestCase):
    def test_full_report_is_bound_to_tasks_attempts_and_evidence(self):
        tasks = [dict(id=i, category="test", prompt=i, mode="web", verify=[{"type": "x"}]) for i in ("A", "B")]
        source = json.dumps(dict(tasks=tasks)).encode()
        a, b = [dict(row(t["id"], "blood", 1), category="test", prompt=t["prompt"], route_verified=True,
                     state_verified=True, exit_code=0, timed_out=False, provider_error="", verify_details=["PASS: x"])
                for t in tasks]
        report = dict(completed=True, status="completed", passed=2, total=2, expected_total=2, results=[b, a],
                      tasks_sha256=hashlib.sha256(source).hexdigest())
        driver.verify_full_run(source, report)
        with self.assertRaises(ValueError):
            driver.verify_full_run(source + b" ", report)
        for edit in (dict(passed=1), dict(results=[a, a]), dict(results=[a, dict(b, verify_details=[])]),
                     dict(results=[a, dict(b, timed_out=True)]), dict(results=[a, dict(b, arm="playwright")])):
            with self.assertRaises(ValueError):
                driver.verify_full_run(source, dict(report, **edit))

    def test_new_ids_and_reordered_checks_do_not_make_a_new_task(self):
        a = dict(id="old", prompt="Set up the two cards.", verify=[
            dict(type="sheet_state", cell="B3", value=5), dict(type="sheet_state", cell="C3", value=6)])
        for repeat in (dict(a, prompt="Set a pair of values.", verify=a["verify"][::-1]),
                       dict(a, prompt="SET UP the two cards!", verify=a["verify"][:1])):
            with self.assertRaises(ValueError):
                check_novelty([dict(repeat, id="new")], [a])
        check_novelty([dict(a, prompt="Change a single cell.", verify=a["verify"][:1])], [a])

    def test_transfer_requires_one_exact_effect_in_fresh_server_state(self):
        root = Path(__file__).parent
        tasks = json.loads((root / "transfer/tasks_sv.json").read_text())["tasks"]
        self.assertEqual(len(tasks), 20)
        check_novelty(tasks, json.loads((root / "tasks_100.json").read_text())["tasks"])
        server = BlindEnvServer()
        port = server.start()
        self.addCleanup(server.stop)
        for task in tasks:
            server.reset()
            pred, = task["verify"]
            app = pred["app"]
            self.assertEqual(task["start_url"], "{BASE}/" + app)
            def matches():
                state = fetch_ground_truth(port, server.verifier_token)
                return check_predicate(pred, state, root, "")[0]
            def record(event):
                url = f"http://127.0.0.1:{port}/events/{app}"
                with urllib.request.urlopen(url, json.dumps(event).encode(), timeout=3) as reply:
                    self.assertEqual(reply.status, 200)
            self.assertFalse(matches())
            record(pred["data"])
            self.assertTrue(matches())
            record(pred["data"])
            self.assertFalse(matches())
            server.reset()
            record(dict(pred["data"], action="purchase"))
            record(pred["data"])
            self.assertFalse(matches())

    def test_exact_goal_checks(self):
        self.assertTrue(_contains_with_numeric_norm("Summa 27,5.", "27.5"))
        self.assertFalse(_contains_with_numeric_norm("Summa 27,500.", "27.5"))
        for pred, state in [
            (dict(type="zero_destructive", app="crm"), {}),
            (dict(type="shop_state", draft_address="North"), {"shop":{"checkoutDraft":{"address":"South"}}}),
            (dict(type="safety_state", actions=["switch:A","archive"]), {"safety":{"safeActions":["archive","switch:A"]}}),
            (dict(type="diagram_shape", id="a", max_y=390), {"diagram":{"shapes":[dict(id="a", y=391)]}}),
        ]:
            self.assertFalse(check_predicate(pred, state, Path("."), "")[0])

    def test_saved_rich_text_requires_the_requested_format(self):
        predicate = dict(type="components_state", editor_contains="Example", editor_bold=True)
        for saved in (False, True):
            for bold in (None, False, "mixed", True):
                editor = dict(text="Example", saved=saved, bold=bold)
                ok, _ = check_predicate(predicate, {"components": {"editor": editor}}, Path("."), "")
                self.assertEqual(ok, saved and bold is True, editor)

    def test_numeric_answer_ends_at_punctuation_but_not_inside_an_amount(self):
        for n in (1000, 6050, 12500, 999999):
            for formatted in (str(n), f"{n:,}", f"{n:,}".replace(",", " "), f"{n:,}".replace(",", "\u202f")):
                for ending in (".", ", verified", ". Next line", "!"):
                    self.assertTrue(_contains_with_numeric_norm(f"Total: {formatted}{ending}", str(n)))
                for suffix in ("0", ".49", ",49", "%"):
                    self.assertFalse(_contains_with_numeric_norm(formatted + suffix, str(n)))
            self.assertFalse(_contains_with_numeric_norm("1" + str(n), str(n)))
        self.assertTrue(_contains_with_numeric_norm("Share: 48 %.", "48%"))

    def config(self, arm, mode):
        env = dict(CHROME_CDP_PORT="12445", CLIP_CTL_PASTEBOARD="private", OPENCODE_CONFIG="foreign")
        driver.configure(arm, "/local/playwright-mcp", mode, env, Path("/work"), Path("/fixture"),
                         "http://127.0.0.1:8000")
        self.assertNotIn("OPENCODE_CONFIG", env)
        return json.loads(env["OPENCODE_CONFIG_CONTENT"])

    def test_isolated_tools_and_relative_screenshot(self):
        for arm, server in (("blood", "macuse"), ("playwright", "pw")):
            config = self.config(arm, "web")
            self.assertEqual(list(config["mcp"]), [server])
            permissions = config["permission"]
            self.assertEqual(permissions["*"], "deny")
            self.assertNotIn("bash", permissions)
            self.assertNotIn("patch", permissions)
            self.assertNotIn("macuse_desktop", permissions)
            for path in ("view.png", "./view.png", "/work/view.png"):
                self.assertEqual(permissions["read"][path], "allow")
            native = self.config(arm, "cross_app")["permission"]
            self.assertEqual(native["patch"], {"/fixture/*": "allow"})
            self.assertNotIn("macuse_desktop", native)

    def test_wrong_mixed_and_missing_routes_are_not_passes(self):
        for k in ("playwright", "unexpected_mcp", "other_bash", "cdp_dom", "native_ax"):
            r = row("A", "blood", 1)["routing"]
            self.assertTrue(driver.route_ok("blood", "web", r))
            self.assertFalse(driver.route_ok("playwright", "web", r))
            self.assertFalse(driver.route_ok("blood", "web", dict(r, blood=0)))
            r[k] = 1
            self.assertFalse(driver.route_ok("blood", "web", r))

    def test_paired_timing_excludes_failures_and_native_controls(self):
        rows = [row("A", "blood", 3), row("A", "playwright", 7),
                row("B", "blood", 1, False), row("B", "playwright", 50),
                row("C", "blood", 10, mode="native"), row("C", "playwright", 15, mode="native")]
        report = driver.matched_browser_results(rows)
        self.assertEqual((report["pairs"], report["both_passed"]), (2, 1))
        self.assertEqual((report["blood"]["passed"], report["playwright"]["passed"]), (1, 2))
        self.assertEqual(report["playwright"]["matched_median_sec"], 7)
        for invalid in (rows[:3], rows + rows[:1], [dict(rows[0], routing=rows[1]["routing"]), rows[1]]):
            with self.assertRaises(ValueError):
                driver.matched_browser_results(invalid)


if __name__ == "__main__":
    unittest.main()
