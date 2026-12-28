#!/usr/bin/env python3
"""Isolated tests for mac-use build.sh, packaging, privacy hygiene, and README/benchmark parity."""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CORE_BINS = [
    "safari-ctl",
    "chrome-ctl",
    "mac-ax-ctl",
    "clip-ctl",
    "mac-files-ctl",
    "mac-notify",
]
CORE_DAEMONS = ["safari-ctld", "mac-ax-ctld"]
CORE_SHARE_FILES = [
    "safari-ctld",
    "mac-ax-ctld",
    "safari-runtime.js",
    "safari_ctl_client.py",
]


def isolated_env(tmp: Path) -> dict[str, str]:
    env = os.environ.copy()
    env["BUILD_DIR"] = str(tmp / "build")
    env["BIN_DIR"] = str(tmp / "bin")
    env["SHARE_DIR"] = str(tmp / "share")
    env["SAFARI_CTL_SOCK_DIR"] = str(tmp / "sock-safari")
    env["MAC_AX_CTL_SOCK_DIR"] = str(tmp / "sock-ax")
    env["SAFARI_CTL_NO_DAEMON"] = "1"
    env["MAC_AX_CTL_NO_DAEMON"] = "1"
    return env


def run_build(tmp: Path) -> subprocess.CompletedProcess[str]:
    env = isolated_env(tmp)
    env["INSTALL"] = "1"
    return subprocess.run(
        ["bash", str(REPO / "build.sh")],
        cwd=REPO,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )


class TestBuildAndSetup(unittest.TestCase):
    def test_isolated_install_builds_all_six_tools(self) -> None:
        with tempfile.TemporaryDirectory(prefix="mac-use-inst-") as td:
            tmp = Path(td)
            res = run_build(tmp)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("Installed mac-use", res.stdout)

            bin_dir = tmp / "bin"
            share_dir = tmp / "share"
            help_env = isolated_env(tmp)

            for name in CORE_BINS:
                p = bin_dir / name
                self.assertTrue(p.is_file() and os.access(p, os.X_OK), f"missing executable {name}")
                h = subprocess.run([str(p), "--help"], env=help_env, capture_output=True, text=True, timeout=10)
                self.assertEqual(h.returncode, 0, f"{name} --help failed (rc={h.returncode}): {h.stderr}")
                combined = (h.stdout + h.stderr).lower()
                self.assertTrue(name in combined or "usage" in combined, f"unexpected --help for {name}: {combined}")

            for name in CORE_SHARE_FILES:
                p = share_dir / name
                self.assertTrue(p.is_file(), f"missing share file {name}")
                if name in CORE_DAEMONS:
                    self.assertTrue(os.access(p, os.X_OK), f"daemon not executable: {name}")

    def test_packaging_docs_and_privacy_hygiene(self) -> None:
        for rel in (
            "VERSION",
            "LICENSE",
            "skills/mac-use/SKILL.md",
            "SECURITY.md",
            "CONTRIBUTING.md",
            ".github/ISSUE_TEMPLATE/bug_report.yml",
            ".github/pull_request_template.md",
            "SETUP.md",
            "README.md",
            "AGENTS.md",
            "Formula/mac-use.rb",
        ):
            self.assertTrue((REPO / rel).is_file(), f"missing {rel}")
        self.assertFalse((REPO / "SKILL.md").exists(), "SKILL.md must live in skills/mac-use/SKILL.md, not repo root")
        ver_str = (REPO / "VERSION").read_text(encoding="utf-8").strip()
        self.assertRegex(ver_str, r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$", f"invalid VERSION: {ver_str!r}")

        self.assertIn("MIT License", (REPO / "LICENSE").read_text(encoding="utf-8"))
        skill = (REPO / "skills" / "mac-use" / "SKILL.md").read_text(encoding="utf-8")
        self.assertIn("name: mac-use", skill)
        for tool in CORE_BINS:
            self.assertRegex(skill, rf"\b{re.escape(tool)}\b")

        security_md = (REPO / "SECURITY.md").read_text(encoding="utf-8")
        self.assertIn("advisories", security_md.lower())
        self.assertIn("not a sandbox", security_md.lower())
        self.assertIn("eval", security_md.lower())

        bug_tpl = subprocess.run(
            ["ruby", "-ryaml", "-e", 'YAML.load_file(".github/ISSUE_TEMPLATE/bug_report.yml")'],
            cwd=REPO,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(bug_tpl.returncode, 0, bug_tpl.stderr)

        formula = (REPO / "Formula" / "mac-use.rb").read_text(encoding="utf-8")
        self.assertIn("class MacUse < Formula", formula)
        self.assertIn('system "bash", "build.sh"', formula)
        ruby_check = subprocess.run(["ruby", "-c", str(REPO / "Formula" / "mac-use.rb")], capture_output=True, text=True, timeout=10)
        self.assertEqual(ruby_check.returncode, 0, ruby_check.stderr)

        setup = (REPO / "SETUP.md").read_text(encoding="utf-8")
        readme = (REPO / "README.md").read_text(encoding="utf-8")
        self.assertIn("[SETUP.md](SETUP.md)", readme)
        self.assertIn("## Security", readme)
        self.assertIn("prompt injection", readme.lower())
        self.assertIn("INSTALL=1 ./build.sh", setup)
        self.assertIn("INSTALL=1 ./build.sh", readme)
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', readme)
        self.assertIn("chrome-ctl open https://example.com --snapshot --compact", readme)
        self.assertNotIn("available from the first stable release", readme)
        self.assertNotIn("available from the first stable release", setup)
        self.assertIn("Settings -> Developer -> Allow JavaScript from Apple Events", setup)
        self.assertIn("mac-ax-ctl doctor", setup)
        import math
        skill_toks = math.ceil((REPO / "skills" / "mac-use" / "SKILL.md").stat().st_size / 4)
        self.assertIn(f"**{skill_toks:,} tokens**", readme)

        m = re.search(r"```markdown\n(## Native macOS automation \(mac-use\).*?)\n```", setup, re.DOTALL)
        self.assertIsNotNone(m, "SETUP.md must contain a fenced markdown rule block for agents")
        rule_block = m.group(1)
        for tool in CORE_BINS:
            self.assertRegex(rule_block, rf"\b{re.escape(tool)}\b")
        for flag in ("--no-activate", "--allow-submit", "--force"):
            self.assertIn(flag, rule_block)

        # Ensure zero personal macOS user paths, private Tailscale hostnames, or legacy repo names leak into tracked files
        leak_patterns = (
            re.compile(r"/Users/(?!you\b)[A-Za-z0-9._-]+/"),
            re.compile(r"\.ts\.net\b"),
            re.compile(r"mac[-_]?" + "osa", re.IGNORECASE),
        )
        for p in REPO.rglob("*"):
            if not p.is_file() or any(part in (".git", "build", "__pycache__") for part in p.parts):
                continue
            try:
                txt = p.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue
            for pat in leak_patterns:
                m_leak = pat.search(txt)
                if m_leak is not None:
                    self.fail(f"personal path/host leak {m_leak.group(0)!r} in {p.relative_to(REPO)}")

    def test_bench_percentile_and_p999_distinct_from_max(self) -> None:
        import sys

        tests_dir = str(REPO / "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        from _bench_common import pct
        from bench_competitors import summarize

        vals = [float(i) for i in range(1, 1001)]
        self.assertEqual(pct(vals, 50), 500.0)
        self.assertEqual(pct(vals, 95), 950.0)
        self.assertEqual(pct(vals, 99), 990.0)
        self.assertEqual(pct(vals, 99.9), 999.0)
        s = summarize(vals, [100] * 1000, 1, 1000, 1000, cold_ms=12.5, drop_first=False)
        self.assertEqual(s["warm_runs"], 1000)
        self.assertEqual(s["cold_ms"], 12.5)
        self.assertEqual(s["p99_ms"], 990.0)
        self.assertEqual(s["p999_ms"], 999.0)
        self.assertEqual(s["max_ms"], 1000.0)
        self.assertLess(s["p999_ms"], s["max_ms"])

    def test_stdio_mcp_client_coalesced_and_partial_lines(self) -> None:
        import sys
        import time

        tests_dir = str(REPO / "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        from bench_competitors import _StdioMCPClient

        fake_srv = (
            "import json, os, sys, time\n"
            "buf = b''\n"
            "def send(obj): os.write(1, (json.dumps(obj) + '\\n').encode())\n"
            "while True:\n"
            "    chunk = os.read(0, 65536)\n"
            "    if not chunk: break\n"
            "    buf += chunk\n"
            "    pending = []\n"
            "    while b'\\n' in buf:\n"
            "        line, buf = buf.split(b'\\n', 1)\n"
            "        if not line.strip(): continue\n"
            "        msg = json.loads(line)\n"
            "        m = msg.get('method')\n"
            "        if m == 'initialize': send({'jsonrpc':'2.0','id':msg['id'],'result':{}})\n"
            "        elif m == 'tools/list': send({'jsonrpc':'2.0','id':msg['id'],'result':{'tools':[]}})\n"
            "        elif m == 'tools/call':\n"
            "            name = msg['params']['name']\n"
            "            if name == 'partial_stall':\n"
            "                os.write(1, b'{\"jsonrpc\":\"2.0\",\"id\":')\n"
            "                time.sleep(5)\n"
            "                sys.exit(0)\n"
            "            else:\n"
            "                pending.append({'jsonrpc':'2.0','id':msg['id'],'result':{'content':[{'type':'text','text':name}]}})\n"
            "    if pending:\n"
            "        os.write(1, b''.join((json.dumps(x) + '\\n').encode() for x in pending))\n"
        )
        client = _StdioMCPClient([sys.executable, "-u", "-c", fake_srv], timeout_s=2.0)
        try:
            outs = client.call_tools_pipelined([("r1", {}), ("r2", {}), ("r3", {}), ("r4", {})], timeout_s=1.0)
            self.assertEqual([t for t, _ in outs], ["r1", "r2", "r3", "r4"])
            self.assertTrue(all(ok for _, ok in outs))

            t0 = time.perf_counter()
            with self.assertRaises(TimeoutError):
                client.call_tool("partial_stall", {}, timeout_s=0.15)
            self.assertLess(time.perf_counter() - t0, 1.0)
        finally:
            client.close()

    def test_readme_matches_committed_benchmark_results(self) -> None:
        readme = (REPO / "README.md").read_text(encoding="utf-8")
        res_dir = REPO / "benchmarks" / "results"
        comp_txt = (res_dir / "competitors_100_ac.json").read_text(encoding="utf-8")
        tail_txt = (res_dir / "tail_1000_ac.json").read_text(encoding="utf-8")
        hold_txt = (res_dir / "holdout_50_ac.json").read_text(encoding="utf-8")
        for label, txt in (("competitors", comp_txt), ("tail", tail_txt), ("holdout", hold_txt)):
            self.assertNotIn("/Users/", txt, label)

        comp = json.loads(comp_txt)
        tail = json.loads(tail_txt)
        hold = json.loads(hold_txt)

        hero = readme.split("## What's included", 1)[0]
        t2_us = int(round(tail["tasks"]["T2_snap_react"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        t5b_us = int(round(tail["tasks"]["T5b_sync_toggle_diff"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        t6_us = int(round(tail["tasks"]["T6_parallel_4tabs"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        self.assertRegex(hero, rf"(?<![\d.,]){t2_us} µs React snapshots\b")
        self.assertRegex(hero, rf"(?<![\d.,]){t5b_us} µs synchronous click-and-diff\b")
        self.assertRegex(hero, rf"Four parallel tab snapshots in {t6_us} µs\b")

        cli_ratio = int(round(
            comp["tasks"]["T6_parallel_4tabs"]["agent_browser"]["p50_ms"]
            / comp["tasks"]["T6_parallel_4tabs"]["chrome_ctl_cli"]["p50_ms"]
        ))
        pipe_t6_ratio = int(round(
            comp["tasks"]["T6_parallel_4tabs"]["agent_browser"]["p50_ms"]
            / comp["tasks"]["T6_parallel_4tabs"]["chrome_ctl_pipe"]["p50_ms"]
        ))
        tok_pct = int(round(
            (1.0 - comp["tasks"]["T5_delta_update"]["chrome_ctl_pipe"]["tokens_est"]
             / comp["tasks"]["T5_delta_update"]["chrome_devtools_mcp"]["tokens_est"]) * 100
        ))
        snap_tok_pct = int(round(
            (1.0 - comp["tasks"]["T2_snap_react"]["chrome_ctl_pipe"]["tokens_est"]
             / comp["tasks"]["T2_snap_react"]["chrome_devtools_mcp"]["tokens_est"]) * 100
        ))
        self.assertRegex(hero, rf"(?<![\d.,]){cli_ratio}x faster than Vercel's `agent-browser` CLI-to-CLI on four-tab snapshots\b")
        self.assertRegex(hero, rf"(?<![\d.,]){pipe_t6_ratio}x in persistent `pipe` mode\b")
        self.assertRegex(hero, rf"(?<![\d.,]){tok_pct}% fewer output tokens than Chrome DevTools MCP on click-and-diff\b")
        self.assertRegex(hero, rf"(?<![\d.,]){snap_tok_pct}% `--interactive` compact snapshot vs full accessibility tree\b")

        def fmt_ms(v: float) -> str:
            return f"{v:.2f}"

        def fmt_tok(v: int) -> str:
            return f"{v:,}"

        def table_cells(line: str) -> list:
            return [c.strip() for c in line.strip().strip("|").split("|")]

        comp_sec = readme.split("## Head-to-head benchmarks", 1)[1].split("## 1,000-repetition", 1)[0]
        comp_tkeys = ["T1_tabs", "T2_snap_react", "T3_snap_wiki_full", "T4_react_form_e2e", "T5_delta_update", "T6_parallel_4tabs"]
        comp_rows = [
            ("chrome_ctl_pipe", "chrome-ctl pipe"),
            ("chrome_ctl_cli", "chrome-ctl` CLI"),
            ("raw_cdp_same_js", "Raw CDP (`same JS`"),
            ("raw_cdp", "Raw CDP (`AXTree`)"),
            ("browser_ai", "`browser-ai`"),
            ("kitsuvo", "Kitsuvo"),
            ("puppeteer", "Puppeteer"),
            ("playwright", "Playwright"),
            ("pinchtab", "PinchTab"),
            ("fgp_browser", "FGP Browser"),
            ("agent_browser", "`agent-browser`"),
            ("chrome_devtools_mcp", "Chrome DevTools MCP"),
        ]
        for rkey, label in comp_rows:
            row_lines = [ln for ln in comp_sec.splitlines() if ln.startswith("|") and label in ln]
            self.assertEqual(len(row_lines), 1, f"expected 1 row for {label}")
            cells = table_cells(row_lines[0])
            self.assertEqual(len(cells), 1 + len(comp_tkeys), label)
            for ci, tk in enumerate(comp_tkeys, start=1):
                eff_tk = "T3c_wiki_viewport" if (rkey == "browser_ai" and tk == "T3_snap_wiki_full") else tk
                if rkey not in comp["tasks"][eff_tk]:
                    self.assertEqual(cells[ci], "-", (label, tk))
                else:
                    m = comp["tasks"][eff_tk][rkey]
                    plain = cells[ci].replace("**", "")
                    self.assertRegex(plain, rf"(?<![\d.,]){re.escape(fmt_ms(m['p50_ms']))} ms\b", (label, tk))
                    self.assertRegex(plain, rf"(?<![\d.,]){re.escape(fmt_tok(m['tokens_est']))} tok\b", (label, tk))

        tail_sec = readme.split("## 1,000-repetition", 1)[1].split("## Additional 3-site holdout", 1)[0]
        tail_col_runners = [
            ("chrome_ctl_pipe",),
            ("raw_cdp_same_js", "raw_cdp"),
            ("browser_ai",),
            ("kitsuvo",),
            ("playwright",),
            ("puppeteer",),
        ]
        for tk, label in (
            ("T0_eval_rtt", "`T0`"), ("T1_tabs", "`T1`"), ("T2_snap_react", "`T2`"),
            ("T3b_wiki_150", "`T3b`"), ("T5b_sync_toggle_diff", "`T5b`"), ("T6_parallel_4tabs", "`T6`"),
        ):
            row_lines = [ln for ln in tail_sec.splitlines() if ln.startswith(f"| {label}")]
            self.assertEqual(len(row_lines), 1, label)
            cells = table_cells(row_lines[0])
            self.assertEqual(len(cells), 1 + len(tail_col_runners), label)
            for ci, cands in enumerate(tail_col_runners, start=1):
                rkey = next((c for c in cands if c in tail["tasks"][tk]), None)
                if rkey is None:
                    self.assertEqual(cells[ci], "-", (tk, cands))
                else:
                    m = tail["tasks"][tk][rkey]
                    plain = cells[ci].replace("**", "")
                    want = " / ".join(fmt_ms(m[pk]) for pk in ("p50_ms", "p95_ms", "p99_ms", "p999_ms"))
                    self.assertEqual(plain, want, (tk, rkey))

        hold_sec = readme.split("## Additional 3-site holdout", 1)[1].split("## Where competitors win", 1)[0]
        hold_hkeys = ["H1_shadow_spa", "H2_hn_live", "H3_pydocs_live"]
        for rkey, label in (
            ("chrome_ctl_pipe", "chrome-ctl pipe"), ("chrome_ctl_cli", "chrome-ctl` CLI"),
            ("raw_cdp_same_js", "Raw CDP (`same JS`)"), ("kitsuvo", "Kitsuvo"),
            ("browser_ai", "`browser-ai`"), ("playwright", "Playwright"),
            ("puppeteer", "Puppeteer"), ("chrome_devtools_mcp", "Chrome DevTools MCP"),
            ("raw_cdp", "Raw CDP (`AXTree`)"), ("agent_browser", "`agent-browser`"),
        ):
            row_lines = [ln for ln in hold_sec.splitlines() if ln.startswith("|") and label in ln]
            self.assertEqual(len(row_lines), 1, f"expected 1 holdout row for {label}")
            cells = table_cells(row_lines[0])
            self.assertEqual(len(cells), 1 + len(hold_hkeys), label)
            for ci, hk in enumerate(hold_hkeys, start=1):
                m = hold["tasks"][hk][rkey]
                plain = cells[ci].replace("**", "")
                want_cell = (
                    f"{fmt_ms(m['p50_ms'])} ms "
                    f"`[{fmt_ms(m['p50_ci95_lo_ms'])},{fmt_ms(m['p50_ci95_hi_ms'])}]` "
                    f"p99 {fmt_ms(m['p99_ms'])} / {fmt_tok(m['tokens_est'])} tok"
                )
                self.assertEqual(plain, want_cell, (label, hk))

        loss_sec = readme.split("## Where competitors win (individual losses)", 1)[1].split("## 10,000-workflow", 1)[0]
        bullets = [ln for ln in loss_sec.splitlines() if ln.startswith("- **")]
        lat_bai = next(b for b in bullets if "Warm latency (`browser-ai`" in b)
        lat_cdp = next(b for b in bullets if "Warm latency (Raw CDP `same JS`" in b)
        tok_bul = next(b for b in bullets if b.startswith("- **Output tokens:**"))
        cold_bul = next(b for b in bullets if b.startswith("- **Cold calls"))

        def p_tup(obj: dict, keys=("p50_ms", "p95_ms", "p99_ms", "p999_ms")) -> str:
            return "/".join(fmt_ms(obj[k]) for k in keys)

        t0_t = tail["tasks"]["T0_eval_rtt"]
        t1_t, t1_c = tail["tasks"]["T1_tabs"], comp["tasks"]["T1_tabs"]
        self.assertIn(f'`T0` `eval("1")` (`{p_tup(t0_t["browser_ai"])}` vs `{p_tup(t0_t["chrome_ctl_pipe"])} ms` at 1,000 runs)', lat_bai)
        self.assertIn(
            f"`T1` list 5 tabs (`{p_tup(t1_t['browser_ai'])}` vs `{p_tup(t1_t['chrome_ctl_pipe'])} ms` at 1,000 runs; "
            f"`{p_tup(t1_c['browser_ai'], ('p50_ms', 'p95_ms', 'p99_ms'))}` vs `{p_tup(t1_c['chrome_ctl_pipe'], ('p50_ms', 'p95_ms', 'p99_ms'))} ms` p50/p95/p99 at 100 runs)",
            lat_bai,
        )

        t6_t, t6_c = tail["tasks"]["T6_parallel_4tabs"], comp["tasks"]["T6_parallel_4tabs"]
        t2_t = tail["tasks"]["T2_snap_react"]
        t3_c = comp["tasks"]["T3_snap_wiki_full"]
        t3b_c = comp["tasks"]["T3b_wiki_budget150"]
        h2_h, h3_h = hold["tasks"]["H2_hn_live"], hold["tasks"]["H3_pydocs_live"]
        self.assertIn(
            f"`T6` 4 parallel tabs (`{p_tup(t6_t['raw_cdp_same_js'])}` vs `{p_tup(t6_t['chrome_ctl_pipe'])} ms` p50/p95/p99/p99.9 at 1,000 runs; "
            f"`{p_tup(t6_c['raw_cdp_same_js'], ('p50_ms', 'p95_ms', 'p99_ms'))}` vs `{p_tup(t6_c['chrome_ctl_pipe'], ('p50_ms', 'p95_ms', 'p99_ms'))} ms` p50/p95/p99 at 100 runs",
            lat_cdp,
        )
        self.assertIn(f"`T2` p95 (`{fmt_ms(t2_t['raw_cdp_same_js']['p95_ms'])}` vs `{fmt_ms(t2_t['chrome_ctl_pipe']['p95_ms'])} ms` at 1,000 runs)", lat_cdp)
        self.assertIn(f"`T3` p99 (`{fmt_ms(t3_c['raw_cdp_same_js']['p99_ms'])}` vs `{fmt_ms(t3_c['chrome_ctl_pipe']['p99_ms'])} ms` at 100 runs)", lat_cdp)
        self.assertIn(f"`T3b` p99 (`{fmt_ms(t3b_c['raw_cdp_same_js']['p99_ms'])}` vs `{fmt_ms(t3b_c['chrome_ctl_pipe']['p99_ms'])} ms` at 100 runs)", lat_cdp)
        self.assertIn(f"`H2` p95 (`{fmt_ms(h2_h['raw_cdp_same_js']['p95_ms'])}` vs `{fmt_ms(h2_h['chrome_ctl_pipe']['p95_ms'])} ms`)", lat_cdp)
        self.assertIn(
            f"`H3` p95/p99 (`{p_tup(h3_h['raw_cdp_same_js'], ('p95_ms', 'p99_ms'))}` vs `{p_tup(h3_h['chrome_ctl_pipe'], ('p95_ms', 'p99_ms'))} ms`)",
            lat_cdp,
        )

        tok_sents = [s.strip() for s in tok_bul.split(". ") if s.strip()]
        t1_sent = next(s for s in tok_sents if "on `T1` list 5 tabs" in s)
        t3_sent = next(s for s in tok_sents if "On `T3` full Wikipedia" in s)
        t6_sent = next(s for s in tok_sents if "On `T6`" in s)
        for shared_r in ("raw_cdp", "puppeteer", "playwright", "kitsuvo"):
            self.assertEqual(t1_c[shared_r]["tokens_est"], t1_t[shared_r]["tokens_est"], shared_r)
        self.assertEqual(t1_c["raw_cdp"]["tokens_est"], t1_c["puppeteer"]["tokens_est"])
        self.assertEqual(t1_c["raw_cdp"]["tokens_est"], t1_c["playwright"]["tokens_est"])
        self.assertIn(f"emits `{fmt_tok(t1_c['chrome_ctl_pipe']['tokens_est'])}` tokens", t1_sent)
        self.assertIn(f"Raw CDP / Puppeteer / Playwright (`{fmt_tok(t1_c['raw_cdp']['tokens_est'])}`)", t1_sent)
        self.assertIn(f"Chrome DevTools MCP (`{fmt_tok(t1_c['chrome_devtools_mcp']['tokens_est'])}`)", t1_sent)
        self.assertIn(f"`agent-browser` (`{fmt_tok(t1_c['agent_browser']['tokens_est'])}`)", t1_sent)
        self.assertIn(
            f"`browser-ai` (`{fmt_tok(t1_c['browser_ai']['tokens_est'])}` at 100 runs / `{fmt_tok(t1_t['browser_ai']['tokens_est'])}` at 1,000 runs)",
            t1_sent,
        )
        self.assertIn(f"Kitsuvo (`{fmt_tok(t1_c['kitsuvo']['tokens_est'])}`)", t1_sent)
        self.assertIn(f"emits `{fmt_tok(t3_c['chrome_ctl_pipe']['tokens_est'])}` interactive tokens", t3_sent)
        self.assertIn(f"PinchTab (`{fmt_tok(t3_c['pinchtab']['tokens_est'])}`)", t3_sent)
        self.assertIn(f"`agent-browser` (`{fmt_tok(t3_c['agent_browser']['tokens_est'])}`)", t3_sent)
        self.assertIn(f"viewport-only `browser-ai` (`{fmt_tok(comp['tasks']['T3c_wiki_viewport']['browser_ai']['tokens_est'])}`)", t3_sent)
        self.assertIn(
            f"Raw CDP `same JS` emits `{fmt_tok(t6_c['raw_cdp_same_js']['tokens_est'])}` vs `{fmt_tok(t6_c['chrome_ctl_pipe']['tokens_est'])}` (100 runs) and `{fmt_tok(t6_t['raw_cdp_same_js']['tokens_est'])}` vs `{fmt_tok(t6_t['chrome_ctl_pipe']['tokens_est'])}` (1,000 runs)",
            t6_sent,
        )

        # Bidirectional exact completeness check for warm latency & output-token wins
        doc_lat = {
            ("comp", "browser_ai", "T1_tabs", "p50_ms"), ("comp", "browser_ai", "T1_tabs", "p95_ms"),
            ("comp", "browser_ai", "T1_tabs", "p99_ms"), ("comp", "browser_ai", "T1_tabs", "p999_ms"),
            ("comp", "raw_cdp_same_js", "T3_snap_wiki_full", "p99_ms"), ("comp", "raw_cdp_same_js", "T3_snap_wiki_full", "p999_ms"),
            ("comp", "raw_cdp_same_js", "T3b_wiki_budget150", "p99_ms"), ("comp", "raw_cdp_same_js", "T3b_wiki_budget150", "p999_ms"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p50_ms"), ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p95_ms"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p99_ms"), ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p999_ms"),
            ("tail", "browser_ai", "T0_eval_rtt", "p50_ms"), ("tail", "browser_ai", "T0_eval_rtt", "p95_ms"),
            ("tail", "browser_ai", "T0_eval_rtt", "p99_ms"), ("tail", "browser_ai", "T0_eval_rtt", "p999_ms"),
            ("tail", "browser_ai", "T1_tabs", "p50_ms"), ("tail", "browser_ai", "T1_tabs", "p95_ms"),
            ("tail", "browser_ai", "T1_tabs", "p99_ms"), ("tail", "browser_ai", "T1_tabs", "p999_ms"),
            ("tail", "raw_cdp_same_js", "T2_snap_react", "p95_ms"),
            ("tail", "raw_cdp_same_js", "T6_parallel_4tabs", "p50_ms"), ("tail", "raw_cdp_same_js", "T6_parallel_4tabs", "p95_ms"),
            ("tail", "raw_cdp_same_js", "T6_parallel_4tabs", "p99_ms"), ("tail", "raw_cdp_same_js", "T6_parallel_4tabs", "p999_ms"),
            ("hold", "raw_cdp_same_js", "H2_hn_live", "p95_ms"),
            ("hold", "raw_cdp_same_js", "H3_pydocs_live", "p95_ms"), ("hold", "raw_cdp_same_js", "H3_pydocs_live", "p99_ms"),
            ("hold", "raw_cdp_same_js", "H3_pydocs_live", "p999_ms"),
        }
        doc_tok = {
            ("comp", "raw_cdp", "T1_tabs"), ("comp", "puppeteer", "T1_tabs"), ("comp", "playwright", "T1_tabs"),
            ("comp", "chrome_devtools_mcp", "T1_tabs"), ("comp", "agent_browser", "T1_tabs"),
            ("comp", "browser_ai", "T1_tabs"), ("comp", "kitsuvo", "T1_tabs"),
            ("comp", "pinchtab", "T3_snap_wiki_full"), ("comp", "agent_browser", "T3_snap_wiki_full"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs"),
            ("tail", "raw_cdp", "T1_tabs"), ("tail", "puppeteer", "T1_tabs"), ("tail", "playwright", "T1_tabs"),
            ("tail", "browser_ai", "T1_tabs"), ("tail", "kitsuvo", "T1_tabs"),
            ("tail", "raw_cdp_same_js", "T6_parallel_4tabs"),
        }
        actual_lat = set()
        actual_tok = set()
        for src_name, data in (("comp", comp), ("tail", tail), ("hold", hold)):
            for tk, runners in data["tasks"].items():
                if "chrome_ctl_pipe" not in runners:
                    continue
                ours = runners["chrome_ctl_pipe"]
                for rkey, rv in runners.items():
                    if rkey in ("chrome_ctl_pipe", "chrome_ctl_cli"):
                        continue
                    for mk in ("p50_ms", "p95_ms", "p99_ms", "p999_ms"):
                        if mk in ours and mk in rv and rv[mk] < ours[mk]:
                            actual_lat.add((src_name, rkey, tk, mk))
                    if "tokens_est" in ours and "tokens_est" in rv and rv["tokens_est"] < ours["tokens_est"]:
                        actual_tok.add((src_name, rkey, tk))
        self.assertEqual(actual_lat, doc_lat)
        self.assertEqual(actual_tok, doc_tok)

        kh1, oh1 = hold["tasks"]["H1_shadow_spa"]["kitsuvo"]["cold_ms"], hold["tasks"]["H1_shadow_spa"]["chrome_ctl_pipe"]["cold_ms"]
        kh2, oh2 = hold["tasks"]["H2_hn_live"]["kitsuvo"]["cold_ms"], hold["tasks"]["H2_hn_live"]["chrome_ctl_pipe"]["cold_ms"]
        self.assertLess(kh1, oh1)
        self.assertLess(kh2, oh2)
        self.assertGreater(hold["tasks"]["H3_pydocs_live"]["kitsuvo"]["cold_ms"], hold["tasks"]["H3_pydocs_live"]["chrome_ctl_pipe"]["cold_ms"])
        self.assertIn(f"Kitsuvo (`H1` `{fmt_ms(kh1)}` vs `{fmt_ms(oh1)} ms`, `H2` `{fmt_ms(kh2)}` vs `{fmt_ms(oh2)} ms`)", cold_bul)

    def test_ci_workflows_and_strict_ci_chrome_guard(self) -> None:
        import sys

        ci_yml = (REPO / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        rel_yml = (REPO / ".github" / "workflows" / "release.yml").read_text(encoding="utf-8")

        for label, txt in (("ci.yml", ci_yml), ("release.yml", rel_yml)):
            self.assertIn("runs-on: macos-15", txt, label)
            self.assertIn("permissions:\n  contents: read", txt, label)
            self.assertIn("timeout-minutes:", txt, label)
            uses_refs = [ref for ref in re.findall(r"uses:\s*([^\s#]+)", txt) if not ref.startswith("./")]
            self.assertTrue(uses_refs, label)
            for ref in uses_refs:
                self.assertRegex(ref, r"@[0-9a-f]{40}$", f"{label} has unpinned action: {ref}")

        self.assertIn("workflow_call:", ci_yml)
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", ci_yml)
        self.assertIn("python3 tests/test_all.py --ci", ci_yml)
        self.assertIn("-fsanitize=address,undefined", ci_yml)
        self.assertIn("-fno-sanitize-recover=undefined", ci_yml)
        self.assertNotIn("-framework Security", ci_yml)

        self.assertIn("uses: ./.github/workflows/ci.yml", rel_yml)
        self.assertIn("group: release-formula", rel_yml)
        self.assertIn("--prerelease", rel_yml)
        self.assertIn("brew install --build-from-source local/mac-use/mac-use", rel_yml)
        self.assertIn("brew test local/mac-use/mac-use", rel_yml)
        self.assertIn("git archive --format=tar.gz", rel_yml)
        self.assertIn("FILE_VERSION", rel_yml)
        self.assertNotIn("HOMEBREW_NO_INSTALL_FROM_API", rel_yml)

        # Verify both GitHub Actions workflows parse as valid YAML
        y = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-e",
                'YAML.load_file(".github/workflows/ci.yml"); YAML.load_file(".github/workflows/release.yml")',
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(y.returncode, 0, y.stderr)

        # Verify CI=1 refuses to silently skip headless Chrome CDP tests on the active interpreter (including Apple Python 3.9)
        p = subprocess.run(
            [sys.executable, str(REPO / "tests" / "test_all.py"), "test_chrome_cdp_live"],
            cwd=REPO,
            env={**os.environ, "CI": "1", "CHROME_BIN": "/nonexistent/Google Chrome"},
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertNotEqual(p.returncode, 0, (p.stdout, p.stderr))
        self.assertIn("FAIL", p.stdout)
        self.assertIn("required when CI=1", p.stdout)

        # Verify --ci rejects selecting a non-CI test instead of exiting 0 with 0/0 passed
        p_nonci = subprocess.run(
            [sys.executable, str(REPO / "tests" / "test_all.py"), "--ci", "test_ax_apps"],
            cwd=REPO,
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertNotEqual(p_nonci.returncode, 0, (p_nonci.stdout, p_nonci.stderr))
        self.assertIn("no such test: test_ax_apps", p_nonci.stdout)

        # Verify SafariCtlClient defaults to ~/.local/share/mac-use
        lib_dir = str(REPO / "lib")
        if lib_dir not in sys.path:
            sys.path.insert(0, lib_dir)
        from safari_ctl_client import SafariCtlClient

        orig_use = os.environ.pop("MAC_USE_SHARE_DIR", None)
        try:
            client = SafariCtlClient()
            self.assertTrue(str(client.daemon_bin).endswith("/.local/share/mac-use/safari-ctld"), client.daemon_bin)
        finally:
            if orig_use is not None:
                os.environ["MAC_USE_SHARE_DIR"] = orig_use


if __name__ == "__main__":
    unittest.main()
