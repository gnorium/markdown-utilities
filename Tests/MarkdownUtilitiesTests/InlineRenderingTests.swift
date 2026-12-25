import Foundation
import XCTest
@testable import MarkdownUtilities

final class InlineRenderingTests: XCTestCase {
  func testIdentifiersAreNotEmphasis() {
    let html = MarkdownRenderer.render("read_internet_archive_item(etymologicaldict0000unse_h1z8) and foo__bar__baz")
    XCTAssertTrue(html.contains("read_internet_archive_item(etymologicaldict0000unse_h1z8)"))
    XCTAssertTrue(html.contains("foo__bar__baz"))
    XCTAssertFalse(html.contains("<em>"))
    XCTAssertFalse(html.contains("<strong>"))
  }
  func testMarkdownStillRendersAndCodeIsLiteral() {
    let html = MarkdownRenderer.render("# Plan\n\n1. *Look* at **the title page** with `view_canvas` and `a*b_c__d`.\n2. _Check_ __the imprint__.")
    XCTAssertTrue(html.contains("<h2"))
    XCTAssertTrue(html.contains("<ol>"))
    XCTAssertTrue(html.contains("<em>Look</em>"))
    XCTAssertTrue(html.contains("<strong>the title page</strong>"))
    XCTAssertTrue(html.contains("<code>view_canvas</code>"))
    XCTAssertTrue(html.contains("<code>a*b_c__d</code>"))
    XCTAssertTrue(html.contains("<em>Check</em>"))
    XCTAssertTrue(html.contains("<strong>the imprint</strong>"))
  }
  func testMultilingualTextAndEscapesStayIntact() {
    let html = MarkdownRenderer.render(#"العربية ελληνικά 漢字 नाम \_literal\_ <script>"#)
    XCTAssertTrue(html.contains("العربية ελληνικά 漢字 नाम _literal_"))
    XCTAssertFalse(html.contains("<script>"))
    XCTAssertFalse(html.contains("<em>"))
  }
  func testLinksProtectDestinationsAndRejectScriptURLs() {
    let html = MarkdownRenderer.render("[Archive](https://archive.org/details/example_item) and [unsafe](javascript:alert(1))")
    XCTAssertTrue(html.contains("href=\"https://archive.org/details/example_item\""))
    XCTAssertFalse(html.contains("href=\"javascript:"))
  }

  func testTableRendersScrollWrapperAndAlignments() {
    let md = """
      | # | Title | Count |
      | --- | :--- | ---: |
      | 1 | `foo` | 42 |
      """
    let html = MarkdownRenderer.render(md)
    XCTAssertTrue(html.contains("<div class=\"markdown-table-scroll\"><table>"))
    XCTAssertTrue(html.contains("<thead><tr><th"))
    XCTAssertTrue(html.contains("</tr></thead>"))
    XCTAssertTrue(html.contains("<tbody>"))
    XCTAssertTrue(html.contains("style=\"text-align: right;\""))
    XCTAssertTrue(html.contains("<code>foo</code>"))
    XCTAssertTrue(html.contains("</table></div>"))

    let clientHTML = MarkdownRenderer.renderClient(md)
    XCTAssertTrue(clientHTML.contains("<thead><tr><th"))
    XCTAssertTrue(clientHTML.contains("</tr></thead>"))
  }

  func testRawHTMLIsEscapedOnBothServerAndClient() {
    let payload = "<script>alert(1)</script>\n\n<img src=x onerror=alert(1)>"
    let serverHTML = MarkdownRenderer.render(payload)
    XCTAssertFalse(serverHTML.contains("<script>"), serverHTML)
    XCTAssertFalse(serverHTML.contains("<img"), serverHTML)
    XCTAssertTrue(serverHTML.contains("&lt;script&gt;"), serverHTML)

    let clientHTML = MarkdownRenderer.renderClient(payload)
    XCTAssertFalse(clientHTML.contains("<script>"), clientHTML)
    XCTAssertFalse(clientHTML.contains("<img"), clientHTML)
    XCTAssertTrue(clientHTML.contains("&lt;script&gt;"), clientHTML)
  }

  func testCodeBlocksPreserveLeadingIndentationAndExactLines() {
    // Fenced code block whose first line is indented (e.g. Python snippet).
    let fenced = "```python\n    def f():\n        return 1\n```"
    let fencedServer = MarkdownRenderer.render(fenced)
    XCTAssertEqual(
      fencedServer,
      "<pre><code class=\"language-python\">    def f():\n        return 1</code></pre>")
    let fencedClient = MarkdownRenderer.renderClient(fenced)
    XCTAssertEqual(fencedClient, fencedServer)

    // Indented code block must not gain spurious trailing spaces or lose extra indentation.
    let indented = "    def g():\n        return 2\n"
    let indentedServer = MarkdownRenderer.render(indented)
    XCTAssertEqual(
      indentedServer,
      "<pre><code class=\"language-plaintext\">def g():\n    return 2</code></pre>")

    // Blockquote-nested fenced code block must not gain trailing spaces or lose indentation.
    let quoted = "> ```python\n>   x = 1\n>     y = 2\n> ```"
    let quotedServer = MarkdownRenderer.render(quoted)
    XCTAssertTrue(
      quotedServer.contains("<pre><code class=\"language-python\">  x = 1\n    y = 2</code></pre>"),
      quotedServer)
    XCTAssertFalse(quotedServer.contains("x = 1  \n"), quotedServer)

    let quotedClient = MarkdownRenderer.renderClient(quoted)
    XCTAssertTrue(
      quotedClient.contains("<pre><code class=\"language-python\">  x = 1\n    y = 2</code></pre>"),
      quotedClient)

    // Prose soft breaks still render as `<br>` without mutating code blocks.
    let prose = MarkdownRenderer.render("Line 1\nLine 2")
    XCTAssertEqual(prose, "<p>Line 1<br>Line 2</p>")
  }

  func testClientRepeatedStarsAreLinearAndNeverEmitEmptyEmphasis() {
    let starLine = String(repeating: "*", count: 20_000)
    let standalone = MarkdownRenderer.renderClient(starLine)
    XCTAssertEqual(standalone, "<hr>")

    let inlineStars = "prefix " + starLine + " suffix"
    let start = Date()
    let inlineHTML = MarkdownRenderer.renderClient(inlineStars)
    let attachedHTML = MarkdownRenderer.renderClient("a" + starLine + "b")
    let elapsed = Date().timeIntervalSince(start)
    XCTAssertLessThan(elapsed, 2.0)
    XCTAssertFalse(inlineHTML.contains("<em>"), inlineHTML)
    XCTAssertFalse(inlineHTML.contains("<strong>"), inlineHTML)
    XCTAssertFalse(attachedHTML.contains("<em>"), attachedHTML)
    XCTAssertFalse(attachedHTML.contains("<strong>"), attachedHTML)

    // Real emphasis cases still work cleanly on client.
    XCTAssertEqual(MarkdownRenderer.renderClient("***bold italic***"), "<p><strong><em>bold italic</em></strong></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("***bold** italic*"), "<p><em><strong>bold</strong> italic</em></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("***italic* bold**"), "<p><strong><em>italic</em> bold</strong></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("a**b*c*d**e"), "<p>a<strong>b<em>c</em>d</strong>e</p>")
  }

  func testOrderedListStartAttributePreservedWhenNotOne() {
    let md = "7. seven\n8. eight"
    let serverHTML = MarkdownRenderer.render(md)
    XCTAssertTrue(serverHTML.contains("<ol start=\"7\">"), serverHTML)

    let clientHTML = MarkdownRenderer.renderClient(md)
    XCTAssertTrue(clientHTML.contains("<ol start=\"7\">"), clientHTML)

    // Standard `1.` lists omit the redundant `start` attribute on both.
    let standard = "1. one\n2. two"
    XCTAssertTrue(MarkdownRenderer.render(standard).contains("<ol>\n"))
    XCTAssertFalse(MarkdownRenderer.render(standard).contains("start="))
    XCTAssertTrue(MarkdownRenderer.renderClient(standard).contains("<ol>\n"))
    XCTAssertFalse(MarkdownRenderer.renderClient(standard).contains("start="))
  }

  func testHeadingIDPreservesInlineFormattingOnServerAndClient() {
    let md = "## The *Quick* `code` Heading {#custom-id}"
    let serverHTML = MarkdownRenderer.render(md)
    XCTAssertEqual(serverHTML, "<h3 id=\"custom-id\">The <em>Quick</em> <code>code</code> Heading</h3>")

    let clientHTML = MarkdownRenderer.renderClient(md)
    XCTAssertEqual(clientHTML, "<h3 id=\"custom-id\">The <em>Quick</em> <code>code</code> Heading</h3>")

    // `{#...}` inside inline code is literal code, not a heading id.
    let codeHeading = "## Literal `{#not-an-id}`"
    XCTAssertEqual(MarkdownRenderer.render(codeHeading), "<h3>Literal <code>{#not-an-id}</code></h3>")
    XCTAssertEqual(MarkdownRenderer.renderClient(codeHeading), "<h3>Literal <code>{#not-an-id}</code></h3>")
  }

  func testRelativeAndUnsafeLinkDestinationParity() {
    let md = "[Chapter](chapter/one) [Root](/eng/hamlet) [Frag](#s1) [Bad](javascript:alert(1)) [Slash](//evil.com) [Back](/\\evil.com) [LeadBack](\\\\/evil.com)"
    let serverHTML = MarkdownRenderer.render(md)
    let clientHTML = MarkdownRenderer.renderClient(md)

    for html in [serverHTML, clientHTML] {
      XCTAssertTrue(html.contains("href=\"chapter/one\""), html)
      XCTAssertTrue(html.contains("href=\"/eng/hamlet\""), html)
      XCTAssertTrue(html.contains("href=\"#s1\""), html)
      XCTAssertFalse(html.contains("javascript:"), html)
      XCTAssertFalse(html.contains("href=\"//evil.com\""), html)
      XCTAssertFalse(html.contains("evil.com\""), html)
    }

    XCTAssertTrue(MarkdownRenderer.isSafeDestination("chapter/one", allowMailto: true))
    XCTAssertTrue(MarkdownRenderer.isSafeDestination("./chapter/one?t=1:2", allowMailto: true))
    XCTAssertFalse(MarkdownRenderer.isSafeDestination("mailto:a@b.com", allowMailto: false))
    XCTAssertTrue(MarkdownRenderer.isSafeDestination("mailto:a@b.com", allowMailto: true))
    XCTAssertFalse(MarkdownRenderer.isSafeDestination("data:text/html,x", allowMailto: true))
  }
}
