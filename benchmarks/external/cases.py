"""One fixed first-attempt sample. Live cases are separate from the two upstream suites."""
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "build" / "external"
REVISIONS = {"miniwob": "9817e4c9618092f2db8962e13690ed718d3f4db8",
             "webgames": "309866f64642b864414ca2c7ff956e59e01d3317"}
HTML = ROOT / "miniwob/miniwob/html"
DIST = ROOT / "webgames/webgames/dist"
DATA = ROOT / "webgames/evals/browseruse_webgames/webgames_tasks.jsonl"
# Exceptions to the default 10 s in the pinned MiniWoB++ task files. Audit only.
TIMERS = {"choose-date-easy": 20000, "click-checkboxes-large": 20000, "number-checkboxes": 30000,
          "text-transform": 15000, "visual-addition": 15000}
MINI = """choose-date-easy choose-list click-button click-button-sequence click-checkboxes
click-checkboxes-large click-collapsible click-color click-dialog click-dialog-2 click-link
click-menu click-option click-shape click-tab count-shape drag-box drag-items drag-sort-numbers
enter-text enter-text-dynamic focus-text grid-coordinate identify-shape navigate-tree
number-checkboxes read-table simple-arithmetic text-transform use-slider use-spinner visual-addition""".split()
GAMES = """date buttons click-cubed patience slider-symphony emoji-remember bullseye wolf-goat-cabbage
towers-of-hanoi color-harmony canvas-catch text-mirror button-hold key-combo scroll-vertical
scroll-horizontal webgl-text menu-navigator chart-read chart-transcribe pixel-copy iframe-nest
calendar-comprehension click-pixel""".split()


def sources():
    for name, revision in REVISIONS.items():
        def git(*args):
            return subprocess.check_output(["git", "-C", ROOT/name, *args], text=True).strip()
        if git("rev-parse", "HEAD") != revision or git("status", "--porcelain", "--untracked-files=no"):
            raise ValueError(f"Expected clean upstream checkout of {name} at {revision}")
    registered = (HTML.parent / "registration.py").read_text()
    for name in MINI:
        if f'miniwob/{name}-v' not in registered or not (HTML / "miniwob" / (name+".html")).exists():
            raise ValueError(f"Missing MiniWoB++ environment {name}")
    answers = {r["id"]: r["password"] for r in map(json.loads, DATA.read_text().splitlines()) if r["id"] in GAMES}
    js = "".join(p.read_text() for p in (DIST/"assets").glob("*.js"))
    for name in GAMES:
        if not answers.get(name) or answers[name] not in js:
            raise ValueError(f"Missing WebGames fixture {name}")
    return answers
