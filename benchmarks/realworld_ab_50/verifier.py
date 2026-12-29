#!/usr/bin/env python3
"""Independent programmatic verifier for the 50-task Real-World External & Native A/B Benchmark.

Fetches fresh live ground truth from external sites at grading time (GitHub, PyPI, HN,
Books to Scrape, Quotes to Scrape), inspects live Chrome DOM state (TodoMVC, SauceDemo,
Excalidraw localStorage, The Internet) via the worker's CDP port, and inspects live
background native macOS apps (Calculator, TextEdit, Preview, Finder, System Settings,
Safari read-only, isolated pasteboard, Finder tags) independently of the agent arm.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import urllib.request
from pathlib import Path
from typing import Any

BIN_DIR = Path.home() / ".local" / "bin"
CHROME_CTL = str(BIN_DIR / "chrome-ctl")
AX_CTL = str(BIN_DIR / "mac-ax-ctl")
FILES_CTL = str(BIN_DIR / "mac-files-ctl")
CLIP_CTL = str(BIN_DIR / "clip-ctl")

_LIVE_CACHE: dict[str, Any] = {}


def _http_get(url: str, timeout: float = 12.0) -> str:
    if url in _LIVE_CACHE:
        return _LIVE_CACHE[url]
    req = urllib.request.Request(url, headers={"User-Agent": "mac-use-bench-verifier/0.1.8"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        txt = resp.read().decode("utf-8", errors="replace")
    _LIVE_CACHE[url] = txt
    return txt


def _chrome_eval(chrome_port: int, expr: str, target: str = "active") -> tuple[bool, str]:
    env = dict(os.environ)
    env["CHROME_CDP_PORT"] = str(chrome_port)
    p = subprocess.run([CHROME_CTL, "eval", target, expr], env=env, capture_output=True, text=True, timeout=15)
    return p.returncode == 0, p.stdout.strip()


def _get_finder_tags(path: Path) -> list[str]:
    p = subprocess.run([FILES_CTL, "tags-get", str(path)], capture_output=True, text=True, timeout=10)
    if p.returncode != 0:
        return []
    try:
        d = json.loads(p.stdout)
        if isinstance(d, list) and d and isinstance(d[0], dict):
            return [str(t) for t in d[0].get("tags", [])]
    except Exception:
        pass
    return []


def extract_calculator_result(controls: list[dict[str, Any]]) -> str:
    """Extract ONLY the current Calculator display result (never Last Expression / operands)."""
    # Primary: SwiftUI Calculator exposes "StandardInputView;value:<VAL>" in desc/val/name
    # (note: values >= 1000 in sv_SE/EU locales contain NBSP \u00a0 grouping spaces, e.g. "3\u00a0500").
    for c in controls:
        for fk in ("desc", "val", "name", "title"):
            v = str(c.get(fk) or "").strip()
            m = re.search(r"StandardInputView;value:([^|;]+)", v)
            if m:
                return m.group(1).strip()
    # Secondary: explicit StandardInputView or Result node (excluding Last Expression / History).
    fallback_nums: list[str] = []
    for c in controls:
        role = str(c.get("role") or "")
        cid = str(c.get("id") or "")
        desc = str(c.get("desc") or "")
        name = str(c.get("name") or "")
        meta_low = f"{cid} {desc} {name}".lower()
        if any(bad in meta_low for bad in ("last expression", "history", "formula", "memory")):
            continue
        if cid in ("StandardInputView", "Result", "display") or "standardinputview" in meta_low:
            for fk in ("val", "title", "name"):
                v = str(c.get(fk) or "").strip()
                if v and re.fullmatch(r"[-+\u2212]?\d[\d.,\s\u00a0\u202f]*", v):
                    return v
        if role in ("AXStaticText", "AXTextField"):
            v = str(c.get("val") or c.get("title") or "").strip()
            if v and re.fullmatch(r"[-+\u2212]?\d[\d.,\s\u00a0\u202f]*", v) and not re.search(r"[+*/×÷]", v[1:]):
                fallback_nums.append(v)
    return fallback_nums[-1] if fallback_nums else ""


def _get_calculator_display() -> str:
    # Read live AX result value first; only fall back to Vision OCR if AX yielded no result.
    try:
        p = subprocess.run([AX_CTL, "inspect", "Calculator", "--all-roles", "--all-panes", "--limit", "160"], capture_output=True, text=True, timeout=10)
        if p.returncode == 0:
            d = json.loads(p.stdout)
            res = extract_calculator_result(d.get("controls", []))
            if res:
                return res
    except Exception:
        pass
    try:
        po = subprocess.run([AX_CTL, "ocr", "Calculator"], capture_output=True, text=True, timeout=15)
        if po.returncode == 0:
            od = json.loads(po.stdout)
            matches = od.get("matches", [])
            # Restrict OCR fallback to the upper display band (exclude lower keypad buttons like 7/0).
            ys = [float(m.get("y", 0)) for m in matches if isinstance(m, dict) and "y" in m]
            y_cut = (min(ys) + 0.40 * (max(ys) - min(ys))) if len(ys) >= 2 and max(ys) > min(ys) else None
            cands: list[tuple[float, str]] = []
            for m in matches:
                if not isinstance(m, dict):
                    continue
                t = str(m.get("text") or "").strip()
                if not re.fullmatch(r"[-+\u2212]?\d[\d.,\s\u00a0\u202f]*", t):
                    continue
                my = float(m.get("y", 0.0)) if "y" in m else 0.0
                if y_cut is not None and my > y_cut:
                    continue
                cands.append((my, t))
            if cands:
                # Within the display band, the largest/lowest line (below Last Expression) is the active result.
                cands.sort(key=lambda pair: pair[0])
                return cands[-1][1]
    except Exception:
        pass
    return ""


def _num_matches_exact(text: str, expected: str) -> bool:
    """Compare normalized numeric display/file text preserving sign (so -3500 never matches 3500)."""
    exp = _norm_num_str(expected)
    exp_trim = exp.rstrip("0").rstrip(".") if "." in exp else exp
    norm = _norm_num_str(text)
    pat_full = rf"(?<![\d.\-]){re.escape(exp)}(?![\d.])"
    pat_trim = rf"(?<![\d.\-]){re.escape(exp_trim)}(?![\d.])"
    return (re.search(pat_full, norm) is not None) or (re.search(pat_trim, norm) is not None)


def _get_textedit_value() -> str:
    p = subprocess.run([AX_CTL, "get", "TextEdit", "--role", "AXTextArea", "--field", "AXValue"], capture_output=True, text=True, timeout=10)
    if p.returncode == 0:
        try:
            return str(json.loads(p.stdout).get("value") or "")
        except Exception:
            pass
    p2 = subprocess.run([AX_CTL, "inspect", "TextEdit", "--all-roles", "--limit", "80"], capture_output=True, text=True, timeout=10)
    return p2.stdout


def _get_books_category(slug: str) -> tuple[int, list[tuple[str, float]]]:
    html = _http_get(f"https://books.toscrape.com/catalogue/category/books/{slug}/index.html")
    m_cnt = re.search(r"<strong>(\d+)</strong>\s*results", html)
    cnt = int(m_cnt.group(1)) if m_cnt else 0
    titles = re.findall(r'<h3><a href="[^"]*" title="([^"]+)"', html)
    prices = [float(x) for x in re.findall(r'<p class="price_color">[^0-9]*([0-9]+\.[0-9]+)</p>', html)]
    return cnt, list(zip(titles, prices))


def _norm_num_str(s: str) -> str:
    # Remove valid English thousands commas ([1-9]xx,xxx+) and European dot-thousands
    # before decimal commas ([1-9]xx.xxx+,yy), then convert remaining decimal commas
    # (e.g. "39,98", "94,6", "0,125", "3,14159") to ".".
    out = s.replace("\u00a0", " ").replace("\u202f", " ").replace("\u2212", "-")
    out = re.sub(r"\b([1-9]\d{0,2}(?:\.\d{3})+)(?=,\d+)", lambda m: m.group(1).replace(".", ""), out)
    out = re.sub(r"\b([1-9]\d{0,2}(?:,\d{3})+)(?=\.\d+|[^\d,]|$)", lambda m: m.group(1).replace(",", ""), out)
    out = re.sub(r"(\d),(\d+)", r"\1.\2", out)
    out = re.sub(r"(\d) (?=\d{3}(?!\d))", r"\1", out)
    return out.replace(" ", "")


def check_predicate(
    pred: dict[str, Any],
    ctx: dict[str, Any],
) -> tuple[bool, str]:
    kind = pred.get("type", "")
    sandbox: Path = ctx["sandbox"]
    cport: int = ctx["chrome_port"]
    pb_name: str = ctx["pasteboard"]

    if kind == "chrome_url_contains":
        ok, url = _chrome_eval(cport, "location.href")
        if not ok:
            return False, f"chrome eval url failed: {url}"
        sub = pred["substr"]
        return (sub.lower() in url.lower(), f"url={url!r} contains {sub!r}")

    if kind == "file_contains":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing file {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        low = txt.lower()
        for v in pred.get("values", []):
            if str(v).lower() not in low:
                return False, f"{pred['rel_path']} missing {v!r} (got {txt[:160]!r})"
        return True, f"{pred['rel_path']} contains expected values"

    if kind == "json_file":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        try:
            obj = json.loads(p.read_text(encoding="utf-8"))
        except Exception as e:
            return False, f"{pred['rel_path']} invalid JSON: {e}"
        for k in pred.get("required_keys", []):
            if k not in obj or obj[k] in ("", None, []):
                return False, f"{pred['rel_path']} missing key {k!r}"
        for k, sub in pred.get("value_contains", {}).items():
            if str(sub).lower() not in str(obj.get(k, "")).lower():
                return False, f"{pred['rel_path']}[{k!r}]={obj.get(k)!r} missing {sub!r}"
        return True, f"{pred['rel_path']} json ok"

    if kind == "live_github_macuse":
        ver = _http_get("https://raw.githubusercontent.com/joelhagvall/mac-use/main/VERSION").strip()
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        ok = (ver in txt) and ("mit" in txt.lower())
        return ok, f"github mac-use VERSION={ver!r} MIT in {pred['rel_path']}: {ok}"

    if kind == "live_github_latest_tag":
        repo = pred["repo"]
        data = json.loads(_http_get(f"https://api.github.com/repos/{repo}/tags?per_page=5"))
        tag_names = [t["name"] for t in data if isinstance(t, dict) and "name" in t]
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        hit = any(tn in txt for tn in tag_names[:2])
        return hit, f"github {repo} latest_tags={tag_names[:2]} match={hit}"

    if kind == "live_pypi_pkg":
        pkg = pred["pkg"]
        info = json.loads(_http_get(f"https://pypi.org/pypi/{pkg}/json"))["info"]
        ver = str(info["version"]).strip()
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        try:
            obj = json.loads(p.read_text(encoding="utf-8"))
        except Exception as e:
            return False, f"{pred['rel_path']} invalid JSON: {e}"
        got_pkg = str(obj.get("package") or "").strip()
        if got_pkg.lower() != pkg.lower():
            return False, f"pypi package={got_pkg!r} != {pkg!r}"
        got_ver = str(obj.get("version") or "").strip()
        if got_ver != ver:
            return False, f"pypi {pkg} version={got_ver!r} != {ver!r}"
        ek = pred.get("extra_key")
        if ek:
            got_extra = str(obj.get(ek) or "").strip()
            if not got_extra:
                return False, f"pypi {pkg} missing non-empty {ek!r} in {pred['rel_path']}"
            if ek == "requires_python":
                live_rp = str(info.get("requires_python") or "").strip()
                if live_rp and re.sub(r"\s+", "", live_rp) not in re.sub(r"\s+", "", got_extra):
                    return False, f"pypi {pkg} requires_python={got_extra!r} does not match live {live_rp!r}"
            elif ek == "license":
                live_lic = str(info.get("license_expression") or info.get("license") or "").strip()
                if live_lic:
                    norm_live = re.sub(r"\blicense\b", "", live_lic.lower()).strip()
                    norm_got = re.sub(r"\blicense\b", "", got_extra.lower()).strip()
                    if norm_got != norm_live and not re.search(rf"\b{re.escape(norm_live)}\b", got_extra.lower()):
                        return False, f"pypi {pkg} license={got_extra!r} does not match live {live_lic!r}"
        return True, f"pypi {pkg} version={ver!r} {ek}={obj.get(ek)!r} ok"

    if kind == "live_pypi_multi":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        missing = []
        for pkg in pred["packages"]:
            ver = str(json.loads(_http_get(f"https://pypi.org/pypi/{pkg}/json"))["info"]["version"])
            if ver not in txt:
                missing.append(f"{pkg}={ver}")
        return (not missing, f"pypi multi missing={missing}")

    if kind == "live_hn_top5":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        try:
            obj = json.loads(txt)
            top5 = obj.get("top5") or []
            page2_ok = obj.get("page2_loaded") is True
        except Exception:
            top5 = []
            page2_ok = False
        if not page2_ok:
            return False, "hn top5 missing page2_loaded=true"
        ids = json.loads(_http_get("https://hacker-news.firebaseio.com/v0/topstories.json"))[:15]
        live_titles = []
        for sid in ids[:10]:
            try:
                it = json.loads(_http_get(f"https://hacker-news.firebaseio.com/v0/item/{sid}.json"))
                if it and it.get("title"):
                    live_titles.append(it["title"].lower())
            except Exception:
                pass
        distinct_reported = list(dict.fromkeys(t.strip().lower() for t in top5 if isinstance(t, str) and len(t.strip()) >= 4))
        matched_live_idx: set[int] = set()
        for t in distinct_reported:
            for idx, lt in enumerate(live_titles):
                if t[:20] in lt or lt[:20] in t:
                    matched_live_idx.add(idx)
                    break
        ok = len(distinct_reported) >= 5 and len(matched_live_idx) >= 3
        return ok, f"hn top5 distinct={len(distinct_reported)} live_matches={len(matched_live_idx)}/5 page2_loaded={page2_ok}"

    if kind == "live_todomvc_dom":
        js = (
            "JSON.stringify({"
            "hash: location.hash,"
            "visible: Array.from(document.querySelectorAll('.todo-list li label')).map(e => e.textContent.trim()),"
            "countText: (document.querySelector('.todo-count') || {}).textContent || '',"
            "storedObj: (JSON.parse(localStorage.getItem('react-todos') || '[]') || [])"
            "})"
        )
        ok, raw = _chrome_eval(cport, js)
        if not ok:
            return False, f"todomvc eval failed: {raw}"
        d = json.loads(raw)
        if "url_hash" in pred and pred["url_hash"] not in str(d.get("hash", "")):
            return False, f"todomvc hash={d.get('hash')!r} != {pred['url_hash']!r}"
        if "expected_visible" in pred and d.get("visible") != pred["expected_visible"]:
            return False, f"todomvc visible={d.get('visible')} != {pred['expected_visible']}"
        if "expected_active_count" in pred:
            if str(pred["expected_active_count"]) not in str(d.get("countText", "")):
                return False, f"todomvc countText={d.get('countText')!r} missing {pred['expected_active_count']}"
        stored_obj = [x for x in (d.get("storedObj") or []) if isinstance(x, dict)]
        stored_titles = [str(x.get("title", "")) for x in stored_obj]
        if "expected_completed" in pred:
            done_titles = {str(x.get("title", "")) for x in stored_obj if x.get("completed")}
            for item in pred["expected_completed"]:
                if item not in done_titles:
                    return False, f"todomvc completed={sorted(done_titles)} missing {item!r}"
        if "expected_all_contains" in pred:
            for item in pred["expected_all_contains"]:
                if item not in stored_titles:
                    return False, f"todomvc stored={stored_titles} missing {item!r}"
        return True, f"todomvc ok: visible={d.get('visible')}"

    if kind == "live_saucedemo_cart":
        js = (
            "JSON.stringify({"
            "path: location.pathname,"
            "dom: Array.from(document.querySelectorAll('.cart_item .inventory_item_name')).map(e => e.textContent.trim()),"
            "storedIds: JSON.parse(localStorage.getItem('cart-contents') || '[]')"
            "})"
        )
        ok, raw = _chrome_eval(cport, js)
        if not ok:
            return False, f"saucedemo eval failed: {raw}"
        d = json.loads(raw)
        id_to_name = {
            0: "Sauce Labs Bike Light",
            1: "Sauce Labs Bolt T-Shirt",
            2: "Sauce Labs Onesie",
            3: "Test.allTheThings() T-Shirt (Red)",
            4: "Sauce Labs Backpack",
            5: "Sauce Labs Fleece Jacket",
        }
        items = d.get("dom") if ("cart.html" in str(d.get("path") or "") and d.get("dom")) else [
            id_to_name.get(int(i), f"id:{i}") for i in (d.get("storedIds") or [])
        ]
        exp = sorted(pred["expected_items"])
        return (sorted(items) == exp, f"saucedemo cart={items} expected={exp} (path={d.get('path')!r})")

    if kind == "live_excalidraw_elements":
        ok, raw = _chrome_eval(cport, "localStorage.getItem('excalidraw') || '[]'")
        if not ok:
            return False, f"excalidraw eval failed: {raw}"
        try:
            els = [e for e in json.loads(raw) if isinstance(e, dict) and not e.get("isDeleted")]
        except Exception as e:
            return False, f"excalidraw localStorage parse failed: {e}"
        types = [e.get("type") for e in els]
        for req_t in pred.get("required_types", []):
            if req_t not in types:
                return False, f"excalidraw missing type {req_t!r}; found={types}"
        if len(els) < int(pred.get("min_count", 1)):
            return False, f"excalidraw count={len(els)} < {pred['min_count']}"
        return True, f"excalidraw live elements ok: {types}"

    if kind == "live_the_internet_dynamic":
        js = "JSON.stringify({cb: !!document.querySelector('#checkbox'), val: (document.querySelector('#input-example input') || {}).value || ''})"
        ok, raw = _chrome_eval(cport, js)
        if not ok:
            return False, f"dynamic eval failed: {raw}"
        d = json.loads(raw)
        if pred.get("checkbox_gone") and d.get("cb"):
            return False, f"checkbox still present: {d}"
        if d.get("val") != pred["expected_input"]:
            return False, f"input={d.get('val')!r} != {pred['expected_input']!r}"
        return True, f"the-internet dynamic ok: {d}"

    if kind == "live_rw020_json":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        obj = json.loads(p.read_text(encoding="utf-8"))
        dues = [str(x).strip() for x in (obj.get("sorted_due") or [])]
        if dues != ["$50.00", "$50.00", "$51.00", "$100.00"]:
            return False, f"sorted_due={dues} != ['$50.00', '$50.00', '$51.00', '$100.00']"
        stx = " ".join(str(x) for x in (obj.get("shadow_texts") or []))
        if "different text" not in stx.lower():
            return False, f"shadow_texts missing 'different text': {stx!r}"
        return True, "RW020 sorted_due + shadow_texts ok"

    if kind == "live_the_internet_checkboxes_and_dropdown":
        ok_d, raw_d = _chrome_eval(cport, "(document.querySelector('#dropdown') || {}).value || ''", target="active")
        if not (ok_d and raw_d == pred["expected_value"]):
            return False, f"dropdown={raw_d!r} expected={pred['expected_value']!r}"
        ok_cb, raw_cb = _chrome_eval(cport, "JSON.stringify(Array.from(document.querySelectorAll('#checkboxes input[type=checkbox]')).map(e => e.checked))", target="checkboxes")
        if not ok_cb:
            return False, f"checkboxes tab eval failed: {raw_cb}"
        cbs = json.loads(raw_cb)
        if cbs != [True, True]:
            return False, f"checkboxes={cbs} != [True, True]"
        return True, "checkboxes [True, True] + dropdown Option 2 ok"

    if kind == "live_books_category_sum":
        cnt, items = _get_books_category(pred["category_slug"])
        top_n = int(pred.get("top_n", 3))
        picked = items[:top_n]
        exp_sum = round(sum(pr for _, pr in picked), 2)
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        if pred.get("check_count") and str(cnt) not in txt:
            return False, f"missing total_count {cnt} in {pred['rel_path']}"
        sum_s = f"{exp_sum:.2f}"
        if sum_s not in txt and str(exp_sum) not in txt:
            return False, f"missing sum {sum_s} in {pred['rel_path']} (books={picked})"
        return True, f"books {pred['category_slug']} sum={sum_s} count={cnt} ok"

    if kind == "live_books_cheapest":
        _, items = _get_books_category(pred["category_slug"])
        cheapest = min(items, key=lambda x: x[1])
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        obj = json.loads(p.read_text(encoding="utf-8"))
        sub = obj.get(pred["json_key"])
        if not isinstance(sub, dict):
            return False, f"{pred['rel_path']} missing object {pred['json_key']!r}"
        pr_s = f"{cheapest[1]:.2f}"
        sub_s = json.dumps(sub)
        ok = pr_s in sub_s and cheapest[0][:14].lower() in sub_s.lower()
        return ok, f"cheapest {pred['category_slug']}={cheapest} in {pred['json_key']}={ok}"

    if kind == "live_quotes_author":
        author = pred["author"].lower()
        exp_cnt = 0
        for pg in range(1, int(pred.get("pages", 2)) + 1):
            html = _http_get(f"https://quotes.toscrape.com/page/{pg}/")
            for a in re.findall(r'<small class="author"[^>]*>([^<]+)</small>', html):
                if a.strip().lower() == author:
                    exp_cnt += 1
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        try:
            obj = json.loads(txt)
            got_cnt = int(obj.get("count", -1))
        except Exception:
            got_cnt = -1
        return (got_cnt == exp_cnt, f"quotes {pred['author']} count={got_cnt} expected={exp_cnt}")

    if kind == "live_rw026_json":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        obj = json.loads(p.read_text(encoding="utf-8"))
        if not isinstance(obj, dict):
            return False, f"{pred['rel_path']} must be a JSON object"
        checks = [
            ("python", ["1991"], ["guido"]),
            ("rust", ["2010", "2012", "2015"], ["graydon"]),
            ("go", ["2009"], ["griesemer", "pike", "thompson"]),
        ]
        for lang, years, designers in checks:
            sub = obj.get(lang)
            if not isinstance(sub, dict):
                return False, f"{pred['rel_path']} missing object for {lang!r}"
            s = json.dumps(sub).lower()
            if not any(y in s for y in years):
                return False, f"{lang} missing year ({years}) in {sub!r}"
            if not any(d in s for d in designers):
                return False, f"{lang} missing designer ({designers}) in {sub!r}"
        return True, "RW026 python/rust/go year + designer verified per language"

    if kind == "live_calculator_display":
        disp = _get_calculator_display()
        exp_raw = str(pred["expected"])
        ok = _num_matches_exact(disp, exp_raw)
        return ok, f"Calculator live AX display={disp!r} expected={_norm_num_str(exp_raw)!r}"

    if kind == "live_textedit_contains":
        val = _get_textedit_value()
        for sub in pred.get("values", []):
            if sub.lower() not in val.lower():
                return False, f"TextEdit live AX missing {sub!r} (got {val[:180]!r})"
        for bad in pred.get("absent", []):
            if bad.lower() in val.lower():
                return False, f"TextEdit live AX still has {bad!r}"
        return True, "TextEdit live AX ok"

    if kind == "live_textedit_nonce":
        nonce = ctx.get("secret_nonce", "")
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        return (bool(nonce) and nonce in txt, f"nonce {nonce!r} in {pred['rel_path']}: {nonce in txt}")

    if kind == "live_preview_token":
        tok = ctx.get("preview_token", "")
        amt = ctx.get("preview_extra", "")
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        if not tok or tok not in txt:
            return False, f"{pred['rel_path']} missing pixel token {tok!r} (got {txt[:160]!r})"
        if amt and _norm_num_str(amt) not in _norm_num_str(txt):
            return False, f"{pred['rel_path']} missing pixel extra {amt!r}"
        wsub = pred.get("expected_window_sub")
        if wsub and pred.get("require_window_title"):
            obj = json.loads(txt)
            wt = str(obj.get("window_title") or "")
            if wsub.lower() not in wt.lower():
                return False, f"window_title={wt!r} missing {wsub!r}"
        return True, f"Preview OCR token {tok!r} ok"

    if kind == "finder_tags":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        tags = [t.lower() for t in _get_finder_tags(p)]
        for t in pred.get("include", []):
            if t.lower() not in tags:
                return False, f"{pred['rel_path']} missing Finder tag {t!r} (got {tags})"
        for t in pred.get("exclude", []):
            if t.lower() in tags:
                return False, f"{pred['rel_path']} still has tag {t!r} (got {tags})"
        return True, f"Finder tags ok on {pred['rel_path']}: {tags}"

    if kind == "live_finder_title":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        txt = p.read_text(encoding="utf-8", errors="replace")
        ap = subprocess.run([AX_CTL, "apps"], capture_output=True, text=True, timeout=10)
        live_finder_wins: list[str] = []
        if ap.returncode == 0:
            for a in json.loads(ap.stdout):
                if a.get("name") == "Finder":
                    live_finder_wins = [str(w) for w in (a.get("windows") or []) if str(w).strip()]
        matching_wins = [w for w in live_finder_wins if sandbox.name in w]
        if not matching_wins:
            return False, f"no live Finder AX window matching {sandbox.name!r} (live={live_finder_wins})"
        matched_in_file = any(w in txt for w in matching_wins)
        return matched_in_file, f"live Finder AX window {matching_wins[0]!r} in {pred['rel_path']}: {matched_in_file}"

    if kind == "live_sys_settings_ax":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        obj = json.loads(p.read_text(encoding="utf-8"))
        seen_low: set[str] = set()
        labels: list[str] = []
        for x in (obj.get("sample_labels") or []):
            if not isinstance(x, str):
                continue
            sx = x.strip()
            if len(sx) >= 2 and sx.lower() not in seen_low:
                seen_low.add(sx.lower())
                labels.append(sx)
        cnt = int(obj.get("controls_found") or 0)
        # Cross-check against full System Settings AX tree (--all-roles --all-panes) so both arms are judged symmetrically.
        live_p = subprocess.run(
            [AX_CTL, "inspect", "System Settings", "--all-roles", "--all-panes", "--limit", "400"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        live_labels: set[str] = set()
        if live_p.returncode == 0:
            try:
                ld = json.loads(live_p.stdout)
                for c in ld.get("controls", []):
                    for fk in ("name", "title", "desc", "val"):
                        v = str(c.get(fk) or "").strip()
                        if v:
                            live_labels.add(v.lower())
            except Exception:
                pass
        matched_live_keys: set[str] = set()
        matched: list[str] = []
        unmatched: list[str] = []
        for lb in labels:
            low = lb.lower()
            hit_key = low if low in live_labels else next(
                (ll for ll in live_labels if len(low) >= 4 and (low in ll or ll in low)),
                None,
            )
            if hit_key is not None and hit_key not in matched_live_keys:
                matched_live_keys.add(hit_key)
                matched.append(lb)
            else:
                unmatched.append(lb)
        ok = cnt >= 3 and len(labels) >= 3 and len(matched_live_keys) >= 3
        return ok, f"System Settings AX controls={cnt} matched_live={matched[:5]} unmatched={unmatched[:5]}"

    if kind == "live_safari_title_and_clip":
        p = sandbox / pred["rel_path"]
        if not p.exists():
            return False, f"missing {pred['rel_path']}"
        obj = json.loads(p.read_text(encoding="utf-8"))
        got_title = str(obj.get("safari_window") or "").strip()
        # Cross-check exact live Safari window title via mac-ax-ctl apps (fail-closed if live list is empty).
        ap = subprocess.run([AX_CTL, "apps"], capture_output=True, text=True, timeout=10)
        live_titles: list[str] = []
        if ap.returncode == 0:
            for a in json.loads(ap.stdout):
                if a.get("name") == "Safari":
                    live_titles = [str(w).strip() for w in (a.get("windows") or []) if str(w).strip()]
        gt_low = got_title.lower()
        title_ok = bool(got_title) and bool(live_titles) and any(gt_low == lt.lower() for lt in live_titles)
        env = dict(os.environ)
        env["CLIP_CTL_PASTEBOARD"] = pb_name
        cp_txt = subprocess.run([CLIP_CTL, "get", "--text"], env=env, capture_output=True, text=True, timeout=10)
        sub = pred["clip_sub"]
        txt_ok = sub.lower() in cp_txt.stdout.lower()
        html_ok = True
        if pred.get("require_html"):
            cp_html = subprocess.run([CLIP_CTL, "get", "--html"], env=env, capture_output=True, text=True, timeout=10)
            html_ok = (sub.lower() in cp_html.stdout.lower()) and ("<" in cp_html.stdout)
        return (title_ok and txt_ok and html_ok, f"safari_title_ok={title_ok} (got={got_title!r}, live={live_titles}) txt_ok={txt_ok} html_ok={html_ok}")

    if kind == "live_books_calc_cross":
        _, items = _get_books_category(pred["category_slug"])
        exp_sum = round(sum(pr for _, pr in items[: int(pred.get("top_n", 2))]), 2)
        exp_s = f"{exp_sum:.2f}"
        disp = _get_calculator_display()
        calc_ok = _num_matches_exact(disp, exp_s)
        p = sandbox / pred["rel_path"]
        ftxt = p.read_text(encoding="utf-8", errors="replace") if p.exists() else ""
        file_ok = p.exists() and _num_matches_exact(ftxt, exp_s)
        return (calc_ok and file_ok, f"books+calc sum={exp_s} calc_ok={calc_ok} (disp={disp!r}) file_ok={file_ok}")

    if kind == "live_github_textedit_cross":
        ver = _http_get("https://raw.githubusercontent.com/joelhagvall/mac-use/main/VERSION").strip()
        val = _get_textedit_value()
        ok = (ver in val) and ("RELEASED" in val)
        return ok, f"TextEdit live AX has VERSION={ver!r} and RELEASED: {ok}"

    if kind == "live_textedit_todomvc_cross":
        nonce = ctx.get("secret_nonce", "")
        p = sandbox / pred["rel_path"]
        file_ok = p.exists() and bool(nonce) and (nonce in p.read_text(encoding="utf-8", errors="replace"))
        ok_ev, raw = _chrome_eval(cport, "localStorage.getItem('react-todos') || '[]'")
        todos = [x for x in (json.loads(raw) if ok_ev else []) if isinstance(x, dict)]
        has_rel_done = any(f"Release {nonce}" in str(x.get("title", "")) and bool(x.get("completed")) for x in todos)
        has_tag_open = any(f"Tag {nonce}" in str(x.get("title", "")) and not bool(x.get("completed")) for x in todos)
        return (file_ok and has_rel_done and has_tag_open, f"nonce={nonce!r} file_ok={file_ok} rel_done={has_rel_done} tag_open={has_tag_open}")

    if kind == "live_preview_todomvc_cross":
        tok = ctx.get("preview_token", "")
        p = sandbox / pred["rel_path"]
        file_ok = p.exists() and bool(tok) and (tok in p.read_text(encoding="utf-8", errors="replace"))
        ok_ev, raw = _chrome_eval(cport, "localStorage.getItem('react-todos') || '[]'")
        todo_ok = ok_ev and bool(tok) and (tok in raw)
        return (file_ok and todo_ok, f"preview_tok={tok!r} file_ok={file_ok} todomvc_ok={todo_ok}")

    if kind == "live_pypi_cross_clip":
        pkg = pred["pkg"]
        ver = str(json.loads(_http_get(f"https://pypi.org/pypi/{pkg}/json"))["info"]["version"])
        want = f"{pkg}=={ver}"
        p = sandbox / pred["rel_path"]
        file_ok = p.exists() and (want in p.read_text(encoding="utf-8", errors="replace"))
        env = dict(os.environ)
        env["CLIP_CTL_PASTEBOARD"] = pb_name
        cp = subprocess.run([CLIP_CTL, "get", "--text"], env=env, capture_output=True, text=True, timeout=10)
        clip_ok = want in cp.stdout
        return (file_ok and clip_ok, f"{want!r} file_ok={file_ok} clip_ok={clip_ok} (clip={cp.stdout[:60]!r})")

    return False, f"unknown predicate {kind!r}"


def verify_task(task: dict[str, Any], ctx: dict[str, Any]) -> tuple[bool, list[str]]:
    preds = task.get("verify", [])
    if not preds:
        return False, ["FAIL: empty verify list"]
    all_ok = True
    details: list[str] = []
    for pr in preds:
        try:
            ok, msg = check_predicate(pr, ctx)
        except Exception as e:
            err_txt = str(e).replace(str(Path.home()), "~")
            ok, msg = False, f"verifier error on {pr.get('type')}: {type(e).__name__}: {err_txt}"
        details.append(("PASS: " if ok else "FAIL: ") + msg)
        if not ok:
            all_ok = False
    return all_ok, details
