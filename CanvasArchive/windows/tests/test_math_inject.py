from canvasarchive import math_inject as mi


def test_equation_image_becomes_delimited_math_and_katex_is_wired():
    html = '<p><img class="equation_image" src="/equation_images/x" data-equation-content="\\int_0^1 x^2" alt="LaTeX: other"></p>'
    r = mi.inject(html, 3)
    assert r.did_inject
    assert '<span class="math-tex">\\(\\int_0^1 x^2\\)</span>' in r.html
    assert 'href="../../../vendor/katex/katex.min.css"' in r.html
    assert [a.planned_relative_path for a in r.asset_refs] == [
        "vendor/katex/katex.min.css", "vendor/katex/katex.min.js",
        "vendor/katex/contrib/auto-render.min.js"]


def test_alt_fallback_strips_latex_prefix():
    r = mi.inject('<img class="equation_image" alt="LaTeX: x^2">', 1)
    assert "\\(x^2\\)" in r.html


def test_no_math_no_injection():
    r = mi.inject("<p>just text and a $5 price</p>", 1)
    assert not r.did_inject and r.asset_refs == []


def test_delimiters_detected_but_not_inside_code():
    assert mi.inject(r"<p>\( a+b \)</p>", 0).did_inject
    assert mi.inject(r"<p>$$ x $$</p>", 0).did_inject
    assert not mi.inject(r"<pre>\( a \)</pre>", 0).did_inject


def test_idempotent():
    once = mi.inject(r"<p>\(x\)</p>", 1).html
    again = mi.inject(once, 1)
    assert not again.did_inject and again.html == once


def test_head_insertion_variants():
    assert mi.inject(r"<html><head></head><body>\(x\)</body></html>", 0).html.index("katex") \
        < mi.inject(r"<html><head></head><body>\(x\)</body></html>", 0).html.index("<body>")
    assert mi.inject(r"<body>\(x\)</body>", 0).html.startswith("<head>")
