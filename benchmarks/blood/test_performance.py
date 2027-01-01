"""Offline gate tests. No benchmark host, Chrome or external storage required."""
import json
from pathlib import Path
import random
import tempfile
import unittest
from unittest.mock import patch

from performance import METRICS, MIN_HISTORY, WINDOW, powered, regressions, run_gate


def row(scale=1):
    return {k: (2.0 if k.endswith("p95") else 1.0) * scale for k in METRICS}


class Gate(unittest.TestCase):
    def test_ac_power_required_at_both_ends(self):
        for states in ([False], [True, False]):
            with patch("performance.on_ac", side_effect=states), self.assertRaisesRegex(RuntimeError, "AC power"):
                powered(row)

    def test_bad_samples_never_relax_the_gate(self):
        normal = row()
        history = [normal] * MIN_HISTORY
        self.assertEqual(len(normal), 20)
        for key in sorted(normal):
            with self.subTest(key=key):
                slow = dict(normal)
                slow[key] *= 1.6
                self.assertEqual(len(regressions(history, slow)), 1)
        for bad in (None, {}, dict(normal, extra=1), row(0), row(-1), row(float("nan")), row(float("inf"))):
            with self.assertRaises(ValueError):
                regressions(history, bad)
            with self.assertRaises(ValueError):
                regressions([*history, bad], normal)
        for bad in ([], history[:-1], [normal] * (WINDOW + 1)):
            with self.assertRaises(ValueError):
                regressions(bad, normal)
        inverted = dict(normal)
        inverted["tabs/8/p95"] = 0.1
        with self.assertRaises(ValueError):
            regressions(history, inverted)

    def test_noise_and_outlier_do_not_hide_slowdown(self):
        rng = random.Random(217)
        for _ in range(100):
            history = [row(rng.uniform(0.95, 1.05)) for _ in range(MIN_HISTORY - 1)] + [row(100)]
            rng.shuffle(history)
            self.assertFalse(regressions(history, row(1.1)))
            self.assertEqual(len(regressions(history, row(2))), len(METRICS))

    def test_failed_or_mismatched_run_cannot_poison_history(self):
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "latency.json"
            def sample():
                return {"latency_ms": row()}
            run_gate(path, {"machine": "A"}, sample)
            original = path.read_bytes()
            self.assertEqual(len(json.loads(original)["history"]), MIN_HISTORY + 1)
            with self.assertRaisesRegex(RuntimeError, "Latency regression"):
                run_gate(path, {"machine": "A"}, lambda: {"latency_ms": row(2)})
            with self.assertRaisesRegex(ValueError, "Different machine"):
                run_gate(path, {"machine": "B"}, sample)
            self.assertEqual(path.read_bytes(), original)
            path.write_text("{")
            with self.assertRaises(ValueError):
                run_gate(path, {"machine": "A"}, sample)
            self.assertEqual(path.read_text(), "{")


if __name__ == "__main__":
    unittest.main()
