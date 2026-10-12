from canvasarchive import html_scan as hs


def rw(html, fn):
    return hs.rewrite_attributes(html, fn)


def upper_src(tag, attr, value):
    return "NEW/" + value if attr in ("src", "href") else None


def test_untouched_bytes_are_preserved():
    html = "<P  CLASS='x'  >hi</P>\n<!-- c --><img   src=a.png   alt = \"A\" >"
    assert rw(html, lambda *a: None) == html


def test_rewrites_only_the_value():
    out = rw('<a  HREF="x.pdf" class="k">t</a>', upper_src)
    assert out == '<a  HREF="NEW/x.pdf" class="k">t</a>'


def test_unquoted_value_promoted_when_needed():
    assert rw("<img src=a.png>", lambda t, a, v: "a b.png") == '<img src="a b.png">'
    assert rw("<img src=a.png>", lambda t, a, v: "b.png") == "<img src=b.png>"


def test_entities_decoded_for_transform_and_reencoded():
    seen = []

    def fn(tag, attr, value):
        seen.append(value)
        return value + "&x=1"

    out = rw('<a href="p?a=1&amp;b=2">t</a>', fn)
    assert seen == ["p?a=1&b=2"]
    assert out == '<a href="p?a=1&amp;b=2&amp;x=1">t</a>'


def test_script_and_style_bodies_are_opaque():
    html = '<script>var s = "<img src=x>";</script><img src="y">'
    out = rw(html, lambda t, a, v: "Z")
    assert out == '<script>var s = "<img src=x>";</script><img src="Z">'


def test_gt_inside_quoted_attribute():
    out = rw('<a title="a > b" href="u">t</a>', lambda t, a, v: "V" if a == "href" else None)
    assert out == '<a title="a > b" href="V">t</a>'


def test_style_url_and_srcset():
    out = rw('<div style="background:url(\'a.png\') no-repeat, URL(b.png)">',
             lambda t, a, v: "L/" + v)
    assert out == '<div style="background:url(\'L/a.png\') no-repeat, URL(L/b.png)">'
    out = rw('<source srcset="a.png 1x, b.png 2x">', lambda t, a, v: "L/" + v)
    assert out == '<source srcset="L/a.png 1x, L/b.png 2x">'


def test_form_action_and_unknown_attrs_are_left_alone():
    html = '<form action="/post"><div data-foo="x"></div></form>'
    assert rw(html, lambda t, a, v: "BAD") == html


def test_universal_attributes():
    out = rw('<span data-api-endpoint="https://x/api/v1/files/1">t</span>', lambda t, a, v: "E")
    assert out == '<span data-api-endpoint="E">t</span>'


def test_unterminated_tag_and_lone_lt_copied_verbatim():
    assert rw("1 < 2 <img src='a", lambda t, a, v: "Z") == "1 < 2 <img src='a"


def test_scan_tags_and_element_range():
    html = "<div><div>a</div><p>b</p></div><img src='x'/>"
    tags = hs.scan_tags(html)
    assert [t.name for t in tags][:2] == ["div", "div"]
    start, end = hs.element_range(html, tags[0])
    assert html[start:end] == "<div><div>a</div><p>b</p></div>"
    img = [t for t in tags if t.name == "img"][0]
    assert img.is_self_closing and img.attr("SRC") == "x"


def test_scan_skips_script_bodies_and_comments():
    tags = hs.scan_tags("<!-- <b> --><script>if (a<b) {}</script><i>")
    assert [t.name for t in tags] == ["script", "script", "i"]


def test_element_range_without_close_falls_back():
    html = "<iframe src='x'>"
    t = hs.scan_tags(html)[0]
    assert hs.element_range(html, t) == (0, len(html))


def test_ensure_charset():
    assert hs.ensuring_utf8_charset("<html><head><title>x</title></head></html>").count("charset") == 1
    assert hs.ensuring_utf8_charset('<head><meta charset="x"></head>') == '<head><meta charset="x"></head>'
    assert hs.ensuring_utf8_charset("<p>hi</p>").startswith('<head><meta charset="utf-8">')
    once = hs.ensuring_utf8_charset("<body>x</body>")
    assert hs.ensuring_utf8_charset(once) == once


def latin1_mangled(s):
    return s.encode("utf-8").decode("latin-1")


def test_repairs_latin1_mangled():
    correct = "“2315AFE Final Exam”"
    mangled = latin1_mangled(correct)
    assert mangled != correct
    assert hs.repair_double_encoded_utf8(mangled) == correct


def test_repairs_cp1252_mangled_which_swift_missed():
    correct = "“Hello” — café"
    # browser-style cp1252: undefined bytes (0x9D in the closing quote) become C1 controls
    mangled = "".join(
        "\x9d" if b == 0x9D else bytes([b]).decode("cp1252")
        for b in correct.encode("utf-8")
    )
    assert "€" in mangled and "\x9d" in mangled
    assert hs.repair_double_encoded_utf8(mangled) == correct


def test_repair_leaves_clean_text_and_is_idempotent():
    clean = "“hello” — world café"
    assert hs.repair_double_encoded_utf8(clean) == clean
    m = latin1_mangled("café — “déjà vu” …")
    once = hs.repair_double_encoded_utf8(m)
    assert hs.repair_double_encoded_utf8(once) == once
    assert hs.repair_double_encoded_utf8("meet at the café") == "meet at the café"
