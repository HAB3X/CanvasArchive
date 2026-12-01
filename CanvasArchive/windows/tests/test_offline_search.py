import json
import shutil
import subprocess
from pathlib import Path

import pytest

from canvasarchive.exporter import StaticSiteExporter
from tests.test_engine import build

JS = Path(__file__).resolve().parents[1] / "canvasarchive" / "static" / "search.js"


def test_site_gets_an_offline_search_page(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    page = (layout.root / "search.html").read_text(encoding="utf-8")
    assert 'id="q"' in page and "assets/search-data.js" in page and "assets/search.js" in page
    assert 'href="search.html"' in layout.index_html.read_text(encoding="utf-8")
    raw = (layout.shared_assets_dir / "search-data.js").read_text(encoding="utf-8")
    assert raw.startswith("window.CANVAS_ARCHIVE_SEARCH=")
    docs = json.loads(raw[len("window.CANVAS_ARCHIVE_SEARCH="):-1].replace("<\\/", "</"))
    titles = {d["t"] for d in docs}
    assert "Assignment 1: Essay" in titles and "Midterm quiz" in titles
    essay = next(d for d in docs if d["t"] == "Assignment 1: Essay")
    assert essay["c"] == "Intro to Economics" and essay["p"].endswith("assignments/50.html")
    assert "essay" in essay["b"].lower()


def test_indexed_text_cannot_break_out_of_the_script_tag(tmp_path):
    fake, engine, layout, store, index = build(tmp_path)
    engine.run(course_ids=[7])
    index.upsert(7, "page", "evil", "Evil", "x </script><script>alert(1)</script> y", "pages/evil.html")
    StaticSiteExporter(store, layout).export()
    raw = (layout.shared_assets_dir / "search-data.js").read_text(encoding="utf-8")
    assert "</script" not in raw.lower()


@pytest.mark.skipif(shutil.which("node") is None, reason="node not installed")
def test_search_function_ranks_and_snippets(tmp_path):
    script = tmp_path / "t.js"
    script.write_text(f"""
const s = require({json.dumps(str(JS))});
const docs = [
  {{t: "Week 1 reading", k: "page", c: "ECON", p: "a.html", b: "supply and demand curves explained"}},
  {{t: "Demand", k: "page", c: "ECON", p: "b.html", b: "short"}},
  {{t: "Unrelated", k: "page", c: "ECON", p: "c.html", b: "nothing here"}},
];
const r = s.search(docs, "demand");
console.log(JSON.stringify(r.map(x => [x.title, x.score])));
console.log(JSON.stringify(s.search(docs, "supply demand").map(x => x.title)));
console.log(JSON.stringify(s.search(docs, "zzz")));
console.log(s.search(docs, "curves")[0].snippet);
""", encoding="utf-8")
    out = subprocess.run(["node", str(script)], capture_output=True, text=True, check=True).stdout.split("\n")
    assert json.loads(out[0]) == [["Demand", 10], ["Week 1 reading", 1]]       # title hit outranks body
    assert json.loads(out[1]) == ["Week 1 reading"]                             # all terms must match
    assert json.loads(out[2]) == [] and "curves" in out[3]


def test_offline_search_works_in_a_folder_whose_name_has_url_characters(tmp_path):
    """The search index was opened as `file:<path>?mode=ro`: a Windows path or a
    folder named like "Uni #1" broke that address and the whole export failed."""
    fake, engine, layout, store, index = build(tmp_path / "Uni #1 ?50%")
    engine.run(course_ids=[7])
    StaticSiteExporter(store, layout).export()
    assert "Midterm quiz" in (layout.shared_assets_dir / "search-data.js").read_text(encoding="utf-8")
