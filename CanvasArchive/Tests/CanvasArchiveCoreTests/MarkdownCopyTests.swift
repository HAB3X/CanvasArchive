import Testing
import Foundation
@testable import CanvasArchiveCore

@Suite("Pages as Markdown")
struct MarkdownCopyTests {
    @Test("The usual Canvas page parts; same output rules as the Windows/Linux app")
    func convert() {
        let html = #"<nav>All courses</nav><h2>Week 1</h2><p>Read <strong>chapter 2</strong> and <em>notes</em>, then see "#
            + #"<a href="https://example.edu/x">the site</a>.<br>Next line.</p>"#
            + "<ul><li>One</li><li>Two<ol><li>Sub</li></ol></li></ul>"
            + "<table><tr><th>Week</th><th>Topic</th></tr><tr><td>1</td><td>Supply | demand</td></tr></table>"
            + #"<pre>x = 1"# + "\n" + #"y = 2</pre><script>alert(1)</script><img src="a.png" alt="Graph">"#
        let md = MarkdownCopy.fromHTML(html)
        #expect(md.hasPrefix("## Week 1"))
        #expect(md.contains("Read **chapter 2** and *notes*, then see [the site](https://example.edu/x)."))
        #expect(md.contains("- One") && md.contains("- Two") && md.contains("  1. Sub"))
        #expect(md.contains("| Week | Topic |\n|---|---|\n| 1 | Supply \\| demand |"))
        #expect(md.contains("```\nx = 1\ny = 2\n```"))
        #expect(!md.contains("alert") && !md.contains("All courses") && md.contains("![Graph](a.png)"))
    }
}
