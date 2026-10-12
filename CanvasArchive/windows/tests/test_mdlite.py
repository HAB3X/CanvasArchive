from canvasarchive.mdlite import render


def test_blocks():
    h = render("# Title\n\nSome **bold** and `code` and *it*.\n\n- one\n- two\n\n1. a\n2. b\n\n---\n")
    assert "<h1>Title</h1>" in h and "<strong>bold</strong>" in h and "<code>code</code>" in h
    assert "<em>it</em>" in h and "<ul><li>one</li><li>two</li></ul>" in h
    assert "<ol><li>a</li><li>b</li></ol>" in h and "<hr>" in h


def test_table_and_code_fence():
    h = render("| A | B |\n|---|---|\n| 1 | `x` |\n\n```\n<b>raw</b> & more\n```\n")
    assert "<th>A</th>" in h and "<td><code>x</code></td>" in h
    assert "<pre><code>&lt;b&gt;raw&lt;/b&gt; &amp; more</code></pre>" in h


def test_html_is_escaped_and_unsafe_links_refused():
    h = render("<script>alert(1)</script> [bad](javascript:alert(1)) [ok](https://example.com)")
    assert "<script>" not in h and "&lt;script&gt;" in h
    assert 'href="javascript' not in h
    assert '<a href="https://example.com">ok</a>' in h


def test_the_real_guide_renders():
    from pathlib import Path
    md = (Path(__file__).resolve().parents[1] / "docs" / "GUIDE.md").read_text(encoding="utf-8")
    h = render(md)
    assert "<h1>CanvasArchive" in h and "<table>" in h and "canvasarchive doctor" in h
    assert "<script" not in h
