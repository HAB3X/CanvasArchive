from canvasarchive import markdown


def test_the_usual_canvas_page_parts():
    html = ('<h2>Week 1</h2><p>Read <strong>chapter 2</strong> and <em>notes</em>, then see '
            '<a href="https://example.edu/x">the site</a>.<br>Next line.</p>'
            '<ul><li>One</li><li>Two<ol><li>Sub</li></ol></li></ul>'
            '<table><tr><th>Week</th><th>Topic</th></tr><tr><td>1</td><td>Supply | demand</td></tr></table>'
            '<pre>x = 1\ny = 2</pre><script>alert(1)</script><img src="a.png" alt="Graph">')
    md = markdown.from_html(html, "Intro")
    assert md.startswith("# Intro\n\n## Week 1")
    assert "Read **chapter 2** and *notes*, then see [the site](https://example.edu/x)." in md
    assert "- One" in md and "- Two" in md and "  1. Sub" in md
    assert "| Week | Topic |\n|---|---|\n| 1 | Supply \\| demand |" in md
    assert "```\nx = 1\ny = 2\n```" in md
    assert "alert" not in md and "![Graph](a.png)" in md
