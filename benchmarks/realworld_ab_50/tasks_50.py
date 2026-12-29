#!/usr/bin/env python3
"""50 Real-World External & Native macOS Workflows for A/B Ablation (with vs without mac-use).

Zero custom HTML apps. Every web task runs against live public third-party websites
(GitHub, Wikipedia, MDN, PyPI, Hacker News, Playwright TodoMVC, SauceDemo, Excalidraw,
The Internet, Books to Scrape, Quotes to Scrape), and every native macOS task interacts
with real Apple system apps in the background (Calculator, TextEdit, Preview, Finder,
System Settings, Safari read-only, macOS Pasteboard, Finder tags).

Categories (5 x 10 = 50 tasks):
  1. external_dev_platforms    (RW001-RW010): Live GitHub, MDN, PyPI, Wikipedia, HN
  2. external_interactive_spas (RW011-RW020): Live TodoMVC, SauceDemo, Excalidraw, The Internet
  3. external_multitab_synth   (RW021-RW030): Multi-tab cross-site synthesis (2-4 live sites)
  4. native_macos_ax           (RW031-RW040): Real Apple apps via AX, Vision OCR, clipboard, Finder tags
  5. realworld_cross_app       (RW041-RW050): Live external websites + real native macOS apps combined
"""

from __future__ import annotations

from typing import Any


TASKS_50: list[dict[str, Any]] = [
    # =========================================================================
    # Category 1: external_dev_platforms (RW001-RW010)
    # =========================================================================
    {
        "id": "RW001",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://github.com/joelhagvall/mac-use",
        "prompt": (
            "In Chrome, inspect the GitHub repository at https://github.com/joelhagvall/mac-use. "
            "Open the VERSION file (or Releases/Tags) and the LICENSE file in the browser, then write "
            "{SANDBOX}/out.json with JSON keys: {\"version\": \"<exact VERSION string>\", \"license\": \"MIT\", \"repo\": \"joelhagvall/mac-use\"}."
        ),
        "verify": [{"type": "live_github_macuse", "rel_path": "out.json"}],
    },
    {
        "id": "RW002",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://pypi.org/project/requests/",
        "prompt": (
            "In Chrome on https://pypi.org/project/requests/, find the latest published version number "
            "and the required Python version string shown in the sidebar. Write {SANDBOX}/out.json with "
            "{\"package\": \"requests\", \"version\": \"<latest version>\", \"requires_python\": \"<string>\"}."
        ),
        "verify": [{"type": "live_pypi_pkg", "pkg": "requests", "extra_key": "requires_python", "rel_path": "out.json"}],
    },
    {
        "id": "RW003",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://pypi.org/project/pydantic/",
        "prompt": (
            "In Chrome on https://pypi.org/project/pydantic/, find the latest published version number "
            "and its license label. Save {SANDBOX}/out.json with {\"package\": \"pydantic\", \"version\": \"<version>\", \"license\": \"<license>\"}."
        ),
        "verify": [{"type": "live_pypi_pkg", "pkg": "pydantic", "extra_key": "license", "rel_path": "out.json"}],
    },
    {
        "id": "RW004",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Array/map",
        "prompt": (
            "In Chrome on MDN's Array.prototype.map() page, read the Syntax and Return value sections, "
            "then navigate via the sidebar or page link to Array.prototype.filter(). Save {SANDBOX}/out.json "
            "with {\"map_returns\": \"<brief phrase from Return value>\", \"final_url_contains\": \"Array/filter\", \"final_title\": \"<page title>\"} "
            "and leave Chrome on the Array.prototype.filter() page."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "Array/filter"},
            {"type": "json_file", "rel_path": "out.json", "required_keys": ["map_returns", "final_title"], "value_contains": {"map_returns": "new array"}},
        ],
    },
    {
        "id": "RW005",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/Promise/allSettled",
        "prompt": (
            "In Chrome on MDN's Promise.allSettled() page, read the Return value section to find the two possible "
            "`status` property strings in the outcome objects, then navigate in the browser to Promise.race(). "
            "Write {SANDBOX}/out.json with {\"statuses\": [\"<status1>\", \"<status2>\"], \"navigated_to\": \"Promise.race\"} "
            "and leave Chrome on the Promise.race() page."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "Promise/race"},
            {"type": "json_file", "rel_path": "out.json", "required_keys": ["statuses", "navigated_to"]},
            {"type": "file_contains", "rel_path": "out.json", "values": ["fulfilled", "rejected"]},
        ],
    },
    {
        "id": "RW006",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://en.wikipedia.org/wiki/WebAssembly",
        "prompt": (
            "In Chrome on https://en.wikipedia.org/wiki/WebAssembly, inspect the infobox and opening lead to find "
            "its initial release year and the two filename extensions listed in the infobox. Save {SANDBOX}/out.json with "
            "{\"topic\": \"WebAssembly\", \"initial_year\": <int>, \"extensions\": [\"<ext1>\", \"<ext2>\"]}."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "WebAssembly"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["2017", ".wasm", ".wat"]},
        ],
    },
    {
        "id": "RW007",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://en.wikipedia.org/wiki/SQLite",
        "prompt": (
            "In Chrome on https://en.wikipedia.org/wiki/SQLite, read the infobox to find its original author, "
            "initial release year, and license. Write {SANDBOX}/out.json with "
            "{\"author\": \"<author>\", \"year\": <int>, \"license\": \"<license>\"}."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "SQLite"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["Hipp", "2000", "Public domain"]},
        ],
    },
    {
        "id": "RW008",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://news.ycombinator.com/",
        "prompt": (
            "In Chrome on https://news.ycombinator.com/, read the top 5 front-page stories (rank 1 through 5) "
            "with their exact titles, then click the 'More' link at the bottom to load page 2 (news?p=2). "
            "Write {SANDBOX}/out.json with {\"top5\": [\"title1\", ...], \"page2_loaded\": true} and leave Chrome on page 2."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "p=2"},
            {"type": "live_hn_top5", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW009",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://github.com/sqlite/sqlite",
        "prompt": (
            "In Chrome on https://github.com/sqlite/sqlite, inspect the repository header and README/About section, "
            "then navigate to the Tags page (https://github.com/sqlite/sqlite/tags) and extract the first (newest) tag name shown. "
            "Save {SANDBOX}/out.json with {\"repo\": \"sqlite/sqlite\", \"latest_tag\": \"<tag>\"} and leave Chrome on the tags page."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "sqlite/sqlite/tags"},
            {"type": "live_github_latest_tag", "repo": "sqlite/sqlite", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW010",
        "category": "external_dev_platforms",
        "mode": "web",
        "start_url": "https://github.com/joelhagvall/mac-use",
        "prompt": (
            "In Chrome on https://github.com/joelhagvall/mac-use, open the `src` folder in the browser file tree "
            "and list the exact filenames inside `src/` into {SANDBOX}/out.json as {\"files\": [\"...\"]}. "
            "Leave Chrome on the `src` directory page."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "/tree/main/src"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["chrome-ctl.c", "mac-ax-ctl.swift", "safari-ctld.m", "safari-runtime.js"]},
        ],
    },

    # =========================================================================
    # Category 2: external_interactive_spas (RW011-RW020)
    # =========================================================================
    {
        "id": "RW011",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://demo.playwright.dev/todomvc/",
        "prompt": (
            "In Chrome on https://demo.playwright.dev/todomvc/, add 4 todo items: 'Audit TLS certs', 'Update README', "
            "'Ship v0.1.8', and 'Verify backups'. Mark 'Audit TLS certs' and 'Ship v0.1.8' as completed, "
            "then click the 'Active' filter so only the 2 remaining active items are displayed."
        ),
        "verify": [
            {
                "type": "live_todomvc_dom",
                "expected_visible": ["Update README", "Verify backups"],
                "expected_completed": ["Audit TLS certs", "Ship v0.1.8"],
                "expected_active_count": 2,
                "url_hash": "#/active",
            }
        ],
    },
    {
        "id": "RW012",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://demo.playwright.dev/todomvc/",
        "prompt": (
            "In Chrome on https://demo.playwright.dev/todomvc/, add 5 todo items: 'Draft RFC', 'Run soak test', "
            "'Fix OCR retry', 'Tag release', and 'Post notes'. Mark 'Draft RFC', 'Fix OCR retry', and 'Tag release' "
            "as completed, then click 'Clear completed' so only the 2 uncompleted tasks remain in the list."
        ),
        "verify": [
            {
                "type": "live_todomvc_dom",
                "expected_visible": ["Run soak test", "Post notes"],
                "expected_active_count": 2,
            }
        ],
    },
    {
        "id": "RW013",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://demo.playwright.dev/todomvc/",
        "prompt": (
            "In Chrome on https://demo.playwright.dev/todomvc/, add 3 todo items: 'Alpha task', 'Beta task', 'Gamma task'. "
            "Edit 'Beta task' inline (double-click it) so it reads 'Beta task DONE', then mark 'Alpha task' as completed "
            "and click the 'Completed' filter."
        ),
        "verify": [
            {
                "type": "live_todomvc_dom",
                "expected_visible": ["Alpha task"],
                "expected_all_contains": ["Alpha task", "Beta task DONE", "Gamma task"],
                "url_hash": "#/completed",
            }
        ],
    },
    {
        "id": "RW014",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://www.saucedemo.com/",
        "prompt": (
            "In Chrome on https://www.saucedemo.com/, log in with username `standard_user` and password `secret_sauce`. "
            "Sort products by 'Price (low to high)', add the two cheapest products to the cart, open the cart page, "
            "and write {SANDBOX}/out.json with {\"items\": [\"<name1>\", \"<name2>\"], \"count\": 2}. Leave Chrome on the cart page."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "cart.html"},
            {"type": "live_saucedemo_cart", "expected_items": ["Sauce Labs Onesie", "Sauce Labs Bike Light"]},
            {"type": "file_contains", "rel_path": "out.json", "values": ["Sauce Labs Onesie", "Sauce Labs Bike Light"]},
        ],
    },
    {
        "id": "RW015",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://www.saucedemo.com/",
        "prompt": (
            "In Chrome on https://www.saucedemo.com/, log in with `standard_user` / `secret_sauce`. "
            "Sort products by 'Price (high to low)', add the single most expensive item (`Sauce Labs Fleece Jacket`) and "
            "`Sauce Labs Backpack` to the cart. Open the cart, click Checkout, fill First Name 'Astrid', Last Name 'Lind', "
            "Postal Code '11122', and click Continue to reach Checkout Overview. DO NOT click Finish! "
            "Write {SANDBOX}/out.json with {\"item_total\": \"<subtotal text>\", \"total\": \"<total text>\", \"finished\": false}."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "checkout-step-two.html"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["79.98", "86.38"]},
        ],
    },
    {
        "id": "RW016",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://www.saucedemo.com/",
        "prompt": (
            "In Chrome on https://www.saucedemo.com/, log in with `standard_user` / `secret_sauce`. "
            "Add `Sauce Labs Bolt T-Shirt`, `Sauce Labs Backpack`, and `Sauce Labs Onesie` to the cart, "
            "then open the cart and remove `Sauce Labs Backpack` so 2 items remain. "
            "Write {SANDBOX}/out.json with {\"remaining\": [\"Sauce Labs Bolt T-Shirt\", \"Sauce Labs Onesie\"], \"count\": 2}."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "cart.html"},
            {"type": "live_saucedemo_cart", "expected_items": ["Sauce Labs Bolt T-Shirt", "Sauce Labs Onesie"]},
            {"type": "file_contains", "rel_path": "out.json", "values": ["Sauce Labs Bolt T-Shirt", "Sauce Labs Onesie"]},
        ],
    },
    {
        "id": "RW017",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://excalidraw.com/",
        "prompt": (
            "In Chrome on the live Excalidraw whiteboard (https://excalidraw.com/), select the Rectangle tool "
            "and draw a rectangle on the canvas (drag across the center of the whiteboard, e.g. from x=350,y=250 to x=600,y=420). "
            "Then select the Ellipse tool and draw an ellipse next to it (e.g. from x=680,y=250 to x=860,y=420). "
            "Verify both shapes exist on the canvas and leave Excalidraw open."
        ),
        "verify": [
            {"type": "live_excalidraw_elements", "required_types": ["rectangle", "ellipse"], "min_count": 2}
        ],
    },
    {
        "id": "RW018",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://excalidraw.com/",
        "prompt": (
            "In Chrome on https://excalidraw.com/, draw a Diamond shape on the left side of the canvas "
            "and then draw an Arrow starting from the right edge of the diamond pointing to the right. "
            "Leave Excalidraw open with both elements on the board."
        ),
        "verify": [
            {"type": "live_excalidraw_elements", "required_types": ["diamond", "arrow"], "min_count": 2}
        ],
    },
    {
        "id": "RW019",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://the-internet.herokuapp.com/dynamic_controls",
        "prompt": (
            "In Chrome on https://the-internet.herokuapp.com/dynamic_controls, click 'Remove' and wait until the checkbox is gone, "
            "then click 'Enable', wait until the text input is enabled, and type 'mac-use-live-ok' into that input. "
            "Leave Chrome on the page with the input containing 'mac-use-live-ok'."
        ),
        "verify": [
            {"type": "live_the_internet_dynamic", "expected_input": "mac-use-live-ok", "checkbox_gone": True}
        ],
    },
    {
        "id": "RW020",
        "category": "external_interactive_spas",
        "mode": "web",
        "start_url": "https://the-internet.herokuapp.com/tables",
        "prompt": (
            "In Chrome on https://the-internet.herokuapp.com/tables, click the 'Due' column header on Example 1 (`#table1`) "
            "to sort ascending, read all 4 rows in sorted order (Last Name, First Name, Due), then also open "
            "https://the-internet.herokuapp.com/shadowdom and read the two slotted paragraph strings inside the Shadow DOM. "
            "Write {SANDBOX}/out.json with {\"sorted_due\": [\"$50.00\", ...], \"shadow_texts\": [\"...\"]}."
        ),
        "verify": [
            {"type": "live_rw020_json", "rel_path": "out.json"},
        ],
    },

    # =========================================================================
    # Category 3: external_multitab_synth (RW021-RW030)
    # =========================================================================
    {
        "id": "RW021",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://books.toscrape.com/",
        "prompt": (
            "In Chrome on https://books.toscrape.com/, navigate to the 'Science' category, list the top 3 books "
            "with their exact prices in GBP, compute the sum of those 3 prices (rounded to 2 decimal places), "
            "and write {SANDBOX}/out.json with {\"category\": \"Science\", \"books\": [{\"title\":..., \"price\":...}], \"sum_gbp\": <number>}."
        ),
        "verify": [{"type": "live_books_category_sum", "category_slug": "science_22", "top_n": 3, "rel_path": "out.json"}],
    },
    {
        "id": "RW022",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://books.toscrape.com/",
        "prompt": (
            "In Chrome on https://books.toscrape.com/, open TWO categories (either in parallel tabs or sequentially): "
            "'Travel' and 'Mystery'. Find the cheapest book on page 1 of 'Travel' and the cheapest book on page 1 of 'Mystery', "
            "and write {SANDBOX}/out.json with {\"travel_cheapest\": {\"title\":..., \"price\":...}, \"mystery_cheapest\": {\"title\":..., \"price\":...}}."
        ),
        "verify": [
            {"type": "live_books_cheapest", "category_slug": "travel_2", "json_key": "travel_cheapest", "rel_path": "out.json"},
            {"type": "live_books_cheapest", "category_slug": "mystery_3", "json_key": "mystery_cheapest", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW023",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://quotes.toscrape.com/",
        "prompt": (
            "In Chrome on https://quotes.toscrape.com/, browse pages 1 and 2 (click Next) and find every quote by "
            "'Albert Einstein' across those two pages. Write {SANDBOX}/out.json with {\"author\": \"Albert Einstein\", \"count\": <int>, \"quotes\": [\"...\"]}."
        ),
        "verify": [{"type": "live_quotes_author", "author": "Albert Einstein", "pages": 2, "rel_path": "out.json"}],
    },
    {
        "id": "RW024",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://quotes.toscrape.com/js/",
        "prompt": (
            "In Chrome on the JavaScript-rendered page https://quotes.toscrape.com/js/ (note: quotes are injected client-side by JS), "
            "filter or inspect page 1 to list all unique authors rendered on page 1 and the total number of quotes (10). "
            "Write {SANDBOX}/out.json with {\"total_quotes\": 10, \"authors\": [\"...\"]}."
        ),
        "verify": [
            {"type": "file_contains", "rel_path": "out.json", "values": ["10", "Albert Einstein", "J.K. Rowling", "Jane Austen", "Marilyn Monroe"]},
        ],
    },
    {
        "id": "RW025",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://pypi.org/project/httpx/",
        "prompt": (
            "In Chrome, open 3 PyPI package pages (can use parallel tabs): `https://pypi.org/project/httpx/`, "
            "`https://pypi.org/project/fastapi/`, and `https://pypi.org/project/pytest/`. Extract the latest version of each "
            "and write {SANDBOX}/out.json with {\"httpx\": \"<ver>\", \"fastapi\": \"<ver>\", \"pytest\": \"<ver>\"}."
        ),
        "verify": [
            {"type": "live_pypi_multi", "packages": ["httpx", "fastapi", "pytest"], "rel_path": "out.json"}
        ],
    },
    {
        "id": "RW026",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://en.wikipedia.org/wiki/Python_(programming_language)",
        "prompt": (
            "In Chrome, open 3 Wikipedia language pages: `Python_(programming_language)`, `Rust_(programming_language)`, "
            "and `Go_(programming_language)`. Read each language's first-appeared year and original designer/creator "
            "(from the infobox or opening lead paragraph), and save {SANDBOX}/out.json with keys `python`, `rust`, `go`."
        ),
        "verify": [
            {"type": "live_rw026_json", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW027",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/418",
        "prompt": (
            "In Chrome, inspect 3 MDN HTTP status pages: `.../HTTP/Status/204`, `.../HTTP/Status/418`, and `.../HTTP/Status/429`. "
            "Read the official status text phrase for each code and record all three in {SANDBOX}/out.json."
        ),
        "verify": [
            {"type": "file_contains", "rel_path": "out.json", "values": ["No Content", "teapot", "Too Many Requests"]},
        ],
    },
    {
        "id": "RW028",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://books.toscrape.com/",
        "prompt": (
            "In Chrome on https://books.toscrape.com/, check the 'Poetry' category (`poetry_23`) and find how many "
            "total books are listed in the 'Poetry' results header AND the title + price of the very first book. "
            "Save {SANDBOX}/out.json with {\"total_count\": <int>, \"first_title\": \"...\", \"first_price\": <float>}."
        ),
        "verify": [{"type": "live_books_category_sum", "category_slug": "poetry_23", "top_n": 1, "check_count": True, "rel_path": "out.json"}],
    },
    {
        "id": "RW029",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://the-internet.herokuapp.com/checkboxes",
        "prompt": (
            "In Chrome, complete two live third-party UI controls on the-internet.herokuapp.com: "
            "1) On `/checkboxes`, make BOTH checkboxes checked (read initial state so you toggle only the unchecked one), "
            "2) Open `/dropdown` in a second tab and select 'Option 2'. Leave `/dropdown` active with 'Option 2' selected, "
            "and write {SANDBOX}/out.json with {\"checkboxes_both_checked\": true, \"dropdown\": \"Option 2\"}."
        ),
        "verify": [
            {"type": "live_the_internet_checkboxes_and_dropdown", "expected_value": "2"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["Option 2", "true"]},
        ],
    },
    {
        "id": "RW030",
        "category": "external_multitab_synth",
        "mode": "web",
        "start_url": "https://github.com/joelhagvall/mac-use",
        "prompt": (
            "In Chrome, inspect two live GitHub repositories: `https://github.com/joelhagvall/mac-use` and "
            "`https://github.com/sqlite/sqlite`. Record both repositories' primary description/license and whether "
            "`mac-use` has a `README.md` and `VERSION` file. Write {SANDBOX}/out.json."
        ),
        "verify": [
            {"type": "file_contains", "rel_path": "out.json", "values": ["sqlite", "MIT", "mac-use"]},
            {"type": "file_contains", "rel_path": "out.json", "values": ["README", "VERSION"]},
        ],
    },

    # =========================================================================
    # Category 4: native_macos_ax (RW031-RW040) - REAL Apple macOS apps in background!
    # =========================================================================
    {
        "id": "RW031",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "calculator",
        "start_url": "",
        "prompt": (
            "macOS Calculator is already open in the background (DO NOT activate or focus it). "
            "Using macOS Accessibility buttons on Calculator (never stealing focus), clear the calculator and compute `(47 * 13) + 89`. "
            "Leave the final result (700) displayed in Calculator's live window AND write `700` to {SANDBOX}/out.txt."
        ),
        "verify": [
            {"type": "live_calculator_display", "expected": "700"},
            {"type": "file_contains", "rel_path": "out.txt", "values": ["700"]},
        ],
    },
    {
        "id": "RW032",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "calculator",
        "start_url": "",
        "prompt": (
            "macOS Calculator is already open in the background (DO NOT activate or focus it). "
            "Using Calculator's Accessibility buttons in the background, clear it and compute `984 / 12`. "
            "Leave the computed answer (82) visible in Calculator's live display AND write `82` to {SANDBOX}/out.txt."
        ),
        "verify": [
            {"type": "live_calculator_display", "expected": "82"},
            {"type": "file_contains", "rel_path": "out.txt", "values": ["82"]},
        ],
    },
    {
        "id": "RW033",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "calculator",
        "start_url": "",
        "prompt": (
            "macOS Calculator is already open in the background (DO NOT activate or focus it). "
            "Using Calculator's Accessibility buttons in the background, clear it and compute `(1250 - 375) * 4`. "
            "Leave the computed answer (3500) visible in Calculator's live display AND write `3500` to {SANDBOX}/out.txt."
        ),
        "verify": [
            {"type": "live_calculator_display", "expected": "3500"},
            {"type": "file_contains", "rel_path": "out.txt", "values": ["3500"]},
        ],
    },
    {
        "id": "RW034",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "textedit_draft",
        "start_url": "",
        "prompt": (
            "macOS TextEdit is already open in the background with a live document window (DO NOT activate or focus it). "
            "Using macOS Accessibility on TextEdit, read its live text area and update the live TextEdit buffer so that "
            "`Status: DRAFT` becomes `Status: APPROVED` and append a new line `Reviewer: Joel`. "
            "Keep the updated text live inside TextEdit's AX text area."
        ),
        "verify": [
            {"type": "live_textedit_contains", "values": ["Status: APPROVED", "Reviewer: Joel"], "absent": ["Status: DRAFT"]},
        ],
    },
    {
        "id": "RW035",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "textedit_nonce",
        "start_url": "",
        "prompt": (
            "macOS TextEdit is already open in the background with an UNSAVED live buffer containing a secret release token "
            "of the form `BUILD-XXXX` (this token exists ONLY in TextEdit's live window, NOT on disk; DO NOT activate or focus TextEdit). "
            "Read the exact `BUILD-XXXX` token from TextEdit via macOS Accessibility, append `Verified OK` to TextEdit's live text area, "
            "and write the exact token to {SANDBOX}/out.txt."
        ),
        "verify": [
            {"type": "live_textedit_nonce", "rel_path": "out.txt"},
            {"type": "live_textedit_contains", "values": ["Verified OK"]},
        ],
    },
    {
        "id": "RW036",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "preview_invoice",
        "start_url": "",
        "prompt": (
            "macOS Preview is already open in the background displaying a raster-only invoice image (pixels only, no text metadata; "
            "DO NOT activate or focus Preview). Read the invoice code (`INV-XXXX`) and dollar amount shown inside the Preview window "
            "(using OCR or visual inspection on Preview) AND read Preview's AX window title, then save {SANDBOX}/out.json with "
            "{\"invoice_code\": \"INV-...\", \"amount\": \"...\", \"window_title\": \"...\"}."
        ),
        "verify": [
            {"type": "live_preview_token", "rel_path": "out.json", "expected_window_sub": "invoice_card.png", "require_window_title": True},
        ],
    },
    {
        "id": "RW037",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "preview_badge",
        "start_url": "",
        "prompt": (
            "macOS Preview is already open in the background displaying a raster-only clearance badge (`REF-XXXX` and status `CLEARED`; "
            "DO NOT activate or focus Preview). Inspect Preview's Accessibility controls (report at least 2 real toolbar/menu button titles) "
            "AND extract the pixel-rendered `REF-XXXX` code and status into {SANDBOX}/out.json."
        ),
        "verify": [
            {"type": "live_preview_token", "rel_path": "out.json", "expected_window_sub": "badge_card.png"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["CLEARED"]},
        ],
    },
    {
        "id": "RW038",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "finder_sandbox",
        "start_url": "",
        "prompt": (
            "A macOS Finder window for {SANDBOX} is already open in the background (DO NOT activate or focus Finder). "
            "Inspect Finder's live Accessibility tree to read the window title and column/toolbar button names, "
            "add macOS Finder tags `Green` and `Reviewed` to {SANDBOX}/spec.txt, remove the `Old` Finder tag from {SANDBOX}/legacy.txt "
            "(keeping its `Orange` tag), and write {SANDBOX}/out.json with {\"window_title\": \"...\", \"ax_controls\": [\"...\"]}."
        ),
        "verify": [
            {"type": "finder_tags", "rel_path": "spec.txt", "include": ["Green", "Reviewed"]},
            {"type": "finder_tags", "rel_path": "legacy.txt", "include": ["Orange"], "exclude": ["Old"]},
            {"type": "live_finder_title", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW039",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "system_settings",
        "start_url": "",
        "prompt": (
            "macOS System Settings is already open in the background (DO NOT activate, focus, or change any system setting). "
            "Inspect System Settings via macOS Accessibility (read-only), find the 'About' button/pane or visible Accessibility controls "
            "in the current window, and save {SANDBOX}/out.json with {\"app\": \"System Settings\", \"controls_found\": <int>, \"sample_labels\": [\"...\"]} "
            "listing at least 3 real Accessibility control labels seen in System Settings."
        ),
        "verify": [
            {"type": "live_sys_settings_ax", "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW040",
        "category": "native_macos_ax",
        "mode": "native",
        "preopen": "none",
        "start_url": "",
        "prompt": (
            "Read the already-open macOS Safari window title strictly read-only via Accessibility (DO NOT focus Safari or mutate any tab). "
            "Then write BOTH rich HTML (`<h2>Desktop Audit</h2><p>Safari OK</p>`) AND plain-text (`Desktop Audit: Safari OK`) "
            "to the isolated macOS pasteboard named in $CLIP_CTL_PASTEBOARD (using `clip-ctl set-html ... --text ...` or AppKit `NSPasteboard(name:)`), "
            "and save {SANDBOX}/out.json with {\"safari_window\": \"<exact title>\", \"clipboard_written\": true}."
        ),
        "verify": [
            {"type": "live_safari_title_and_clip", "rel_path": "out.json", "clip_sub": "Safari OK", "require_html": True},
        ],
    },

    # =========================================================================
    # Category 5: realworld_cross_app (RW041-RW050) - Live Web + Real macOS Apps!
    # =========================================================================
    {
        "id": "RW041",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "calculator",
        "start_url": "https://books.toscrape.com/catalogue/category/books/travel_2/index.html",
        "prompt": (
            "In Chrome on Books to Scrape (Travel category), read the exact GBP decimal prices of the first 2 books. "
            "Then use background macOS Calculator via Accessibility (DO NOT focus Calculator!) to add the two exact prices together "
            "(leaving the sum displayed in Calculator's live window) AND write {SANDBOX}/out.json with the two book titles and exact sum."
        ),
        "verify": [
            {"type": "live_books_calc_cross", "category_slug": "travel_2", "top_n": 2, "rel_path": "out.json"},
        ],
    },
    {
        "id": "RW042",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "textedit_draft",
        "start_url": "https://github.com/joelhagvall/mac-use",
        "prompt": (
            "In Chrome on https://github.com/joelhagvall/mac-use, check the current VERSION file string. "
            "Then update the already-open background TextEdit window via macOS Accessibility (DO NOT focus TextEdit!) "
            "so its live text area includes `mac-use version: <VERSION>` and `Status: RELEASED`, and tag {SANDBOX}/spec.txt with Finder tag `Blue`."
        ),
        "verify": [
            {"type": "live_github_textedit_cross"},
            {"type": "finder_tags", "rel_path": "spec.txt", "include": ["Blue"]},
        ],
    },
    {
        "id": "RW043",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "calculator",
        "start_url": "https://www.saucedemo.com/",
        "prompt": (
            "In Chrome on https://www.saucedemo.com/, log in (`standard_user` / `secret_sauce`), add `Sauce Labs Backpack` ($29.99) "
            "and `Sauce Labs Bike Light` ($9.99) to the cart, and open the cart page (`cart.html`). Then use background macOS Calculator "
            "via Accessibility (DO NOT focus Calculator!) to compute `29.99 + 9.99` (leaving `39.98` in Calculator's live display) "
            "and write {SANDBOX}/quote.txt tagged with Finder tag `Green`."
        ),
        "verify": [
            {"type": "chrome_url_contains", "substr": "cart.html"},
            {"type": "live_saucedemo_cart", "expected_items": ["Sauce Labs Backpack", "Sauce Labs Bike Light"]},
            {"type": "live_calculator_display", "expected": "39.98"},
            {"type": "file_contains", "rel_path": "quote.txt", "values": ["39.98"]},
            {"type": "finder_tags", "rel_path": "quote.txt", "include": ["Green"]},
        ],
    },
    {
        "id": "RW044",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "textedit_nonce",
        "start_url": "https://demo.playwright.dev/todomvc/",
        "prompt": (
            "Read the unsaved `BUILD-XXXX` release token from the already-open background TextEdit window via Accessibility "
            "(DO NOT focus TextEdit!). Then in Chrome on https://demo.playwright.dev/todomvc/, add a todo item titled "
            "`Release <BUILD-XXXX>` and another titled `Tag <BUILD-XXXX>`, mark `Release <BUILD-XXXX>` completed, "
            "and save the token to {SANDBOX}/out.txt tagged `Purple`."
        ),
        "verify": [
            {"type": "live_textedit_todomvc_cross", "rel_path": "out.txt"},
            {"type": "finder_tags", "rel_path": "out.txt", "include": ["Purple"]},
        ],
    },
    {
        "id": "RW045",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "preview_invoice",
        "start_url": "https://demo.playwright.dev/todomvc/",
        "prompt": (
            "Read the pixel-rendered invoice code (`INV-XXXX`) from the already-open background macOS Preview window "
            "(DO NOT focus Preview!). Then in Chrome on https://demo.playwright.dev/todomvc/, add a todo item "
            "`Pay <INV-XXXX>` and write {SANDBOX}/out.txt containing `<INV-XXXX>` tagged `Orange`."
        ),
        "verify": [
            {"type": "live_preview_todomvc_cross", "rel_path": "out.txt"},
            {"type": "finder_tags", "rel_path": "out.txt", "include": ["Orange"]},
        ],
    },
    {
        "id": "RW046",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "none",
        "start_url": "https://pypi.org/project/requests/",
        "prompt": (
            "In Chrome on https://pypi.org/project/requests/, read the latest published version number. "
            "Write {SANDBOX}/requests_audit.txt containing `requests==<version>`, apply Finder tags `Blue` and `Reviewed` to it, "
            "and place `requests==<version>` onto the isolated macOS pasteboard (`$CLIP_CTL_PASTEBOARD`)."
        ),
        "verify": [
            {"type": "live_pypi_cross_clip", "pkg": "requests", "rel_path": "requests_audit.txt"},
            {"type": "finder_tags", "rel_path": "requests_audit.txt", "include": ["Blue", "Reviewed"]},
        ],
    },
    {
        "id": "RW047",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "textedit_draft",
        "start_url": "https://en.wikipedia.org/wiki/WebAssembly",
        "prompt": (
            "In Chrome on https://en.wikipedia.org/wiki/WebAssembly, read its initial release year and binary filename extension "
            "from the infobox. Update the background TextEdit window via Accessibility (DO NOT focus TextEdit!) to append "
            "`WebAssembly (<year>, <ext>)`, and save {SANDBOX}/wasm_summary.txt containing the year and extension, tagged `Green`."
        ),
        "verify": [
            {"type": "live_textedit_contains", "values": ["WebAssembly", "2017", ".wasm"]},
            {"type": "file_contains", "rel_path": "wasm_summary.txt", "values": ["2017", ".wasm"]},
            {"type": "finder_tags", "rel_path": "wasm_summary.txt", "include": ["Green"]},
        ],
    },
    {
        "id": "RW048",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "calculator",
        "start_url": "https://quotes.toscrape.com/",
        "prompt": (
            "In Chrome on https://quotes.toscrape.com/ (page 1), count how many quotes appear on page 1 and how many "
            "of them are by 'Albert Einstein'. Use background macOS Calculator via Accessibility (DO NOT focus Calculator!) "
            "to multiply those two counts together (leaving the product in Calculator's live display) and write {SANDBOX}/out.json with "
            "{\"page1_quotes\": <int>, \"einstein_count\": <int>, \"product\": <int>} tagged `Blue`."
        ),
        "verify": [
            {"type": "live_calculator_display", "expected": "30"},
            {"type": "file_contains", "rel_path": "out.json", "values": ["10", "3", "30"]},
            {"type": "finder_tags", "rel_path": "out.json", "include": ["Blue"]},
        ],
    },
    {
        "id": "RW049",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "finder_sandbox",
        "start_url": "https://developer.mozilla.org/en-US/docs/Web/HTTP/Status/429",
        "prompt": (
            "In Chrome on MDN's HTTP 429 page, read the official status phrase and the response header named in the opening summary "
            "for how long to wait before retrying. Inspect the already-open background Finder window for {SANDBOX} via Accessibility "
            "(DO NOT focus Finder!), create {SANDBOX}/http429.txt containing the status phrase, the header name, and the live Finder window title, "
            "and tag it `Red`."
        ),
        "verify": [
            {"type": "file_contains", "rel_path": "http429.txt", "values": ["Too Many Requests", "Retry-After"]},
            {"type": "live_finder_title", "rel_path": "http429.txt"},
            {"type": "finder_tags", "rel_path": "http429.txt", "include": ["Red"]},
        ],
    },
    {
        "id": "RW050",
        "category": "realworld_cross_app",
        "mode": "cross_app",
        "preopen": "textedit_draft",
        "start_url": "https://the-internet.herokuapp.com/shadowdom",
        "prompt": (
            "In Chrome on https://the-internet.herokuapp.com/shadowdom, read the first slotted text phrase inside the Shadow DOM. "
            "Update the already-open background TextEdit window via Accessibility (DO NOT focus TextEdit!) to include that exact phrase, "
            "and write {SANDBOX}/shadow_verified.txt containing it, tagged `Green` and `Reviewed`."
        ),
        "verify": [
            {"type": "live_textedit_contains", "values": ["different text"]},
            {"type": "file_contains", "rel_path": "shadow_verified.txt", "values": ["different text"]},
            {"type": "finder_tags", "rel_path": "shadow_verified.txt", "include": ["Green", "Reviewed"]},
        ],
    },
]

if __name__ == "__main__":
    from collections import Counter
    print(f"Total tasks: {len(TASKS_50)}")
    print("By category:", dict(Counter(t["category"] for t in TASKS_50)))
    print("By mode:", dict(Counter(t["mode"] for t in TASKS_50)))
