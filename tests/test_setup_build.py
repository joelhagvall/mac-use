#!/usr/bin/env python3
"""Isolated tests for mac-use build.sh, packaging, privacy hygiene, and README/benchmark parity."""

from __future__ import annotations

import json
import os
import re
import shutil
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
    "mac-apps-ctl",
    "mac-notify",
    "mac-use-mcp",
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
    env["WITH_BLOOD"] = "0"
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
    def test_blood_selection_fails_before_install_on_wrong_version(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            env = isolated_env(Path(td))
            sentinel = Path(env["BIN_DIR"]) / "mac-use-mcp-blood"
            sentinel.parent.mkdir()
            sentinel.write_text("unchanged")
            for mode in ("auto", "1", "invalid"):
                result = subprocess.run(["bash", str(REPO / "build.sh")],
                                        env=dict(env, INSTALL="1", WITH_BLOOD=mode, BLOOD_BIN="/usr/bin/true"),
                                        capture_output=True, text=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("WITH_BLOOD", result.stderr)
                self.assertEqual(sentinel.read_text(), "unchanged")
                self.assertFalse(Path(env["BUILD_DIR"]).exists())

    def test_versioned_blood_install_from_separate_build_directory(self) -> None:
        local = Path.home() / ".local/share/mac-use/toolchains/blood-0.0.28/blood"
        if not (os.environ.get("BLOOD_BIN") or local.is_file() or shutil.which("blood")):
            self.skipTest("Blood toolchain unavailable")
        with tempfile.TemporaryDirectory(prefix="blood build ") as td:
            env = isolated_env(Path(td))
            version = "1.2.3-local"
            env.update(WITH_BLOOD="1", INSTALL="1", MAC_USE_VERSION=version)
            result = subprocess.run(["bash", str(REPO / "build.sh")], env=env,
                                    capture_output=True, text=True, timeout=180)
            self.assertEqual(result.returncode, 0, result.stderr)
            for name in ("mac-use-mcp-blood", "mac-use-mcp", "chrome-ctl"):
                binary = Path(env["BIN_DIR"]) / name
                info = json.loads(subprocess.check_output([str(binary), "--version"], env=env, timeout=10))
                self.assertEqual(info["version"], version)
            self.assertFalse(list(Path(env["BIN_DIR"]).glob(".*.tmp.*")))

    def test_isolated_install_builds_all_six_tools(self) -> None:
        with tempfile.TemporaryDirectory(prefix="mac-use-inst-") as td:
            tmp = Path(td)
            res = run_build(tmp)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("Installed mac-use", res.stdout)

            bin_dir = tmp / "bin"
            share_dir = tmp / "share"
            self.assertFalse((bin_dir / "mac-use-mcp-blood").exists())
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

            # Verify chrome-ctl readFd accepts exact MAX_MESSAGE_BYTES and rejects MAX_MESSAGE_BYTES + 1 without leaking.
            lim_bin = tmp / "bin" / "chrome-ctl-lim"
            c_res = subprocess.run(
                [
                    "clang", "-O1", "-Wall", "-Wextra", "-Werror",
                    f'-DDEFAULT_SHARE_DIR="{REPO / "src"}"',
                    '-DMAC_USE_VERSION="test"',
                    "-DMAX_MESSAGE_BYTES=256",
                    str(REPO / "src" / "chrome-ctl.c"),
                    "-o", str(lim_bin),
                ],
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(c_res.returncode, 0, c_res.stderr)
            exact_payload = "[" + (" " * 254) + "]"
            self.assertEqual(len(exact_payload), 256)
            p_over = subprocess.run(
                [str(lim_bin), "--port", "1", "batch", "active", "-"],
                input=exact_payload + " ",
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertEqual(p_over.returncode, 2, p_over.stderr)
            self.assertIn("Input exceeds maximum size", p_over.stderr)
            p_exact = subprocess.run(
                [str(lim_bin), "--port", "1", "batch", "active", "-"],
                input="{" + (" " * 254) + "}",
                capture_output=True,
                text=True,
                timeout=10,
            )
            self.assertNotIn("Input exceeds maximum size", p_exact.stderr)
            self.assertIn("batch payload must be a JSON array", p_exact.stderr)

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
            "MCP.md",
            "README.md",
            "BENCHMARKS.md",
            "AGENTS.md",
            "Formula/mac-use.rb",
            "assets/logo-light.svg",
            "assets/logo-dark.svg",
            "assets/icon.svg",
        ):
            self.assertTrue((REPO / rel).is_file(), f"missing {rel}")
        import xml.etree.ElementTree as ET
        for svg_rel in ("assets/logo-light.svg", "assets/logo-dark.svg", "assets/icon.svg"):
            ET.fromstring((REPO / svg_rel).read_text(encoding="utf-8"))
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
        # Native batch clicks have a guard, standalone AX clicks do not.
        for term in ("mac-ax-ctl", "click-ocr", "--app", "--allow-submit", '"allowSubmit": true', "Standalone AX"):
            self.assertIn(term, security_md)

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
        self.assertIn("SUBMIT_GUARD_UNVERIFIED", setup)
        readme = (REPO / "README.md").read_text(encoding="utf-8")
        for doc in (readme, setup, skill):
            self.assertIn("mac-use-mcp-blood --jobs auto", doc)
            self.assertIn("MCP.md)", doc)
        package = (REPO / "prototypes/blood-mcp/package.blood").read_text(encoding="utf-8")
        compiler = re.search(r'toolchain: "([^"]+)"', package).group(1)
        self.assertIn(f"Blood {compiler}", setup)
        self.assertIn(f"toolchains/blood-{compiler}/blood", setup)
        self.assertIn("[SETUP.md](SETUP.md)", readme)
        self.assertIn("[BENCHMARKS.md](BENCHMARKS.md)", readme)
        self.assertIn("## Security", readme)
        self.assertIn("prompt injection", readme.lower())
        self.assertIn("INSTALL=1 ./build.sh", setup)
        self.assertIn("INSTALL=1 ./build.sh", readme)
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', readme)
        self.assertIn("chrome-ctl --port 9223 open https://example.com --wait --snapshot --interactive --compact", readme)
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
        for flag in ("--no-activate", "--allow-submit", "--force", "mac-use-mcp-blood --jobs auto",
                     "parallel", "workflow", "idempotencyKey"):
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

    def test_local_markdown_links(self) -> None:
        # Include new guides before they are tracked, but skip generated build trees.
        docs = {p.resolve(): p.read_text(encoding="utf-8") for p in REPO.rglob("*.md")
                if not {".git", "build", ".tmp"}.intersection(p.relative_to(REPO).parts)}
        for doc, body in docs.items():
            prose = re.sub(r"^```.*?^```$", "", body, flags=re.M | re.S)
            for link in re.findall(r"\]\(([^()\s]+)\)", prose):
                if "://" in link or link.startswith("mailto:"):
                    continue
                with self.subTest(doc=doc.relative_to(REPO), link=link):
                    path, _, anchor = link.partition("#")
                    target = (doc.parent / path).resolve() if path else doc
                    self.assertTrue(target.is_relative_to(REPO) and target.exists(), link)
                    if anchor and target.suffix == ".md":
                        headings = re.findall(r"^#{1,6} (.+)$", docs[target], re.M)
                        self.assertIn(anchor, [re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings])

    def test_bench_percentile_and_p999_distinct_from_max(self) -> None:
        import sys

        tests_dir = str(REPO / "tests")
        if tests_dir not in sys.path:
            sys.path.insert(0, tests_dir)
        from _bench_common import pct, portable_bench_path
        from bench_competitors import summarize

        self.assertEqual(portable_bench_path(REPO / "build" / "chrome-ctl"), "build/chrome-ctl")
        fake_env = Path("/tmp/bench-env-test")
        self.assertEqual(portable_bench_path(fake_env / "bin" / "tool", fake_env), "$BENCH_ENV_DIR/bin/tool")
        self.assertEqual(portable_bench_path("/Users/you/custom/Google Chrome", fake_env), "Google Chrome")
        self.assertEqual(
            portable_bench_path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", fake_env),
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        )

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

    def test_blood_benchmark_tables_match_recorded_run(self) -> None:
        path = "benchmarks/results/blood_mcp_0.1.23_ac.json"
        report = json.loads((REPO / path).read_text(encoding="utf-8"))
        section = (REPO / "BENCHMARKS.md").read_text(encoding="utf-8").split("## Blood MCP\n", 1)[1].split("\n## ", 1)[0]
        self.assertIn(f"]({path})", section)
        self.assertIn(f"{report['profile']['n']} timed requests", section)
        rows = [line for line in section.splitlines() if line.startswith(("| Resolve ", "| Workflow,", "| Parallel,"))]
        times, sizes = report["latency_ms"], report["response_sizes"]
        expected = []
        for name, case in (("Resolve four tab IDs", "tabs"), ("Workflow, four reads", "workflow4"),
                           ("Parallel, 16 reads", "parallel16")):
            for suffix in (("",) if case == "tabs" else ("", "-compact")):
                label = name + (", compact" if suffix else "")
                values = [times[f"{case}/{mode}{suffix}/{stat}"] for mode in ("8", "auto") for stat in ("median", "p95")]
                expected.append(f"| {label} | " + " | ".join(f"{n:.3f} ms" for n in values) + " |")
        for name, case in (("Workflow, four reads", "workflow4"), ("Parallel, 16 reads", "parallel16")):
            counts = [sizes[case][unit][mode] for unit in ("bytes", "tokens") for mode in ("full", "compact")]
            expected.append(f"| {name} | " + " | ".join(f"{n:,}" for n in counts) + " |")
        self.assertEqual(rows, expected)

    def test_readme_matches_committed_benchmark_results(self) -> None:
        readme = (REPO / "README.md").read_text(encoding="utf-8")
        bench_doc = (REPO / "BENCHMARKS.md").read_text(encoding="utf-8")
        res_dir = REPO / "benchmarks" / "results"
        comp_txt = (res_dir / "competitors_100_ac.json").read_text(encoding="utf-8")
        tail_txt = (res_dir / "tail_1000_ac.json").read_text(encoding="utf-8")
        hold_txt = (res_dir / "holdout_50_ac.json").read_text(encoding="utf-8")
        for label, txt in (("competitors", comp_txt), ("tail", tail_txt), ("holdout", hold_txt)):
            self.assertNotIn("/Users/", txt, label)

        comp = json.loads(comp_txt)
        tail = json.loads(tail_txt)
        hold = json.loads(hold_txt)

        browser = readme.split("## Browser microbenchmarks", 1)[1].split("## Development", 1)[0]
        t2_us = int(round(tail["tasks"]["T2_snap_react"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        t5b_us = int(round(tail["tasks"]["T5b_sync_toggle_diff"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        t6_us = int(round(tail["tasks"]["T6_parallel_4tabs"]["chrome_ctl_pipe"]["p50_ms"] * 1000))
        self.assertRegex(browser, rf"(?<![\d.,]){t2_us} µs React snapshots\b")
        self.assertRegex(browser, rf"(?<![\d.,]){t5b_us} µs synchronous click-and-diff\b")
        self.assertRegex(browser, rf"four parallel tab snapshots in {t6_us} µs\b")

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
        help_tok = comp["startup_and_schema"]["chrome_ctl_cli"]["help_tokens_est"]
        mcp_schema_tok = comp["startup_and_schema"]["chrome_devtools_mcp"]["schema_tokens_est"]
        self.assertRegex(browser, rf"(?<![\d.,]){cli_ratio}x faster than Vercel's `agent-browser` CLI-to-CLI on four-tab snapshots\b")
        self.assertRegex(browser, rf"(?<![\d.,]){pipe_t6_ratio}x in persistent `pipe` mode\b")
        self.assertRegex(browser, rf"(?<![\d.,]){help_tok:,} tokens for `chrome-ctl --help` \(vs {mcp_schema_tok:,} tokens for Chrome DevTools MCP's tool list\)")
        self.assertRegex(browser, rf"(?<![\d.,]){tok_pct}% fewer output tokens than Chrome DevTools MCP on click-and-diff\b")
        self.assertRegex(
            browser,
            rf"(?<![\d.,]){snap_tok_pct}% fewer on a single React snapshot \(`--interactive` compact snapshot vs full accessibility tree\)",
        )

        def fmt_ms(v: float) -> str:
            return f"{v:.2f}"

        def fmt_tok(v: int) -> str:
            return f"{v:,}"

        def table_cells(line: str) -> list:
            return [c.strip() for c in line.strip().strip("|").split("|")]

        comp_sec = bench_doc.split("## Head-to-head benchmarks", 1)[1].split("## 1,000-repetition", 1)[0]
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

        tail_sec = bench_doc.split("## 1,000-repetition", 1)[1].split("## Additional 3-site holdout", 1)[0]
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

        hold_sec = bench_doc.split("## Additional 3-site holdout", 1)[1].split("## Where competitors win", 1)[0]
        hold_hkeys = ["H1_shadow_spa", "H2_hn_live", "H3_pydocs_live"]
        hold_intro = hold_sec.split("<details>", 1)[0]
        want_hold_seq = ", ".join(
            f"`{fmt_ms(hold['tasks'][hk]['chrome_ctl_pipe']['p50_ms'])} ms`" for hk in hold_hkeys
        )
        self.assertIn(want_hold_seq, hold_intro)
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

        loss_sec = bench_doc.split("## Where competitors win", 1)[1].split("## Autonomous", 1)[0]
        _, lat_bai, lat_cdp, tok_bul, cold_bul = loss_sec.split("\n### ")

        def p_tup(obj: dict, keys=("p50_ms", "p95_ms", "p99_ms", "p999_ms")) -> str:
            return "/".join(fmt_ms(obj[k]) for k in keys)

        t0_t = tail["tasks"]["T0_eval_rtt"]
        t1_t, t1_c = tail["tasks"]["T1_tabs"], comp["tasks"]["T1_tabs"]
        t2_t = tail["tasks"]["T2_snap_react"]
        t3_c = comp["tasks"]["T3_snap_wiki_full"]
        t3b_c, t3b_t = comp["tasks"]["T3b_wiki_budget150"], tail["tasks"]["T3b_wiki_150"]
        t6_t, t6_c = tail["tasks"]["T6_parallel_4tabs"], comp["tasks"]["T6_parallel_4tabs"]
        h1_h, h3_h = hold["tasks"]["H1_shadow_spa"], hold["tasks"]["H3_pydocs_live"]

        self.assertIn(
            f'`T0` `eval("1")` p99/p99.9 (`{p_tup(t0_t["browser_ai"], ("p99_ms", "p999_ms"))}` vs `{p_tup(t0_t["chrome_ctl_pipe"], ("p99_ms", "p999_ms"))} ms` at 1,000 runs',
            lat_bai,
        )
        self.assertIn(
            f"`T1` list 5 tabs (`{p_tup(t1_t['browser_ai'], ('p50_ms', 'p95_ms', 'p99_ms'))}` vs `{p_tup(t1_t['chrome_ctl_pipe'], ('p50_ms', 'p95_ms', 'p99_ms'))} ms` p50/p95/p99 at 1,000 runs, "
            f"`{p_tup(t1_c['browser_ai'], ('p50_ms', 'p95_ms', 'p99_ms'))}` vs `{p_tup(t1_c['chrome_ctl_pipe'], ('p50_ms', 'p95_ms', 'p99_ms'))} ms` p50/p95/p99 at 100 runs)",
            lat_bai,
        )
        self.assertIn(f"`T2` (`{fmt_ms(t2_t['browser_ai']['p999_ms'])}` vs `{fmt_ms(t2_t['chrome_ctl_pipe']['p999_ms'])} ms`)", lat_bai)
        self.assertIn(f"`T6` (`{fmt_ms(t6_t['browser_ai']['p999_ms'])}` vs `{fmt_ms(t6_t['chrome_ctl_pipe']['p999_ms'])} ms`)", lat_bai)

        self.assertIn(
            f"`T6` 4 parallel tabs (`{fmt_ms(t6_t['raw_cdp_same_js']['p50_ms'])}` vs `{fmt_ms(t6_t['chrome_ctl_pipe']['p50_ms'])} ms` p50 at 1,000 runs, "
            f"`{p_tup(t6_c['raw_cdp_same_js'], ('p50_ms', 'p95_ms', 'p99_ms'))}` vs `{p_tup(t6_c['chrome_ctl_pipe'], ('p50_ms', 'p95_ms', 'p99_ms'))} ms` p50/p95/p99 at 100 runs",
            lat_cdp,
        )
        self.assertIn(
            f"`T2` p99/p99.9 (`{p_tup(t2_t['raw_cdp_same_js'], ('p99_ms', 'p999_ms'))}` vs `{p_tup(t2_t['chrome_ctl_pipe'], ('p99_ms', 'p999_ms'))} ms` at 1,000 runs)",
            lat_cdp,
        )
        self.assertIn(
            f"`T3b` p99 (`{fmt_ms(t3b_c['raw_cdp_same_js']['p99_ms'])}` vs `{fmt_ms(t3b_c['chrome_ctl_pipe']['p99_ms'])} ms` at 100 runs, "
            f"`{fmt_ms(t3b_t['raw_cdp_same_js']['p99_ms'])}` vs `{fmt_ms(t3b_t['chrome_ctl_pipe']['p99_ms'])} ms` at 1,000 runs)",
            lat_cdp,
        )
        self.assertIn(
            f"`H1` p95/p99 (`{p_tup(h1_h['raw_cdp_same_js'], ('p95_ms', 'p99_ms'))}` vs `{p_tup(h1_h['chrome_ctl_pipe'], ('p95_ms', 'p99_ms'))} ms`)",
            lat_cdp,
        )
        self.assertIn(
            f"`H3` p95 (`{fmt_ms(h3_h['raw_cdp_same_js']['p95_ms'])}` vs `{fmt_ms(h3_h['chrome_ctl_pipe']['p95_ms'])} ms`)",
            lat_cdp,
        )

        t1_sent, t3_sent, t6_sent = [line for line in tok_bul.splitlines() if line.startswith("- On ")]
        for label, line in zip(("`T1` list 5 tabs", "`T3` full Wikipedia", "`T6`"), (t1_sent, t3_sent, t6_sent)):
            self.assertIn(label, line)
        for shared_r in ("raw_cdp", "puppeteer", "playwright", "kitsuvo"):
            self.assertEqual(t1_c[shared_r]["tokens_est"], t1_t[shared_r]["tokens_est"], shared_r)
        self.assertEqual(t1_c["raw_cdp"]["tokens_est"], t1_c["puppeteer"]["tokens_est"])
        self.assertEqual(t1_c["raw_cdp"]["tokens_est"], t1_c["playwright"]["tokens_est"])
        self.assertIn(f"emits `{fmt_tok(t1_c['chrome_ctl_pipe']['tokens_est'])}` tokens", t1_sent)
        self.assertIn(f"Raw CDP / Puppeteer / Playwright (`{fmt_tok(t1_c['raw_cdp']['tokens_est'])}`)", t1_sent)
        self.assertIn(f"Chrome DevTools MCP (`{fmt_tok(t1_c['chrome_devtools_mcp']['tokens_est'])}`)", t1_sent)
        self.assertIn(f"`agent-browser` (`{fmt_tok(t1_c['agent_browser']['tokens_est'])}`)", t1_sent)
        self.assertIn(
            f"`browser-ai` (`{fmt_tok(t1_t['browser_ai']['tokens_est'])}` at 1,000 runs / `{fmt_tok(t1_c['browser_ai']['tokens_est'])}` at 100 runs)",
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
            ("comp", "raw_cdp_same_js", "T3b_wiki_budget150", "p99_ms"), ("comp", "raw_cdp_same_js", "T3b_wiki_budget150", "p999_ms"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p50_ms"), ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p95_ms"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p99_ms"), ("comp", "raw_cdp_same_js", "T6_parallel_4tabs", "p999_ms"),
            ("tail", "browser_ai", "T0_eval_rtt", "p99_ms"), ("tail", "browser_ai", "T0_eval_rtt", "p999_ms"),
            ("tail", "browser_ai", "T1_tabs", "p50_ms"), ("tail", "browser_ai", "T1_tabs", "p95_ms"),
            ("tail", "browser_ai", "T1_tabs", "p99_ms"),
            ("tail", "raw_cdp_same_js", "T2_snap_react", "p99_ms"), ("tail", "raw_cdp_same_js", "T2_snap_react", "p999_ms"),
            ("tail", "browser_ai", "T2_snap_react", "p999_ms"),
            ("tail", "raw_cdp_same_js", "T3b_wiki_150", "p99_ms"),
            ("tail", "raw_cdp_same_js", "T6_parallel_4tabs", "p50_ms"),
            ("tail", "browser_ai", "T6_parallel_4tabs", "p999_ms"),
            ("hold", "raw_cdp_same_js", "H1_shadow_spa", "p95_ms"),
            ("hold", "raw_cdp_same_js", "H1_shadow_spa", "p99_ms"), ("hold", "raw_cdp_same_js", "H1_shadow_spa", "p999_ms"),
            ("hold", "raw_cdp_same_js", "H3_pydocs_live", "p95_ms"),
        }
        doc_tok = {
            ("comp", "raw_cdp", "T1_tabs"), ("comp", "puppeteer", "T1_tabs"), ("comp", "playwright", "T1_tabs"),
            ("comp", "pinchtab", "T3_snap_wiki_full"), ("comp", "agent_browser", "T3_snap_wiki_full"),
            ("comp", "raw_cdp_same_js", "T6_parallel_4tabs"),
            ("tail", "raw_cdp", "T1_tabs"), ("tail", "puppeteer", "T1_tabs"), ("tail", "playwright", "T1_tabs"),
            ("tail", "browser_ai", "T1_tabs"),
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
        kh3, oh3 = hold["tasks"]["H3_pydocs_live"]["kitsuvo"]["cold_ms"], hold["tasks"]["H3_pydocs_live"]["chrome_ctl_pipe"]["cold_ms"]
        self.assertLess(kh1, oh1)
        self.assertLess(kh2, oh2)
        self.assertLess(kh3, oh3)
        self.assertIn(
            f"Kitsuvo (`T1` at 1,000 runs, `H1` `{fmt_ms(kh1)}` vs `{fmt_ms(oh1)} ms`, `H2` `{fmt_ms(kh2)}` vs `{fmt_ms(oh2)} ms`, `H3` `{fmt_ms(kh3)}` vs `{fmt_ms(oh3)} ms`)",
            cold_bul,
        )

        # Autonomous 100-task blind benchmark cost parity (including cache_write)
        luna = json.loads((res_dir / "blind_nl_100_gpt6_luna.json").read_text(encoding="utf-8"))
        haiku = json.loads((res_dir / "blind_nl_20_claude_haiku_55.json").read_text(encoding="utf-8"))
        luna_no_cw = luna["est_api_cost_usd"]
        luna_with_cw = luna_no_cw + luna["tokens"]["cache_write"] * 0.40 * 1.25 / 1_000_000.0
        haiku_no_cw = haiku["est_api_cost_usd"]
        haiku_with_cw = haiku_no_cw + haiku["tokens"]["cache_write"] * 1.00 * 1.25 / 1_000_000.0
        self.assertIn(f"${luna_with_cw:.2f} (${luna_no_cw:.2f} excl. cache write)", bench_doc)
        self.assertIn(f"${haiku_with_cw:.2f} (${haiku_no_cw:.2f} excl. cache write)", bench_doc)

        # Real-world 50-task A/B ablation parity: derive from raw arm files + check comparison & README
        import sys
        ab_dir = str(REPO / "benchmarks" / "realworld_ab_50")
        added_ab = ab_dir not in sys.path
        if added_ab:
            sys.path.insert(0, ab_dir)
        try:
            import run_realworld_ab as ab_run

            for fname in ("realworld_ab_50_mac_use.json", "realworld_ab_50_baseline.json", "realworld_ab_50_comparison.json"):
                raw = (res_dir / fname).read_text(encoding="utf-8")
                self.assertNotIn("/Users/", raw, fname)
            raw_a = json.loads((res_dir / "realworld_ab_50_mac_use.json").read_text(encoding="utf-8"))
            raw_b = json.loads((res_dir / "realworld_ab_50_baseline.json").read_text(encoding="utf-8"))
            ab = json.loads((res_dir / "realworld_ab_50_comparison.json").read_text(encoding="utf-8"))
            recomputed = ab_run.build_comparison(raw_a, raw_b)
            self.assertEqual(ab, recomputed, "realworld_ab_50_comparison.json drifted from raw arm JSONs")
        finally:
            if added_ab and ab_dir in sys.path:
                sys.path.remove(ab_dir)

        ab_sec = bench_doc.split("## Real-world external and native macOS A/B ablation", 1)[1].split("## 10,000-workflow", 1)[0]
        ma, ba, dl = ab["mac_use"], ab["baseline"], ab["deltas"]
        ab_plain = ab_sec.replace("**", "")
        self.assertIn(f"{ma['passed']} / 50 ({ma['pass_rate_pct']:.1f}%)", ab_plain)
        self.assertIn(f"{ba['passed']} / 50 ({ba['pass_rate_pct']:.1f}%)", ab_plain)
        self.assertIn(f"{dl['pass_rate_pp']:+.1f} pp", ab_plain)
        self.assertIn(f"{ma['total_wall_sec']:.1f} s", ab_plain)
        self.assertIn(f"{ba['total_wall_sec']:,.1f} s", ab_plain)
        self.assertIn(f"{dl['wall_speedup_x']:.2f}x faster ({dl['wall_delta_pct']:+.1f}%)", ab_plain)
        self.assertIn(f"{ma['median_task_sec']:.2f} s", ab_plain)
        self.assertIn(f"{ba['median_task_sec']:.2f} s", ab_plain)
        self.assertIn(f"{dl['median_speedup_x']:.2f}x faster ({dl['median_delta_pct']:+.1f}%)", ab_plain)
        self.assertIn(f"{ma['p95_task_sec']:.2f} s", ab_plain)
        self.assertIn(f"{ba['p95_task_sec']:.2f} s", ab_plain)
        self.assertIn(f"{dl['p95_speedup_x']:.2f}x lower ({dl['p95_delta_pct']:+.1f}%)", ab_plain)
        self.assertIn(f"| {ma['total_turns']} | {ba['total_turns']} | {dl['turns_delta_pct']:+.1f}% |", ab_plain)
        self.assertIn(f"{ma['tokens']['output']:,}", ab_plain)
        self.assertIn(f"{ba['tokens']['output']:,}", ab_plain)
        self.assertIn(f"{dl['output_tokens_delta_pct']:+.1f}%", ab_plain)
        self.assertIn(f"{ma['tokens']['cache_read'] / 1e6:.2f}M", ab_plain)
        self.assertIn(f"{ba['tokens']['cache_read'] / 1e6:.2f}M", ab_plain)
        self.assertIn(f"{dl['cache_read_delta_pct']:+.1f}%", ab_plain)
        self.assertIn(f"${ma['total_cost_usd']:.4f}", ab_plain)
        self.assertIn(f"${ba['total_cost_usd']:.4f}", ab_plain)
        self.assertIn(f"{dl['cost_delta_pct']:+.1f}%", ab_plain)
        self.assertIn(f"| {ma['native_ax_tasks_count']} / {ma['focus_steals']} | {ba['native_ax_tasks_count']} / {ba['focus_steals']} |", ab_plain)
        for cat, st in ab["by_category"].items():
            row_lines = [ln for ln in ab_sec.splitlines() if ln.startswith(f"| `{cat}` |")]
            self.assertEqual(len(row_lines), 1, f"missing A/B category row {cat}")
            plain = row_lines[0].replace("**", "")
            self.assertIn(f"{st['mac_use_passed']}/{st['total']} / {st['mac_use_median_sec']:.2f} s / ${st['mac_use_cost_usd']:.4f}", plain)
            self.assertIn(f"{st['baseline_passed']}/{st['total']} / {st['baseline_median_sec']:.2f} s / ${st['baseline_cost_usd']:.4f}", plain)
            self.assertIn(f"{st['speedup_x']:.2f}x", plain)
            self.assertIn(f"{st['cost_delta_pct']:+.1f}% cost", plain)

    def test_mac_agent_bench_head_to_head_parity(self) -> None:
        import statistics

        h2h_path = REPO / "benchmarks" / "mac_agent_bench" / "head_to_head_2026-12-29.json"
        h2h_txt = h2h_path.read_text(encoding="utf-8")
        self.assertNotIn("/Users/", h2h_txt)
        h2h = json.loads(h2h_txt)
        trials = h2h["trials"]
        self.assertEqual(len(trials), 90)
        for tr in trials:
            self.assertNotIn("transcript", tr)
            self.assertNotIn("agent_says", tr)

        def recompute(rs: list[dict]) -> dict:
            walls = [r["wall_s"] for r in rs]
            costs = [r["cost_usd"] for r in rs]
            turns = [r["turns"] for r in rs]
            tcs = [r["tool_calls"] for r in rs]
            return {
                "n": len(rs),
                "passed": sum(1 for r in rs if r["success"]),
                "wall_median_s": round(statistics.median(walls), 2),
                "wall_mean_s": round(statistics.mean(walls), 2),
                "wall_max_s": round(max(walls), 2),
                "cost_total_usd": round(sum(costs), 4),
                "cost_median_usd": round(statistics.median(costs), 4),
                "turns_total": sum(turns),
                "turns_median": round(statistics.median(turns), 1),
                "tool_calls_total": sum(tcs),
                "focus_switches": sum(r["focus_switches"] for r in rs),
                "cursor_moves": sum(r["cursor_moves"] for r in rs),
                "cursor_travel_px": round(sum(r["cursor_travel_px"] for r in rs), 1),
            }

        for scope, pred in (
            ("round1", lambda r: r["round"] == "R1"),
            ("round2", lambda r: r["round"] == "R2"),
            ("overall", lambda r: True),
        ):
            for tool in ("mac-use", "hunch-mcp"):
                self.assertEqual(
                    h2h["summary"][scope][tool],
                    recompute([r for r in trials if pred(r) and r["tool"] == tool]),
                    f"summary mismatch for {scope}/{tool}",
                )

        ov_m = h2h["summary"]["overall"]["mac-use"]
        ov_h = h2h["summary"]["overall"]["hunch-mcp"]
        for doc_rel in ("README.md", "benchmarks/mac_agent_bench/README.md"):
            doc = (REPO / doc_rel).read_text(encoding="utf-8").replace("**", "")
            self.assertIn(f"{ov_m['passed']} / {ov_m['n']} (100.0%)", doc, doc_rel)
            self.assertIn(f"{ov_m['wall_median_s']:.2f} s", doc, doc_rel)
            self.assertIn(f"{ov_m['wall_mean_s']:.2f} s", doc, doc_rel)
            self.assertIn(f"{ov_h['wall_median_s']:.2f} s", doc, doc_rel)
            self.assertIn(f"{ov_h['wall_mean_s']:.2f} s", doc, doc_rel)
            self.assertIn(f"${ov_m['cost_total_usd']:.4f}", doc, doc_rel)
            self.assertIn(f"${ov_m['cost_median_usd']:.4f}", doc, doc_rel)
            self.assertIn(f"${ov_h['cost_total_usd']:.4f}", doc, doc_rel)
            self.assertIn(f"${ov_h['cost_median_usd']:.4f}", doc, doc_rel)
            self.assertIn(f"{ov_h['focus_switches']} / {ov_h['cursor_moves']}", doc, doc_rel)

        # Verify 99-trial 3-way sweep (mac-use 0.1.15 vs Godspeed 2.2.3 vs Faster Mac Use 1.1.0)
        import sys

        bench_dir = REPO / "benchmarks" / "mac_agent_bench"
        h3_path = bench_dir / "head_to_head_fmu_godspeed_2026-12-29.json"
        h3_txt = h3_path.read_text(encoding="utf-8")
        self.assertNotIn("/Users/", h3_txt)
        h3 = json.loads(h3_txt)
        expected_11 = [
            "01-files-sort", "02-notes-list", "04-clipboard-total", "12-file-to-note",
            "13-clipboard-to-reminder", "14-web-heading", "15-move-conflict",
            "16-inventory-note", "17-grocery-edit", "18-reminders-per-file", "19-dedup-clipboard",
        ]
        added = str(bench_dir) not in sys.path
        if added:
            sys.path.insert(0, str(bench_dir))
        try:
            import summarize_results as sr

            # Privacy allowlist: every trial must contain only sanitize_trial's exact schema keys
            allowed_keys = set(sr.sanitize_trial({"task": "01-files-sort"}).keys())
            for tr in h3["trials"]:
                self.assertEqual(set(tr.keys()), allowed_keys)
            rebuilt = sr.build_report(
                h3["trials"],
                expected_runs=3,
                expected_tools=["mac-use", "godspeed", "fmu"],
                expected_tasks=expected_11,
            )
        finally:
            if added and str(bench_dir) in sys.path:
                sys.path.remove(str(bench_dir))

        self.assertTrue(rebuilt["complete"])
        self.assertEqual(rebuilt["missing_trials"], [])
        self.assertEqual(rebuilt["valid_trial_count"], 99)
        self.assertEqual(h3["trial_count"], rebuilt["trial_count"])
        self.assertEqual(h3["task_count"], rebuilt["task_count"])
        self.assertEqual(h3["tools"], rebuilt["tools"])
        self.assertEqual(h3["complete"], rebuilt["complete"])
        self.assertEqual(h3["missing_trials"], rebuilt["missing_trials"])
        self.assertEqual(h3["valid_trial_count"], rebuilt["valid_trial_count"])
        self.assertEqual(h3["summary"], rebuilt["summary"])
        self.assertEqual(h3["by_task"], rebuilt["by_task"])

        # Column-aligned table checks (headers + every data row) in README.md and benchmarks/mac_agent_bench/README.md
        def _cells(line: str) -> list[str]:
            return [c.strip().replace("**", "") for c in line.strip().strip("|").split("|")]

        ov3 = h3["summary"]["overall"]
        comp3 = h3["competitors"]
        ordered_tools = ("mac-use", "godspeed", "fmu")
        display_names = {"mac-use": "mac-use", "godspeed": "godspeed", "fmu": "faster-mac-use"}
        expected_tool_headers = [f"`{display_names[t]} {comp3[t]['version']}`" for t in ordered_tools]
        readme_s2 = (REPO / "README.md").read_text(encoding="utf-8").split("### Three servers, 99 trials", 1)[1].split("## Browser microbenchmarks", 1)[0]
        s2_header = next(ln for ln in readme_s2.splitlines() if ln.startswith("| Metric"))
        self.assertEqual(_cells(s2_header)[1:], expected_tool_headers)
        s2_rows = {
            _cells(ln)[0]: _cells(ln)[1:]
            for ln in readme_s2.splitlines()
            if ln.startswith("| ") and not ln.startswith("| Metric") and not ln.startswith("| ---")
        }
        self.assertEqual(
            s2_rows["Passed"],
            [f"{ov3[t]['passed']} / {ov3[t]['n']} ({100.0 * ov3[t]['passed'] / ov3[t]['n']:.1f}%)" for t in ordered_tools],
        )
        self.assertEqual(
            s2_rows["Median / mean wall time"],
            [f"{ov3[t]['wall_median_s']:.2f} s / {ov3[t]['wall_mean_s']:.2f} s" for t in ordered_tools],
        )
        self.assertEqual(
            s2_rows["Total / median provider-billed cost"],
            [
                f"${ov3[t]['cost_total_usd']:.4f}{'*' if ov3[t]['cost_missing'] else ''} / ${ov3[t]['cost_median_usd']:.4f}"
                for t in ordered_tools
            ],
        )
        self.assertEqual(
            s2_rows["Total turns / tool calls"],
            [f"{ov3[t]['turns_total']} / {ov3[t]['tool_calls_total']}" for t in ordered_tools],
        )
        self.assertEqual(
            s2_rows["Focus switches / cursor moves"],
            [f"{ov3[t]['focus_switches']} / {ov3[t]['cursor_moves']} ({int(ov3[t]['cursor_travel_px'])} px)" for t in ordered_tools],
        )
        for idx_t, t in enumerate(ordered_tools):
            cell = s2_rows["Upfront MCP `tools/list` / runtime deps"][idx_t]
            self.assertIn(f"{comp3[t]['mcp_schema_tokens_est']:,} tok ({comp3[t]['mcp_tools']} tools)", cell)

        mab_s2 = (bench_dir / "README.md").read_text(encoding="utf-8").split("## mac-use 0.1.15,", 1)[1]
        mab_overall = mab_s2.split("### Per-task breakdown", 1)[0]
        ov_header = next(ln for ln in mab_overall.splitlines() if ln.startswith("| Metric"))
        self.assertEqual(_cells(ov_header)[1:], expected_tool_headers)
        ov_rows = {
            _cells(ln)[0]: _cells(ln)[1:]
            for ln in mab_overall.splitlines()
            if ln.startswith("| ") and not ln.startswith("| Metric") and not ln.startswith("| ---")
        }
        self.assertEqual(
            ov_rows["Passed"],
            [f"{ov3[t]['passed']} / {ov3[t]['n']} ({100.0 * ov3[t]['passed'] / ov3[t]['n']:.1f}%)" for t in ordered_tools],
        )
        self.assertEqual(ov_rows["Median wall time (`p50`)"], [f"{ov3[t]['wall_median_s']:.2f} s" for t in ordered_tools])
        self.assertEqual(ov_rows["Mean wall time"], [f"{ov3[t]['wall_mean_s']:.2f} s" for t in ordered_tools])
        self.assertEqual(ov_rows["Max wall time"], [f"{ov3[t]['wall_max_s']:.2f} s" for t in ordered_tools])
        self.assertEqual(
            ov_rows["Total provider-billed cost"],
            [f"${ov3[t]['cost_total_usd']:.4f}{'*' if ov3[t]['cost_missing'] else ''}" for t in ordered_tools],
        )
        self.assertEqual(ov_rows["Median cost per trial"], [f"${ov3[t]['cost_median_usd']:.4f}" for t in ordered_tools])
        self.assertEqual(
            ov_rows["Total agent turns / tool calls"],
            [f"{ov3[t]['turns_total']} / {ov3[t]['tool_calls_total']}" for t in ordered_tools],
        )
        self.assertEqual(
            ov_rows["Focus switches / cursor moves / travel"],
            [f"{ov3[t]['focus_switches']} / {ov3[t]['cursor_moves']} / {int(ov3[t]['cursor_travel_px'])} px" for t in ordered_tools],
        )
        self.assertEqual(ov_rows["Timeouts"], [str(ov3[t]["timeouts"]) for t in ordered_tools])
        self.assertEqual(
            ov_rows["Upfront MCP `tools/list` schema"],
            [f"{comp3[t]['mcp_tools']} tools / {comp3[t]['mcp_schema_tokens_est']:,} tokens" for t in ordered_tools],
        )
        for idx_t, t in enumerate(ordered_tools):
            self.assertIn(comp3[t]["license"], ov_rows["Runtime dependencies / license"][idx_t])

        mab_tasks = mab_s2.split("### Per-task breakdown", 1)[1].split("### Results and limitations", 1)[0]
        tasks_header = next(ln for ln in mab_tasks.splitlines() if ln.startswith("| Task"))
        self.assertEqual(_cells(tasks_header)[2:], expected_tool_headers)
        task_rows = {
            _cells(ln)[0].strip("`"): _cells(ln)[1:]
            for ln in mab_tasks.splitlines()
            if ln.startswith("| `")
        }
        self.assertEqual(sorted(task_rows.keys()), sorted(expected_11))
        for tid in expected_11:
            entry = h3["by_task"][tid]
            expected_cells = [entry["round"]]
            for t in ordered_tools:
                st = entry[t]
                sfx = "*" if st["cost_missing"] else ""
                expected_cells.append(
                    f"{st['passed']}/{st['n']} · {st['wall_median_s']:.1f}s · ${st['cost_total_usd']:.2f}{sfx} · {st['focus_switches']}·{st['cursor_moves']}"
                )
            self.assertEqual(task_rows[tid], expected_cells, f"per-task row mismatch for {tid}")

    def test_mac_agent_bench_runner_and_summarizer(self) -> None:
        import sys

        bench_dir = REPO / "benchmarks" / "mac_agent_bench"
        runner = bench_dir / "run_full_16x5.sh"
        self.assertTrue(runner.is_file() and os.access(runner, os.X_OK))
        self.assertTrue((bench_dir / "SETUP_TEST_ACCOUNT.md").is_file())
        self.assertTrue((bench_dir / "PR_DRAFT.md").is_file())

        # Syntax check + dry-run alternating ABBA verification (for both automated rounds and Task 06)
        syn = subprocess.run(["bash", "-n", str(runner)], capture_output=True, text=True, timeout=10)
        self.assertEqual(syn.returncode, 0, syn.stderr)
        dr = subprocess.run(
            [str(runner), "--tools", "mac-use,hunch-main", "--runs", "2", "--dry-run"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(dr.returncode, 0, dr.stderr)
        self.assertIn("Tasks:     16 (32 trials/tool)", dr.stdout)
        self.assertIn("[Auto round 1/2]", dr.stdout)
        self.assertIn("[Auto round 2/2]", dr.stdout)
        self.assertIn("[Task 06 round 1/2]", dr.stdout)
        self.assertIn("[Task 06 round 2/2]", dr.stdout)
        # Round 1 is forward (mac-use then hunch-main); Round 2 is reversed (hunch-main then mac-use)
        r1_block = dr.stdout.split("[Auto round 2/2]", 1)[0]
        r2_block = dr.stdout.split("[Auto round 2/2]", 1)[1].split("[Task 06 round 1/2]", 1)[0]
        self.assertLess(r1_block.index("--tool mac-use"), r1_block.index("--tool hunch-main"))
        self.assertLess(r2_block.index("--tool hunch-main"), r2_block.index("--tool mac-use"))
        t06_r1 = dr.stdout.split("[Task 06 round 1/2]", 1)[1].split("[Task 06 round 2/2]", 1)[0]
        t06_r2 = dr.stdout.split("[Task 06 round 2/2]", 1)[1].split("[Summary]", 1)[0]
        self.assertLess(t06_r1.index("--tool mac-use"), t06_r1.index("--tool hunch-main"))
        self.assertLess(t06_r2.index("--tool hunch-main"), t06_r2.index("--tool mac-use"))

        dr_skip = subprocess.run(
            [str(runner), "--tools", "mac-use", "--runs", "2", "--skip-reduce-motion", "--dry-run"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(dr_skip.returncode, 0, dr_skip.stderr)
        self.assertIn("Tasks:     15 (30 trials/tool)", dr_skip.stdout)
        self.assertNotIn("[Task 06 round", dr_skip.stdout)

        # Safety guard refuses any account other than 'benchuser' unless --allow-current-user is passed
        cur_user = subprocess.run(["id", "-un"], capture_output=True, text=True, timeout=5).stdout.strip()
        if cur_user != "benchuser":
            ref = subprocess.run([str(runner), "--runs", "1"], capture_output=True, text=True, timeout=10)
            self.assertEqual(ref.returncode, 2)
            self.assertIn("REFUSING TO RUN", ref.stderr)

        # Summarizer handles null cost/turns on timeouts/errors, skips *.stream.jsonl, renumbers multi-invocation trials,
        # separates setup-failed & skipped, reports completeness, and rejects personal path leaks
        added = str(bench_dir) not in sys.path
        if added:
            sys.path.insert(0, str(bench_dir))
        try:
            import summarize_results as sr

            with tempfile.TemporaryDirectory(prefix="mab-sum-") as td:
                tmp = Path(td)
                r1 = tmp / "20261229-000001-mac-use.jsonl"
                r1.write_text(
                    "\n".join([
                        json.dumps({
                            "task": "01-files-sort", "tool": "mac-use", "trial": 1, "success": True,
                            "status": "completed", "wall_s": 10.0, "cost_usd": 0.02, "turns": 4,
                            "tool_calls": 3, "focus_switches": 0, "cursor_moves": 0, "cursor_travel_px": 0.0,
                            "transcript": "/Users" + "/private/secret.jsonl", "agent_says": "private note",
                        }),
                        json.dumps({
                            "task": "03-calendar-event", "tool": "mac-use", "trial": 1, "success": False,
                            "status": "setup-failed", "wall_s": 99.0, "cost_usd": None, "turns": None,
                            "tool_calls": None, "focus_switches": 0, "cursor_moves": 0, "cursor_travel_px": 0.0,
                        }),
                        json.dumps({
                            "task": "05-mail-draft", "tool": "mac-use", "trial": 1, "success": False,
                            "status": "skipped", "wall_s": 0.0, "cost_usd": None, "turns": None,
                            "tool_calls": None, "focus_switches": 0, "cursor_moves": 0, "cursor_travel_px": 0.0,
                        }),
                        json.dumps({
                            "task": "15-move-conflict", "tool": "mac-use", "trial": 1, "success": False,
                            "status": "timeout", "wall_s": 300.0, "cost_usd": None, "turns": None,
                            "tool_calls": None, "focus_switches": 1, "cursor_moves": 2, "cursor_travel_px": 50.0,
                        }),
                    ]) + "\n",
                    encoding="utf-8",
                )
                # Second invocation for task 01 also emits trial=1 -> must renumber to trial=2
                r2 = tmp / "20261229-000002-mac-use.jsonl"
                r2.write_text(
                    json.dumps({
                        "task": "01-files-sort", "tool": "mac-use", "trial": 1, "success": True,
                        "status": "completed", "wall_s": 12.0, "cost_usd": 0.03, "turns": 5,
                        "tool_calls": 4, "focus_switches": 0, "cursor_moves": 0, "cursor_travel_px": 0.0,
                    }) + "\n",
                    encoding="utf-8",
                )
                # Stream file in same directory must be ignored
                (tmp / "20261229-000001-mac-use.01-files-sort.t1.stream.jsonl").write_text('{"bad":true}\n', encoding="utf-8")

                out_json = tmp / "out.json"
                out_md = tmp / "out.md"
                rc = sr.main([
                    str(tmp),
                    "--expected-runs", "2",
                    "--expected-tools", "mac-use,missing-tool",
                    "--expected-tasks", "01-files-sort,03-calendar-event,05-mail-draft,15-move-conflict",
                    "--json-out", str(out_json),
                    "--md-out", str(out_md),
                    "--model", "sonnet",
                ])
                self.assertEqual(rc, 0)
                raw_json = out_json.read_text(encoding="utf-8")
                self.assertNotIn("/Users/", raw_json)
                self.assertNotIn("transcript", raw_json)
                self.assertNotIn("agent_says", raw_json)
                rep = json.loads(raw_json)
                t01_nums = [r["trial"] for r in rep["trials"] if r["task"] == "01-files-sort"]
                self.assertEqual(t01_nums, [1, 2])
                ov = rep["summary"]["overall"]["mac-use"]
                self.assertEqual(ov["n"], 3)  # setup-failed & skipped excluded from valid denominator
                self.assertEqual(ov["setup_failed"], 1)
                self.assertEqual(ov["skipped"], 1)
                self.assertEqual(ov["passed"], 2)
                self.assertEqual(ov["timeouts"], 1)
                self.assertEqual(ov["cost_missing"], 1)
                self.assertEqual(ov["cost_total_usd"], 0.05)
                self.assertEqual(ov["focus_switches"], 1)
                self.assertEqual(ov["cursor_moves"], 2)
                # All-null-cost slice (Round 2 has only a timeout with cost_usd: null) -> cost_median_usd is None and renders N/A
                self.assertIsNone(rep["summary"]["round2"]["mac-use"]["cost_median_usd"])
                self.assertFalse(rep["complete"])
                miss_map = {(m["tool"], m["task"]): m for m in rep["missing_trials"]}
                self.assertIn(("mac-use", "15-move-conflict"), miss_map)
                # setup-failed and skipped must report observed_valid==0, observed_total==1 (never satisfy expected_runs)
                self.assertEqual(miss_map[("mac-use", "03-calendar-event")]["observed_valid"], 0)
                self.assertEqual(miss_map[("mac-use", "03-calendar-event")]["observed_total"], 1)
                self.assertEqual(miss_map[("mac-use", "05-mail-draft")]["observed_valid"], 0)
                self.assertEqual(miss_map[("mac-use", "05-mail-draft")]["observed_total"], 1)
                self.assertIn(("missing-tool", "01-files-sort"), miss_map)  # requested tool with 0 rows is flagged
                md = out_md.read_text(encoding="utf-8")
                self.assertIn("Setup failed", md)
                self.assertIn("Skipped", md)
                self.assertIn("INCOMPLETE", md)
                self.assertIn("cost_usd: null", md)
                self.assertIn("| N/A |", md)
                self.assertIn("`01-files-sort`", md)
                self.assertIn("`15-move-conflict`", md)
                # --strict-complete exits 2 when expected cells are missing
                rc_strict = sr.main([str(tmp), "--expected-runs", "2", "--strict-complete", "--md-out", str(out_md)])
                self.assertEqual(rc_strict, 2)
                with self.assertRaises(ValueError):
                    sr.assert_no_leaks("leaked /Users" + "/alice/Desktop path", "test")

                # E2E stubbed runner test (C8/G3): simulate 2 alternating ABBA rounds with Task 06 turning Reduce Motion ON
                # after every trial and interactive Enter resetting it; verify stdin is never stolen by the loop or run.py.
                e2e = tmp / "e2e"
                stub_bin = e2e / "bin"
                stub_py = e2e / "pylib"
                stub_bench = e2e / "bench"
                stub_out = e2e / "out"
                (stub_bench / "adapters").mkdir(parents=True)
                (stub_bench / "results").mkdir(parents=True)
                stub_bin.mkdir(parents=True)
                stub_py.mkdir(parents=True)
                (stub_py / "Quartz.py").write_text("# stub Quartz for offline runner test\n", encoding="utf-8")
                rm_state = e2e / "rm_state.txt"
                rm_state.write_text("0\n", encoding="utf-8")
                order_log = e2e / "order.log"
                for name in ("claude", "mac-use-mcp", "hunch-stub", "caffeinate"):
                    p_exe = stub_bin / name
                    if name == "caffeinate":
                        p_exe.write_text('#!/bin/sh\nshift\nexec "$@"\n', encoding="utf-8")
                    else:
                        p_exe.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                    p_exe.chmod(0o755)
                # Stub defaults: reads rm_state.txt; after returning "1" once for prompt, next Enter resets it via our stdin-driven wrapper
                def_bin = stub_bin / "defaults"
                def_bin.write_text(
                    "#!/bin/sh\n"
                    f"cat '{rm_state}'\n",
                    encoding="utf-8",
                )
                def_bin.chmod(0o755)
                (stub_bench / "adapters" / "hunch-main.json").write_text(
                    json.dumps({"mcp": {"mcpServers": {"hunch": {"command": str(stub_bin / "hunch-stub"), "args": []}}}, "allowedTools": ["mcp__hunch"]}),
                    encoding="utf-8",
                )
                # Stub run.py: emits 1 JSONL row per requested task, turns Reduce Motion ON on task 06, and asserts stdin is /dev/null
                (stub_bench / "run.py").write_text(
                    "import argparse, json, pathlib, sys, time\n"
                    "ap = argparse.ArgumentParser()\n"
                    "ap.add_argument('--tool'); ap.add_argument('--model'); ap.add_argument('--tasks'); ap.add_argument('--runs', type=int)\n"
                    "a = ap.parse_args()\n"
                    "assert sys.stdin.read() == '', 'run.py must not inherit loop stdin'\n"
                    "TASK_MAP = {'01':'01-files-sort','02':'02-notes-list','03':'03-calendar-event','04':'04-clipboard-total',"
                    "'05':'05-mail-draft','06':'06-settings-reduce-motion','09':'09-windows-halves','11':'11-spotify-play',"
                    "'12':'12-file-to-note','13':'13-clipboard-to-reminder','14':'14-web-heading','15':'15-move-conflict',"
                    "'16':'16-inventory-note','17':'17-grocery-edit','18':'18-reminders-per-file','19':'19-dedup-clipboard'}\n"
                    "tids = [TASK_MAP[x] for x in a.tasks.split(',')]\n"
                    f"with open('{order_log}', 'a') as lf: lf.write(f'{{a.tool}}:{{a.tasks}}\\n')\n"
                    "stamp = f'{time.time_ns()}'\n"
                    "outp = pathlib.Path('results') / f'{stamp}-{a.tool}.jsonl'\n"
                    "rows = [json.dumps({'task': t, 'tool': a.tool, 'trial': 1, 'success': True, 'status': 'completed', "
                    "'wall_s': 1.0, 'cost_usd': 0.01, 'turns': 2, 'tool_calls': 1, 'focus_switches': 0, 'cursor_moves': 0, 'cursor_travel_px': 0.0}) for t in tids]\n"
                    "outp.write_text('\\n'.join(rows) + '\\n')\n"
                    f"if '06' in a.tasks.split(','): pathlib.Path('{rm_state}').write_text('1\\n')\n",
                    encoding="utf-8",
                )
                # Drive interactive Task 06 resets via a pipe: whenever runner prompts "Action required:", flip rm_state to 0 and send Enter
                env_e2e = os.environ.copy()
                env_e2e["PATH"] = f"{stub_bin}:{env_e2e.get('PATH', '')}"
                env_e2e["PYTHONPATH"] = str(stub_py)
                import threading

                prompts = 0
                out_lines = []
                with subprocess.Popen(
                    [
                        str(runner),
                        "--bench-dir", str(stub_bench),
                        "--tools", "mac-use,hunch-main",
                        "--runs", "2",
                        "--python", sys.executable,
                        "--out-dir", str(stub_out),
                        "--allow-current-user",
                    ],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT,
                    text=True,
                    env=env_e2e,
                ) as proc:
                    timed_out = False
                    def _kill_stuck() -> None:
                        nonlocal timed_out
                        timed_out = True
                        try:
                            proc.kill()
                        except OSError:
                            pass
                    watchdog = threading.Timer(60.0, _kill_stuck)
                    watchdog.start()
                    try:
                        assert proc.stdout is not None and proc.stdin is not None
                        for ln in proc.stdout:
                            out_lines.append(ln)
                            if "Action required:" in ln:
                                prompts += 1
                                rm_state.write_text("0\n", encoding="utf-8")
                                proc.stdin.write("\n")
                                proc.stdin.flush()
                        proc.stdin.close()
                        e2e_rc = proc.wait(timeout=30)
                    finally:
                        watchdog.cancel()
                    self.assertFalse(timed_out, f"stubbed E2E runner hung past 60s: {''.join(out_lines)}")
                self.assertEqual(e2e_rc, 0, "".join(out_lines))
                self.assertEqual(prompts, 3, f"expected 3 manual Task 06 resets across 4 trials: {''.join(out_lines)}")
                seq = order_log.read_text(encoding="utf-8").splitlines()
                # 2 tools x 2 auto rounds (ABBA) + 2 tools x 2 Task 06 rounds (ABBA) = 8 invocations
                self.assertEqual(len(seq), 8, seq)
                self.assertEqual([s.split(":")[0] for s in seq[:4]], ["mac-use", "hunch-main", "hunch-main", "mac-use"])
                self.assertEqual([s.split(":")[0] for s in seq[4:]], ["mac-use", "hunch-main", "hunch-main", "mac-use"])
                rep_e2e = json.loads((stub_out / "head_to_head_16x2.json").read_text(encoding="utf-8"))
                self.assertTrue(rep_e2e["complete"])
                self.assertEqual(rep_e2e["trial_count"], 64)
                self.assertEqual(sorted({r["trial"] for r in rep_e2e["trials"] if r["task"] == "06-settings-reduce-motion"}), [1, 2])
                self.assertTrue((stub_out / "scorecard.md").is_file())
        finally:
            if added and str(bench_dir) in sys.path:
                sys.path.remove(str(bench_dir))

    def test_realworld_ab_50_helpers(self) -> None:
        import sys
        ab_dir = str(REPO / "benchmarks" / "realworld_ab_50")
        added = ab_dir not in sys.path
        if added:
            sys.path.insert(0, ab_dir)
        try:
            import run_realworld_ab as ab_run
            import verifier as ab_ver

            for raw, want in (
                ("94,6", "94.6"),
                ("39,98", "39.98"),
                ("0,125", "0.125"),
                ("3,14159", "3.14159"),
                ("1,234.56", "1234.56"),
                ("1.234.567,89", "1234567.89"),
                ("1,650", "1650"),
                ("1 234,56", "1234.56"),
                ("3\u00a0500", "3500"),
            ):
                self.assertEqual(ab_ver._norm_num_str(raw), want, raw)

            # C11 regression: Calculator display must read ONLY result value, never Last Expression operand.
            controls_rw043 = [
                {"role": "AXStaticText", "id": "StandardResultView", "desc": "StandardResultView", "val": ""},
                {"role": "AXStaticText", "id": "", "desc": "StandardInputView;value:49,97", "val": ""},
                {"role": "AXStaticText", "id": "", "desc": "Last Expression", "val": "39,98+9,99"},
                {"role": "AXTextField", "id": "", "desc": "Edit field", "val": "49,97"},
            ]
            self.assertEqual(ab_ver.extract_calculator_result(controls_rw043), "49,97")
            self.assertNotIn("39.98", ab_ver._norm_num_str(ab_ver.extract_calculator_result(controls_rw043)))

            # Swedish/EU NBSP grouping separator in Calculator display (RW033 regression)
            controls_rw033 = [
                {"role": "AXStaticText", "id": "", "desc": "StandardInputView;value:3\u00a0500", "val": ""},
                {"role": "AXStaticText", "id": "", "desc": "Last Expression", "val": "875\u00d74"},
            ]
            self.assertEqual(ab_ver._norm_num_str(ab_ver.extract_calculator_result(controls_rw033)), "3500")
            # Sign-preserving match (G17): negative -3500 must NEVER match positive 3500
            self.assertTrue(ab_ver._num_matches_exact("3\u00a0500", "3500"))
            self.assertFalse(ab_ver._num_matches_exact("\u22123\u00a0500", "3500"))
            self.assertFalse(ab_ver._num_matches_exact("-3500", "3500"))

            # G20: build_comparison must reject mismatched arms/models/task IDs or incomplete runs
            with self.assertRaises(ValueError):
                ab_run.build_comparison({"arm": "mac-use", "completed": False, "model": "m", "results": []}, {"arm": "baseline", "completed": True, "model": "m", "results": []})
            with self.assertRaises(ValueError):
                ab_run.build_comparison({"arm": "mac-use", "completed": True, "model": "m1", "expected_total": 1, "results": [{"id": "RW001"}]}, {"arm": "baseline", "completed": True, "model": "m2", "expected_total": 1, "results": [{"id": "RW001"}]})
            with self.assertRaises(ValueError):
                ab_run.build_comparison({"arm": "mac-use", "completed": True, "model": "m", "expected_total": 1, "results": [{"id": "RW001"}]}, {"arm": "baseline", "completed": True, "model": "m", "expected_total": 1, "results": [{"id": "RW002"}]})

            def clf(cmd: str, arm: str) -> dict:
                d = {k: 0 for k in ("chrome_ctl", "mac_ax_ctl", "mac_files_clip", "playwright_node", "osascript_ax", "other_native", "image_reads", "other_shell", "baseline_arm_violations")}
                ab_run.classify_cmd(cmd, d, arm)
                return d

            c1 = clf("chrome-ctl tabs && mac-ax-ctl apps", "mac-use")
            self.assertEqual((c1["chrome_ctl"], c1["mac_ax_ctl"], c1["baseline_arm_violations"]), (1, 1, 0))
            for bad in (
                '"/tmp/bin/chrome-ctl" tabs',
                "subprocess.run(['mac-ax-ctl','apps'])",
                "execSync('chrome-ctl tabs')",
                "execFileSync('chrome-ctl',['tabs'])",
                "X=$(mac-ax-ctl apps)",
                "timeout 5 chrome-ctl tabs",
            ):
                self.assertGreaterEqual(clf(bad, "baseline")["baseline_arm_violations"], 1, bad)
            self.assertEqual(clf("echo chrome-ctl.c", "baseline")["baseline_arm_violations"], 0)
        finally:
            if added and ab_dir in sys.path:
                sys.path.remove(ab_dir)

    def test_stress_harness_guards_and_pipe_cleanup(self) -> None:
        import sys
        sys.path.insert(0, str(REPO / "tests"))
        try:
            from _bench_common import PipeSession
        finally:
            sys.path.pop(0)
        # A Python ResourceWarning during finalization does not change the exit status.
        pipe = PipeSession("/usr/bin/true", 1)
        pipe.close()
        pipe.close()
        self.assertEqual(pipe.proc.poll(), 0)
        for stream in (pipe.proc.stdin, pipe.proc.stdout, pipe.proc.stderr):
            self.assertTrue(stream.closed, stream)

        # Exercise the runner with a real unclosed file, including its finalizer.
        leak = subprocess.run(
            [sys.executable, "-W", "error::ResourceWarning", "-c",
             "import test_all as suite\n"
             "def leak():\n    f = open('../VERSION')\n    f.read()\n"
             "suite.test('intentional leak', leak)\n"
             "raise SystemExit(suite.failed)"],
            cwd=REPO / "tests", capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(leak.returncode, 1, (leak.stdout, leak.stderr))
        self.assertIn("ResourceWarning", leak.stdout)

        for args, reason in [
            (["tests/test_soak_reliability.py", "--cycles", "0"], "cycles"),
            (["tests/test_soak_reliability.py", "--cycles", "13"], "cycles"),
            (["tests/test_soak_reliability.py", "--duration", "nan"], "duration"),
            (["tests/test_soak_reliability.py", "--checkpoint-interval", "inf"], "checkpoint-interval"),
            (["benchmarks/blood/group_safety.py", "--ci", "--rounds", "-1"], "rounds"),
            (["-O", "benchmarks/blood/group_safety.py", "--ci"], "assertions"),
            (["-O", "benchmarks/blood/replay.py", "chrome"], "assertions"),
            (["-O", "tests/test_soak_reliability.py"], "assertions"),
            (["-O", "tests/test_all.py", "--ci"], "assertions"),
            (["-O", "prototypes/blood-mcp/test_server.py"], "assertions"),
        ]:
            with self.subTest(args=args):
                p = subprocess.run([sys.executable, *args], cwd=REPO, capture_output=True, text=True,
                                   env={**os.environ, "CHROME_BIN": "/nonexistent/chrome"}, timeout=10)
                self.assertNotEqual(p.returncode, 0)
                self.assertIn(reason, p.stderr)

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

        # Inspect actual, unconditional run steps. Comments must not satisfy a gate.
        y = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                'ci = YAML.load_file(".github/workflows/ci.yml"); YAML.load_file(".github/workflows/release.yml"); '
                'puts JSON.generate(ci.fetch("jobs").fetch("check").fetch("steps"))',
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(y.returncode, 0, y.stderr)
        runs = [step["run"] for step in json.loads(y.stdout)
                if "run" in step and "if" not in step and not step.get("continue-on-error")]
        commands = [line.strip() for run in runs for line in run.splitlines() if not line.lstrip().startswith("#")]
        for cmd in (
            "WITH_BLOOD=1 ./build.sh",
            "python3 -W error::ResourceWarning prototypes/blood-mcp/test_server.py",
            "python3 -W error::ResourceWarning benchmarks/blood/replay.py chrome",
            "python3 tests/test_all.py --ci",
            'MAC_USE_MCP_BIN="$PWD/build/mac-use-mcp-blood" python3 tests/test_all.py --ci',
        ):
            self.assertIn(cmd, commands)
        cold_cache = 'echo "BLOOD_PKG_CACHE=$RUNNER_TEMP/blood-packages" >> "$GITHUB_ENV"'
        models = "(cd benchmarks/blood && blood pkg fetch && git diff --exit-code -- package.lock && blood test --frozen)"
        offline = 'echo "BLOOD_OFFLINE=1" >> "$GITHUB_ENV"'
        self.assertLess(commands.index(cold_cache), commands.index("WITH_BLOOD=1 ./build.sh"))
        self.assertLess(commands.index(models), commands.index(offline))
        self.assertLess(commands.index(offline), commands.index("python3 -W error::ResourceWarning -m unittest tests/test_setup_build.py"))
        stress = next(run for run in runs if "group_safety.py" in run)
        self.assertIn("python3 -W error::ResourceWarning benchmarks/blood/test_performance.py", commands)
        self.assertIn("python3 -W error::ResourceWarning benchmarks/blood/performance.py --n 64", commands)
        self.assertRegex(stress, r'(?m)^for jobs in 2 8 16 auto; do\s+python3 -W error::ResourceWarning '
                                 r'benchmarks/blood/group_safety\.py --ci --jobs "\$jobs" --rounds [1-9]\d*\s+done$')
        sanitizer = next(run for run in runs if "-fsanitize=address,undefined" in run)
        self.assertRegex(sanitizer, r"(?m)^\s*test_chrome_pipe_tab_list_connections\b")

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

    def test_perf_runner_only_accepts_opted_in_main(self) -> None:
        # Ruby YAML 1.1 maps unquoted "on" to true.
        data = json.loads(subprocess.check_output(
            ["ruby", "-ryaml", "-rjson", "-e",
             'puts JSON.generate(YAML.load_file(".github/workflows/performance.yml"))'],
            cwd=REPO, text=True, timeout=10,
        ))
        events = data.get("on", data.get("true"))
        self.assertEqual(set(events), {"push", "workflow_dispatch"})
        self.assertEqual(events["push"]["branches"], ["main"])
        self.assertEqual(data["permissions"], {"contents": "read"})
        self.assertFalse(data["concurrency"]["cancel-in-progress"])
        job = data["jobs"]["latency"]
        self.assertEqual(job["if"], "github.ref == 'refs/heads/main' && vars.MAC_USE_PERF_ENABLED == 'true'")
        self.assertEqual(job["runs-on"], ["self-hosted", "macOS", "ARM64", "mac-use-perf"])
        checkout, build, gate = job["steps"]
        self.assertRegex(checkout["uses"], r"^actions/checkout@[a-f0-9]{40}$")
        self.assertFalse(checkout["with"]["persist-credentials"])
        self.assertEqual(build["run"], "WITH_BLOOD=1 ./build.sh")
        self.assertIn("benchmarks/blood/performance.py", gate["run"])
        self.assertIn('--history "$HOME/', gate["run"])
        self.assertNotIn("continue-on-error", gate)

    def test_repo_invariants_and_context_budget(self) -> None:
        # 1. src/safari-runtime.js must never call Array.from (sites like Goodreads monkey-patch it)
        runtime_js = (REPO / "src" / "safari-runtime.js").read_text(encoding="utf-8")
        self.assertEqual(_find_js_array_from_violations(runtime_js), [])
        self.assertTrue(
            _find_js_array_from_violations(runtime_js + "\nconst leaked = Array.from(nodes);\n"),
            "Array.from guard must catch planted violations after regex literals in real safari-runtime.js",
        )
        self.assertTrue(
            _find_js_array_from_violations('const q = s.replace(/"/g, "\\\\"");\nconst xs = Array.from(nodes);\n'),
            "Array.from guard must not be blinded by quote characters inside regex literals",
        )
        self.assertTrue(
            _find_js_array_from_violations('const xs = s.startsWith("//") ? Array.from(nodes) : [];\n'),
            "Array.from guard must not be blinded by // inside string literals",
        )
        self.assertEqual(
            _find_js_array_from_violations("// Never use Array.from\n/* Array.from */\ncopy(nodes); // avoid Array.from(nodes)\n"),
            [],
        )

        # 2. src/safari-ctld.m must serialize all AESendMessage and *Locked calls on serial gAEQueue with off-queue sleeps
        ctld_src = (REPO / "src" / "safari-ctld.m").read_text(encoding="utf-8")
        self.assertEqual(_find_ae_queue_violations(ctld_src), [])
        self.assertTrue(
            any("lookupSafariPidLocked()" in v for v in _find_ae_queue_violations(
                ctld_src + "\nstatic void leakedOffQueue(void) { lookupSafariPidLocked(); }\n"
            )),
            "gAEQueue guard must catch off-queue call to lookupSafariPidLocked (defined right after @end)",
        )
        patched_pid = ctld_src.replace(
            "static pid_t lookupSafariPidLocked(void) {",
            "static pid_t lookupSafariPidLocked(void) {\n    usleep(1000);",
            1,
        )
        self.assertNotEqual(patched_pid, ctld_src)
        self.assertTrue(
            any("blocking usleep()" in v and "lookupSafariPidLocked" in v for v in _find_ae_queue_violations(patched_pid)),
            "gAEQueue guard must catch blocking sleep inside lookupSafariPidLocked",
        )
        patched_helper = ctld_src.replace(
            "static NSString *runtimeTabKey(int w, int t, NSString *url) {",
            "static NSString *runtimeTabKey(int w, int t, NSString *url) {\n    usleep(1000);",
            1,
        )
        self.assertNotEqual(patched_helper, ctld_src)
        self.assertTrue(
            any("blocking usleep()" in v and "runtimeTabKey" in v for v in _find_ae_queue_violations(patched_helper)),
            "gAEQueue guard must catch blocking sleep in helpers called transitively on gAEQueue (e.g. runtimeTabKey)",
        )

        serial_hdr = 'gAEQueue = dispatch_queue_create("x", DISPATCH_QUEUE_SERIAL);\n'
        long_pad = " " * 320
        self.assertTrue(
            any("DISPATCH_QUEUE_SERIAL" in v for v in _find_ae_queue_violations(
                'gAEQueue = dispatch_queue_create("x", DISPATCH_QUEUE_CONCURRENT);\n'
            )),
            "gAEQueue guard must reject non-serial queue",
        )
        self.assertTrue(
            any("AESendMessage" in v for v in _find_ae_queue_violations(
                serial_hdr + "static void f(void) { AESendMessage(&e, &r, 0, 0); }\n"
            )),
            "gAEQueue guard must catch unguarded AESendMessage",
        )
        self.assertTrue(
            any("AESendMessage" in v for v in _find_ae_queue_violations(
                serial_hdr
                + "static void f(void) {\n"
                + "    dispatch_sync(gAEQueue, savedBlock);\n"
                + "    if (1) { AESendMessage(&e, &r, 0, 0); }\n"
                + "}\n"
            )),
            "pending_ae must reset at semicolon so later blocks are not treated as on gAEQueue",
        )
        self.assertTrue(
            any("blocking usleep()" in v for v in _find_ae_queue_violations(
                serial_hdr + f"void\n{long_pad}\naeLongHeaderLocked(void)\n{{\n    usleep(1000);\n}}\n"
            )),
            "gAEQueue guard must catch blocking sleep in non-static/multi-line *Locked helper",
        )
        self.assertTrue(
            any("blocking usleep()" in v for v in _find_ae_queue_violations(
                serial_hdr + "static void f(void) { dispatch_sync(gAEQueue, ^{ usleep(1000); }); }\n"
            )),
            "gAEQueue guard must catch blocking sleep inside dispatch_sync(gAEQueue, ...)",
        )
        self.assertTrue(
            any("blocking usleep()" in v for v in _find_ae_queue_violations(
                serial_hdr
                + "static void f(void) {\n"
                + "    aePipeline(1, 5.0, ^OSStatus(NSUInteger i, pid_t p, AppleEvent *e) { usleep(1000); return 0; },\n"
                + "               ^(NSUInteger i, const AppleEvent *r, OSStatus err) {});\n"
                + "}\n"
            )),
            "gAEQueue guard must catch blocking sleep inside aePipeline callbacks",
        )
        self.assertTrue(
            any("aeLongHeaderLocked()" in v for v in _find_ae_queue_violations(
                serial_hdr
                + f"void\n{long_pad}\naeLongHeaderLocked(void)\n{{\n}}\n"
                + "static void caller(void) { aeLongHeaderLocked(); }\n"
            )),
            "gAEQueue guard must catch off-queue call to non-static/multi-line *Locked helper",
        )

        # 2b. Cache-bound discipline in safari-ctld.m (C10/G2/N4) & native/JS SUBMIT_GUARD parity (C2/G4/C15/G5)
        direct_tab_writes = re.findall(r"\bgTabCache\[[^\]]+\]\s*=", _strip_c_comments_and_strings(ctld_src))
        self.assertEqual(
            len(direct_tab_writes),
            1,
            f"All gTabCache writes must go through putTabCacheEntry (found {len(direct_tab_writes)} direct writes)",
        )
        self.assertIn(
            "gRuntimeLoadedTabs.count >= 256",
            ctld_src,
            "gRuntimeLoadedTabs cap must use >= 256 so size never exceeds 256",
        )
        ax_src = (REPO / "src" / "mac-ax-ctl.swift").read_text(encoding="utf-8")
        self.assertNotIn("don'?t\\s+save", ax_src.lower(), "axSafeDismissRe must not auto-discard unsaved work")
        self.assertNotIn("spara\\s+inte", ax_src.lower(), "axSafeDismissRe must not auto-discard unsaved work")
        for kw in ("publish", "subscribe", "unsubscribe", "withdraw", "apply\\s+now", "check\\s+out", "order", "överför", "publicera", "prenumerera", "till\\s+kassan"):
            self.assertIn(kw, ax_src.lower(), f"axSubmitGuardRe missing JS SUBMIT_GUARD_RE term: {kw}")

        # 3. build.sh INSTALL=1 cleans up temporary files and preserves existing targets if install fails
        # AFTER mktemp succeeds and BEFORE mv completes (N-F12/G19), using isolated_env so repo build/ is never touched.
        with tempfile.TemporaryDirectory(prefix="macuse-atomic-fail-") as td:
            tdp = Path(td)
            env_fail = isolated_env(tdp)
            env_fail["INSTALL"] = "1"
            fake_bin = Path(env_fail["BIN_DIR"])
            fake_share = Path(env_fail["SHARE_DIR"])
            fake_bin.mkdir(parents=True, exist_ok=True)
            fake_share.mkdir(parents=True, exist_ok=True)
            sentinel = fake_bin / "safari-ctl"
            sentinel.write_text("KEEP-EXISTING", encoding="utf-8")
            seen_tmp_log = tdp / "seen_tmp.txt"
            shim_dir = tdp / "shim"
            shim_dir.mkdir()
            mv_shim = shim_dir / "mv"
            mv_shim.write_text(
                "#!/bin/sh\n"
                f'if [ "$3" = "{sentinel}" ]; then\n'
                f'  printf "%s\\n" "$2" > "{seen_tmp_log}"\n'
                '  echo "INJECTED_MV_FAILURE" >&2\n'
                "  exit 42\n"
                "fi\n"
                'exec /bin/mv "$@"\n',
                encoding="utf-8",
            )
            mv_shim.chmod(0o755)
            env_fail["PATH"] = f"{shim_dir}:{env_fail['PATH']}"
            p_fail = subprocess.run(
                ["bash", str(REPO / "build.sh")],
                cwd=REPO,
                env=env_fail,
                capture_output=True,
                text=True,
                timeout=120,
            )
            self.assertEqual(p_fail.returncode, 42, (p_fail.stdout, p_fail.stderr))
            self.assertIn("INJECTED_MV_FAILURE", p_fail.stderr)
            self.assertTrue(seen_tmp_log.is_file(), "mv shim was never reached after mktemp")
            created_tmp = Path(seen_tmp_log.read_text(encoding="utf-8").strip())
            self.assertTrue(created_tmp.name.startswith(".safari-ctl.tmp."), str(created_tmp))
            self.assertFalse(created_tmp.exists(), f"cleanup_install_tmps did not remove {created_tmp}")
            self.assertEqual(sentinel.read_text(encoding="utf-8"), "KEEP-EXISTING")
            leftover = list(fake_share.glob(".*tmp*")) + list(fake_bin.glob(".*tmp*"))
            self.assertEqual(leftover, [], f"Leftover temp files after failed INSTALL=1: {leftover}")

        # 4. Exact byte-budget ratchet on AGENTS.md (fails on growth and on slack so shrinks lower the ceiling)
        agents_bytes = (REPO / "AGENTS.md").stat().st_size
        self.assertLessEqual(
            agents_bytes,
            AGENTS_MD_BUDGET_BYTES,
            f"AGENTS.md is {agents_bytes} B (budget {AGENTS_MD_BUDGET_BYTES} B); move rules to tests/code instead of adding prose",
        )
        self.assertEqual(
            agents_bytes,
            AGENTS_MD_BUDGET_BYTES,
            f"AGENTS.md shrank to {agents_bytes} B (budget {AGENTS_MD_BUDGET_BYTES} B); lower AGENTS_MD_BUDGET_BYTES to {agents_bytes}",
        )


AGENTS_MD_BUDGET_BYTES = 1374


def _strip_c_comments_and_strings(text: str) -> str:
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            out.append("  ")
            i += 2
            while i < n and not (text[i] == "*" and i + 1 < n and text[i + 1] == "/"):
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            if i < n:
                out.append("  ")
                i += 2
        elif c in ('"', "'"):
            q = c
            out.append(" ")
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    out.append("\n" if text[i + 1] == "\n" else "  ")
                    i += 2
                elif text[i] == q:
                    out.append(" ")
                    i += 1
                    break
                else:
                    out.append("\n" if text[i] == "\n" else " ")
                    i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _strip_js_comments(js_source: str) -> str:
    # Preserve line numbers; strip /* */ blocks and per-line // comments outside quotes/regex literals
    # so /"/g or "//" never blind later lines or code on the same line.
    def _blank(match: re.Match[str]) -> str:
        return "".join("\n" if ch == "\n" else " " for ch in match.group(0))

    no_block = re.sub(r"/\*[\s\S]*?\*/", _blank, js_source)
    out_lines: list[str] = []
    for line in no_block.split("\n"):
        i, n = 0, len(line)
        in_str: str | None = None
        in_regex = False
        in_class = False
        prev_sig = ""
        cut = n
        while i < n:
            ch = line[i]
            if in_str is not None:
                if ch == "\\" and i + 1 < n:
                    i += 2
                    continue
                if ch == in_str:
                    in_str = None
                    prev_sig = ch
            elif in_regex:
                if ch == "\\" and i + 1 < n:
                    i += 2
                    continue
                if ch == "[":
                    in_class = True
                elif ch == "]":
                    in_class = False
                elif ch == "/" and not in_class:
                    in_regex = False
                    prev_sig = ")"
            else:
                if ch == "/" and i + 1 < n and line[i + 1] == "/":
                    cut = i
                    break
                if ch in ('"', "'", "`"):
                    in_str = ch
                elif ch == "/" and prev_sig in ("", "(", "[", "{", ",", "=", ":", ";", "!", "?", "&", "|", "^", "+", "-", "*", "%", "~", "<", ">"):
                    in_regex = True
                    in_class = False
                elif not ch.isspace():
                    prev_sig = ch
            i += 1
        out_lines.append(line[:cut] + (" " * (n - cut)))
    return "\n".join(out_lines)


def _find_js_array_from_violations(js_source: str) -> list[str]:
    clean = _strip_js_comments(js_source)
    hits: list[str] = []
    for m in re.finditer(r"\bArray\s*\.\s*from\b", clean):
        line_no = clean.count("\n", 0, m.start()) + 1
        hits.append(f"line {line_no}: Array.from forbidden in safari-runtime.js (use indexed loops)")
    return hits


def _extract_top_level_fn_name(header: str) -> str | None:
    # Strip preprocessor (#...) and ObjC directive (@end, @interface, ...) lines before locating (.
    cleaned = re.sub(r"(?m)^[ \t]*(?:#[^\n]*|@\w+[^\n]*)$", "", header)
    paren = cleaned.find("(")
    if paren == -1:
        return None
    before = cleaned[:paren].strip()
    if not before or before.startswith(("typedef", "struct", "enum", "union")):
        return None
    m = re.search(r"([A-Za-z_]\w*)\s*$", before)
    return m.group(1) if m else None


def _find_ae_queue_violations(objc_source: str) -> list[str]:
    clean = _strip_c_comments_and_strings(objc_source)
    violations: list[str] = []
    if not re.search(r"\bgAEQueue\s*=\s*dispatch_queue_create\s*\([^;]*\bDISPATCH_QUEUE_SERIAL\b", clean):
        violations.append("gAEQueue must be created with DISPATCH_QUEUE_SERIAL")

    tokens = list(re.finditer(r"[A-Za-z_]\w*|\{|\}|\(|\)|;|\n", clean))

    # First pass: collect all top-level function definitions and *Locked helpers (static or non-static, single or multi-line).
    fn_defs: set[str] = set()
    locked_fns: set[str] = set()
    depth = 0
    hdr_start = 0
    for m in tokens:
        tok = m.group(0)
        if tok == "{":
            if depth == 0:
                fn = _extract_top_level_fn_name(clean[hdr_start : m.start()])
                if fn:
                    fn_defs.add(fn)
                    if "Locked" in fn:
                        locked_fns.add(fn)
            depth += 1
        elif tok == "}":
            depth = max(0, depth - 1)
            if depth == 0:
                hdr_start = m.end()
        elif tok == ";" and depth == 0:
            hdr_start = m.end()

    # Second pass: verify direct AESendMessage/*Locked/sleep rules and build call graph for transitive on-queue sleeps.
    fn_calls: dict[str, set[str]] = {f: set() for f in fn_defs}
    fn_sleeps: dict[str, list[tuple[int, str]]] = {f: [] for f in fn_defs}
    on_queue_roots: set[str] = set(locked_fns)

    depth = 0
    paren_depth = 0
    hdr_start = 0
    cur_fn: str | None = None
    cur_locked = False
    ae_depths: list[int] = []
    pending_ae = False
    pending_pipeline = False
    pipeline_call_parens: list[int] = []
    pipeline_cb_depths: list[int] = []
    line_no = 1

    for m in tokens:
        tok = m.group(0)
        if tok == "\n":
            line_no += 1
            continue
        if tok == ";":
            pending_ae = False
            pending_pipeline = False
            if depth == 0:
                hdr_start = m.end()
            continue
        if tok == "(":
            paren_depth += 1
            if pending_pipeline:
                pipeline_call_parens.append(paren_depth)
                pending_pipeline = False
            continue
        if tok == ")":
            if pipeline_call_parens and paren_depth == pipeline_call_parens[-1]:
                pipeline_call_parens.pop()
            paren_depth = max(0, paren_depth - 1)
            continue
        if tok == "{":
            if depth == 0:
                cur_fn = _extract_top_level_fn_name(clean[hdr_start : m.start()])
                cur_locked = bool(cur_fn and "Locked" in cur_fn)
            depth += 1
            if pending_ae:
                ae_depths.append(depth)
                pending_ae = False
            elif pipeline_call_parens:
                pipeline_cb_depths.append(depth)
            continue
        if tok == "}":
            if ae_depths and depth == ae_depths[-1]:
                ae_depths.pop()
            if pipeline_cb_depths and depth == pipeline_cb_depths[-1]:
                pipeline_cb_depths.pop()
            depth = max(0, depth - 1)
            if depth == 0:
                cur_fn = None
                cur_locked = False
                hdr_start = m.end()
            continue

        if tok in ("dispatch_sync", "dispatch_async") and re.match(r"\s*\(\s*gAEQueue\b", clean[m.end() : m.end() + 60]):
            pending_ae = True
        if tok in ("aePipeline", "aePipelineChunk") and depth > 0 and clean[m.end() : m.end() + 20].lstrip().startswith("("):
            pending_pipeline = True

        in_ae = cur_locked or bool(ae_depths)
        in_ae_or_pipeline_cb = in_ae or bool(pipeline_cb_depths)
        if clean[m.end() : m.end() + 20].lstrip().startswith("("):
            if cur_fn in fn_calls and tok in fn_defs:
                fn_calls[cur_fn].add(tok)
            if cur_fn in fn_sleeps and tok in ("usleep", "nanosleep", "sleep") and not in_ae_or_pipeline_cb:
                fn_sleeps[cur_fn].append((line_no, tok))
            if in_ae_or_pipeline_cb and tok in fn_defs:
                on_queue_roots.add(tok)

            if tok == "AESendMessage" and not in_ae:
                violations.append(f"line {line_no} ({cur_fn}): AESendMessage must run on serial gAEQueue")
            elif tok in ("usleep", "nanosleep", "sleep") and in_ae_or_pipeline_cb:
                violations.append(f"line {line_no} ({cur_fn}): blocking {tok}() must run off gAEQueue")
            elif tok in locked_fns and not in_ae and depth > 0:
                violations.append(f"line {line_no} ({cur_fn}): {tok}() must be called on gAEQueue")

    # Third pass: flag blocking sleeps in helper functions reachable transitively from gAEQueue contexts.
    reachable = set(on_queue_roots)
    queue = list(on_queue_roots)
    while queue:
        fn = queue.pop()
        for callee in fn_calls.get(fn, ()):
            if callee not in reachable:
                reachable.add(callee)
                queue.append(callee)
    for fn in sorted(reachable):
        for sline, stok in fn_sleeps.get(fn, ()):
            violations.append(f"line {sline} ({fn}): blocking {stok}() in helper reachable on gAEQueue")

    return violations


if __name__ == "__main__":
    unittest.main()
