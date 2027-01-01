import Foundation
import XCTest
@testable import MarkdownUtilities

final class MarkdownClientServerParityTests: XCTestCase {

  // MARK: - Two-pass table colspan (`||`) and rowspan (`^`) resolution

  func testTableMergedBlocksPreserveGridAndMatchServer() {
    // 2x2 merged block (`X || Y` + `^ || W`).
    let twoByTwo = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | X || Y |
      | ^ || W |
      """
    let expectedTwoByTwo =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\" rowspan=\"2\">X</td><td>Y</td></tr><tr><td>W</td></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(twoByTwo), expectedTwoByTwo)
    XCTAssertEqual(MarkdownRenderer.renderClient(twoByTwo), expectedTwoByTwo)

    // 2x3 merged block extending across three rows.
    let twoByThree = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | X || Y |
      | ^ || W |
      | ^ || V |
      """
    let expectedTwoByThree =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\" rowspan=\"3\">X</td><td>Y</td></tr><tr><td>W</td></tr><tr><td>V</td></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(twoByThree), expectedTwoByThree)
    XCTAssertEqual(MarkdownRenderer.renderClient(twoByThree), expectedTwoByThree)

    // Adjacent 2x2 and 1x2 merged blocks in the same rows.
    let adjacentBlocks = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | A || B |
      | ^ || ^ |
      """
    let expectedAdjacent =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\" rowspan=\"2\">A</td><td rowspan=\"2\">B</td></tr><tr></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(adjacentBlocks), expectedAdjacent)
    XCTAssertEqual(MarkdownRenderer.renderClient(adjacentBlocks), expectedAdjacent)
  }

  func testClientTableMismatchedColspanAndRowspanPreservesColumnCounts() {
    // Narrower `^` (colspan 1) below wider `X ||` (colspan 2) stays literal.
    let narrowerBelowWider = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | X || Y |
      | ^ | Z | W |
      """
    XCTAssertEqual(
      MarkdownRenderer.renderClient(narrowerBelowWider),
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\">X</td><td>Y</td></tr><tr><td>^</td><td>Z</td><td>W</td></tr></tbody></table></div>"
    )

    // Wider `^ ||` (colspan 2) below narrower `A` (colspan 1) stays literal.
    let widerBelowNarrower = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | A | B | C |
      | ^ || D |
      """
    XCTAssertEqual(
      MarkdownRenderer.renderClient(widerBelowNarrower),
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td>A</td><td>B</td><td>C</td></tr><tr><td colspan=\"2\">^</td><td>D</td></tr></tbody></table></div>"
    )

    // Narrower `^` below an already-merged 2x2 block stays literal without breaking row widths.
    let narrowBelowTwoByTwo = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | X || Y |
      | ^ || W |
      | ^ | Z | V |
      """
    XCTAssertEqual(
      MarkdownRenderer.renderClient(narrowBelowTwoByTwo),
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\" rowspan=\"2\">X</td><td>Y</td></tr><tr><td>W</td></tr><tr><td>^</td><td>Z</td><td>V</td></tr></tbody></table></div>"
    )
  }

  // MARK: - CommonMark §4.6 HTML block parity (types 1–7)

  func testCommonMarkHTMLBlocksTypes1Through7MatchServerAndClient() {
    let cases: [String] = [
      // Type 1: single-line close + multi-line preserving blank lines and raw markdown syntax.
      "<script>alert(1)</script>\nAfter",
      "<script>\nconst x = *1*;\n\n# not heading\n</script>\nAfter",
      "<STYLE>\n.a { color: red; }\n</style>\nNext",
      "<pre>\n  indented\n\n  lines\n</pre>",
      "<textarea>\n*raw*\n</textarea>",
      // Type 2: HTML comments.
      "<!-- inline comment -->\nAfter",
      "<!--\n*not em*\n\n-->\nAfter",
      // Type 3: processing instructions.
      "<?xml version=\"1.0\"?>\nAfter",
      "<?php\n$a = 1;\n\n?>\nAfter",
      // Type 4: declarations.
      "<!DOCTYPE html>\nAfter",
      "<!ENTITY\nfoo>\nAfter",
      // Type 5: CDATA sections.
      "<![CDATA[x < y]]>\nAfter",
      "<![CDATA[\n*raw*\n\n]]>\nAfter",
      // Type 6: block tags interrupt paragraphs, suppress inner markdown, and close on blank line.
      "Before\n<div>\n*not em*\n# not heading\n```not code```\n</div>\n\nAfter",
      "<table>\n<tr><td>1</td></tr>\n</table>\n\nAfter",
      // Type 7: standalone open/close tags open an HTML block outside paragraphs.
      "<span class=\"note\">\n*not em*\n</span>\n\nAfter",
      "</custom-tag>\n*raw*\n\nAfter",
      // Type 7 cannot interrupt an open paragraph.
      "Paragraph line\n<span class=\"note\">\n*em*",
      // HTML blocks inside containers and interrupting tables.
      "> <div>\n> *raw*\n> </div>\n\nOutside",
      "- <div>\n  *raw*\n  </div>\n- next",
      "a | b\n-- | --\n1 | 2\n<div>\nraw\n</div>",
    ]

    for md in cases {
      let serverHTML = MarkdownRenderer.render(md)
      let clientHTML = MarkdownRenderer.renderClient(md)
      XCTAssertEqual(clientHTML, serverHTML, "HTML block divergence for:\n\(md)")
      XCTAssertFalse(clientHTML.contains("<script>"), "Unescaped script tag in: \(clientHTML)")
    }
  }

  // MARK: - Mermaid fenced code block parity

  func testMermaidFencesMatchServerAndClient() {
    let cases: [(markdown: String, expected: String)] = [
      (
        "```mermaid\ngraph TD\n  A --> B\n```",
        "<pre class=\"mermaid\">graph TD\n  A --&gt; B</pre>"
      ),
      (
        "~~~mermaid\nsequenceDiagram\n  A->>B: \"Hello\" & 'Hi'\n~~~",
        "<pre class=\"mermaid\">sequenceDiagram\n  A-&gt;&gt;B: &quot;Hello&quot; &amp; &#39;Hi&#39;</pre>"
      ),
      (
        "> ```mermaid\n> flowchart LR\n>   X --> Y\n> ```",
        "<blockquote>\n<pre class=\"mermaid\">flowchart LR\n  X --&gt; Y</pre>\n</blockquote>"
      ),
      (
        "```swift\nlet x = 1\n```",
        "<pre><code class=\"language-swift\">let x = 1</code></pre>"
      ),
      (
        "```mermaid-extra\ngraph TD\n```",
        "<pre><code class=\"language-mermaid-extra\">graph TD</code></pre>"
      ),
    ]

    for sample in cases {
      let serverHTML = MarkdownRenderer.render(sample.markdown)
      let clientHTML = MarkdownRenderer.renderClient(sample.markdown)
      XCTAssertEqual(serverHTML, sample.expected, "Server mismatch for:\n\(sample.markdown)")
      XCTAssertEqual(clientHTML, sample.expected, "Client mismatch for:\n\(sample.markdown)")
    }
  }

  // MARK: - GFM alerts parity across all 5 markers, boundaries, and nesting

  func testGFMAlertsMatchServerAndClient() {
    let alerts: [(markdown: String, expected: String)] = [
      (
        "> [!NOTE]\n> Body line 1\n> Body line 2",
        "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<p>Body line 1<br>Body line 2</p>\n</blockquote>"
      ),
      (
        "> [!TIP]  \n> Helpful body",
        "<blockquote class=\"markdown-alert markdown-alert-tip\">\n<span class=\"markdown-alert-icon\">💡</span>\n<p>Helpful body</p>\n</blockquote>"
      ),
      (
        "> [!IMPORTANT] See ~~old~~ `x` now",
        "<blockquote class=\"markdown-alert markdown-alert-important\">\n<span class=\"markdown-alert-icon\">📢</span>\n<p>See <del>old</del> <code>x</code> now</p>\n</blockquote>"
      ),
      (
        "> [!WARNING]\n>\n> Careful now",
        "<blockquote class=\"markdown-alert markdown-alert-warning\">\n<span class=\"markdown-alert-icon\">⚠️</span>\n<p>Careful now</p>\n</blockquote>"
      ),
      (
        "> [!CAUTION] Stop immediately",
        "<blockquote class=\"markdown-alert markdown-alert-caution\">\n<span class=\"markdown-alert-icon\">🛑</span>\n<p>Stop immediately</p>\n</blockquote>"
      ),
      (
        "> [!NOTE]\\\n> After backslash break",
        "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<p>After backslash break</p>\n</blockquote>"
      ),
      (
        "> [!NOTE]",
        "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n</blockquote>"
      ),
      (
        "> [!NOTE] @[Clip](/v.mp4)",
        "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<p><video controls src=\"/v.mp4\" aria-label=\"Clip\"></video></p>\n</blockquote>"
      ),
      (
        "> [!NOTE]\n> > [!CAUTION]\n> > Inner text",
        "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<blockquote class=\"markdown-alert markdown-alert-caution\">\n<span class=\"markdown-alert-icon\">🛑</span>\n<p>Inner text</p>\n</blockquote>\n</blockquote>"
      ),
    ]

    for sample in alerts {
      let serverHTML = MarkdownRenderer.render(sample.markdown)
      let clientHTML = MarkdownRenderer.renderClient(sample.markdown)
      XCTAssertEqual(serverHTML, sample.expected, "Server mismatch for:\n\(sample.markdown)")
      XCTAssertEqual(clientHTML, sample.expected, "Client mismatch for:\n\(sample.markdown)")
    }

    // Escaped, entity-encoded, lowercase, and non-boundary markers remain plain blockquotes on both.
    for nonAlert in [
      "> \\[!NOTE] escaped bracket",
      "> [\\!NOTE] escaped bang",
      "> [!NOTE\\] escaped close",
      "> &#91;!NOTE] entity bracket",
      "> [!note] lowercase",
      "> [!NOTE]foo",
      "> [!NOTE]: colon",
      "> [!NOTE]*em*",
      "> [!NOTE]\u{0301}",
      "> [!NOTE](/doc)",
    ] {
      let serverHTML = MarkdownRenderer.render(nonAlert)
      let clientHTML = MarkdownRenderer.renderClient(nonAlert)
      XCTAssertEqual(clientHTML, serverHTML, "Non-alert divergence for: \(nonAlert)")
      XCTAssertFalse(clientHTML.contains("markdown-alert"), "False alert match for: \(nonAlert)")
    }
  }

  // MARK: - GFM strikethrough (`~` and `~~`) parity & linear-time safety

  func testGFMStrikethroughMatchesServerAndClient() {
    let cases: [(markdown: String, expected: String)] = [
      ("~one~", "<p><del>one</del></p>"),
      ("~~two~~", "<p><del>two</del></p>"),
      ("~~~three~~~", "<p>~~~three~~~</p>"),
      ("~~~~four~~~~", "<p>~~~~four~~~~</p>"),
      ("~mismatch~~", "<p>~mismatch~~</p>"),
      ("~~mismatch~", "<p>~~mismatch~</p>"),
      ("~~a ~b~~", "<p>~~a ~b~~</p>"),
      ("a~b~c", "<p>a<del>b</del>c</p>"),
      ("a~~b~~c", "<p>a<del>b</del>c</p>"),
      ("~~a~b~~", "<p><del>a~b</del></p>"),
      ("~a~~b~", "<p><del>a~~b</del></p>"),
      ("~~b ~a~ c~~", "<p><del>b <del>a</del> c</del></p>"),
      ("**~~bold strike~~**", "<p><strong><del>bold strike</del></strong></p>"),
      ("~~**bold strike**~~", "<p><del><strong>bold strike</strong></del></p>"),
      ("*~em strike~*", "<p><em><del>em strike</del></em></p>"),
      ("~~a *b~~ c*", "<p><del>a *b</del> c*</p>"),
      ("*a ~~b* c~~", "<p><em>a ~~b</em> c~~</p>"),
      ("\\~escaped~", "<p>~escaped~</p>"),
      ("\\~~escaped~~", "<p>~~escaped~~</p>"),
      ("\\~~escaped~", "<p>~<del>escaped</del></p>"),
      ("`~~code~~`", "<p><code>~~code~~</code></p>"),
      ("&#126;entity~", "<p>~entity~</p>"),
      ("~ spaced ~ and ~~ spaced ~~", "<p>~ spaced ~ and ~~ spaced ~~</p>"),
      ("[~~strike link~~](/u)", "<p><a href=\"/u\"><del>strike link</del></a></p>"),
      (
        "![~~strike alt~~](/i.png)",
        "<figure class=\"article-image\"><img src=\"/i.png\" alt=\"~strike alt~\" /><figcaption>~strike alt~</figcaption></figure>"
      ),
      ("## Heading ~~old~~", "<h3>Heading <del>old</del></h3>"),
      (
        "| Col |\n| --- |\n| ~~cell~~ |",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>Col</th></tr></thead><tbody><tr><td><del>cell</del></td></tr></tbody></table></div>"
      ),
    ]

    for sample in cases {
      let serverHTML = MarkdownRenderer.render(sample.markdown)
      let clientHTML = MarkdownRenderer.renderClient(sample.markdown)
      XCTAssertEqual(serverHTML, sample.expected, "Server mismatch for: \(sample.markdown)")
      XCTAssertEqual(clientHTML, sample.expected, "Client mismatch for: \(sample.markdown)")
    }
  }

  func testClientAdversarialTildeRunsStayLinear() {
    let repeatedTildes = String(repeating: "~", count: 20_000)
    let unmatchedAlternating = String(repeating: "~~a ", count: 10_000) + String(repeating: "b~ ", count: 10_000)

    let start = Date()
    let html1 = MarkdownRenderer.renderClient("pre " + repeatedTildes + " post")
    let html2 = MarkdownRenderer.renderClient(unmatchedAlternating)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Adversarial tilde scan took too long: \(elapsed)s")
    XCTAssertFalse(html1.contains("<del>"))
    XCTAssertFalse(html2.contains("<del>"))
  }
}
