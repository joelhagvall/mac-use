"""Public, unauthenticated pages. Capture a reference before prompting the model."""
import hashlib
import json
import urllib.request
from urllib.parse import urlsplit

TASKS = {}


def add(name, url, question, *queries):
    TASKS[name] = url, (question, queries)


for pkg in ("requests", "pydantic", "numpy", "httpx"):
    add("pypi-"+pkg, f"https://pypi.org/project/{pkg}/",
        "Vilket paketnamn och vilken exakt version visas i huvudrubriken? Ge två strängar.",
        "h1.project-header__name")
for topic in ("Array/map", "Promise/allSettled", "String/replaceAll", "Object/entries"):
    add("mdn-"+topic.replace("/", "-"),
        "https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Global_Objects/"+topic,
        "Return the article's main heading and its 'last modified' date exactly as displayed.",
        "h1", "time[datetime]")
for book in (1342, 84, 11, 2701):
    add(f"gutenberg-{book}", f"https://www.gutenberg.org/ebooks/{book}",
        "From the book metadata table, return the Title and Release Date values exactly as displayed.",
        "td[itemprop=headline]", "td[itemprop=datePublished]")
for article in ("Stockholm", "WebAssembly", "SQLite", "Svalbard"):
    add("wiki-"+article, "https://en.wikipedia.org/wiki/"+article,
        "Ge de två första huvudavsnittens rubriker i artikelns brödtext, utan numrering, redigeringslänkar eller underrubriker.",
        "#mw-content-text .mw-parser-output h2")
for section in ("news", "newest", "show"):
    add("hn-"+section, "https://news.ycombinator.com/"+section,
        "Return just the titles of stories at ranks 2 and 5, in that order. Omit domains, scores and ranks.",
        ".athing .titleline > a:first-child")
add("python", "https://www.python.org/downloads/",
    "In the table of specific releases, return the first release version including Python and its exact release date.",
    "li .release-number a", "li .release-date")
add("riksbank", "https://www.riksbank.se/sv/",
    "Vilken ränta visar startsidans stora huvudruta och vilket värde visas? Ange rubriken och värdet med procenttecken.",
    ".hero-block__title", ".hero-block__preamble")
for number in (9110, 9111):
    add(f"rfc-{number}", f"https://www.rfc-editor.org/rfc/rfc{number}.html",
        "Give the exact document title and the heading of the first numbered section without its number.",
        "h1#title", "section#section-1 > h2 a.selfRef:last-child")
add("iana", "https://www.iana.org/domains/reserved",
    "Return the second and third section headings below the main heading, in order.", "h2")


def prepare(url, spec, evaluate):
    question, queries = spec
    groups = evaluate(f"""({json.dumps(queries)}).map(selector =>
          Array.from(document.querySelectorAll(selector), el => el.innerText.trim()).filter(Boolean))""")
    if len(queries) > 1:
        reference = [group[0] for group in groups]
    elif urlsplit(url).hostname == "pypi.org":
        reference = groups[0][0].split()
        name, version = reference
        package = urlsplit(url).path.split("/")[2]
        if package != name.lower():
            raise ValueError("Unexpected package")
        with urllib.request.urlopen(f"https://pypi.org/pypi/{package}/json", timeout=10) as r:
            info = json.load(r)["info"]
        if info["name"].lower() != name.lower() or info["version"] != version:
            raise ValueError("PyPI version changed")
    elif queries[0].startswith(".athing"):
        reference = [groups[0][1], groups[0][4]]
    elif queries[0] == "h2":
        reference = groups[0][1:3]
    else:
        reference = groups[0][:2]
    if len(reference) != 2 or not all(reference):
        raise ValueError("Missing reference")
    return question, reference


def digest(values):
    if not isinstance(values, list) or len(values) != 2 or not all(isinstance(s, str) and s.strip() for s in values):
        return None
    data = json.dumps([" ".join(s.split()) for s in values], ensure_ascii=False)
    return hashlib.sha256(data.encode()).hexdigest()


def verify(reference, answer):
    try:
        actual = json.loads(answer)
    except ValueError:
        actual = None
    return dict(expected=digest(reference), actual=digest(actual))
