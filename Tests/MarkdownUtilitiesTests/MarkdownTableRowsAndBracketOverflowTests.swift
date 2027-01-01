import XCTest
@testable import MarkdownUtilities

final class MarkdownTableRowsAndBracketOverflowTests: XCTestCase {

  // MARK: - Single-cell pipeless table continuation rows

  func testShortTableRowWithoutPipesContinuesTableAndPadsColumns() {
    let md = """
      a | b
      -- | --
      foo
      x|y
      """
    let expected =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr><tr><td>x</td><td>y</td></tr></tbody></table></div>"

    XCTAssertEqual(MarkdownRenderer.render(md), expected)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
  }

  func testThreeColumnTablePadsSingleCellRowWithoutColspanMerging() {
    let md = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      only
      1 | 2 | 3
      """
    let expected =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td>only</td><td></td><td></td></tr><tr><td>1</td><td>2</td><td>3</td></tr></tbody></table></div>"

    XCTAssertEqual(MarkdownRenderer.render(md), expected)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
  }

  func testPipelessContinuationRowWithEscapedPipeAndInsideBlockquote() {
    let escapedPipeRow = """
      a | b
      -- | --
      left\\|right
      x | y
      """
    let expectedEscaped =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>left|right</td><td></td></tr><tr><td>x</td><td>y</td></tr></tbody></table></div>"

    XCTAssertEqual(MarkdownRenderer.render(escapedPipeRow), expectedEscaped)
    XCTAssertEqual(MarkdownRenderer.renderClient(escapedPipeRow), expectedEscaped)

    let quotedTable = """
      > a | b
      > -- | --
      > solo
      > c | d
      """
    let expectedQuoted =
      "<blockquote>\n<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>solo</td><td></td></tr><tr><td>c</td><td>d</td></tr></tbody></table></div>\n</blockquote>"

    XCTAssertEqual(MarkdownRenderer.render(quotedTable), expectedQuoted)
    XCTAssertEqual(MarkdownRenderer.renderClient(quotedTable), expectedQuoted)
  }

  func testBlockInterruptionsStillCloseTableWhileDiscoveryRequiresPipes() {
    let interruptions: [(String, String)] = [
      (
        "a | b\n-- | --\nfoo\n# Heading",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr></tbody></table></div>\n<h2>Heading</h2>"
      ),
      (
        "a | b\n-- | --\nfoo\n> quote",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr></tbody></table></div>\n<blockquote>\n<p>quote</p>\n</blockquote>"
      ),
      (
        "a | b\n-- | --\nfoo\n- item",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr></tbody></table></div>\n<ul>\n<li>item</li>\n</ul>"
      ),
      (
        "a | b\n-- | --\nfoo\n---",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr></tbody></table></div>\n<hr>"
      ),
      (
        "a | b\n-- | --\nfoo\n\nbar",
        "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td>foo</td><td></td></tr></tbody></table></div>\n<p>bar</p>"
      ),
    ]

    for (md, expected) in interruptions {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for:\n\(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for:\n\(md)")
    }

    // Table discovery still requires pipes (no pipe in header/separator stays Setext heading).
    let notATable = "foo\n---"
    XCTAssertEqual(MarkdownRenderer.render(notATable), "<h3>foo</h3>")
    XCTAssertEqual(MarkdownRenderer.renderClient(notATable), "<h3>foo</h3>")
  }

  // MARK: - Table-level escaped pipe unescaping before inline code spans

  func testEscapedPipesInsideTableCodeSpansUnescapeOnceForParity() {
    let md = """
      |a|b|
      |--|--|
      |`a\\|b`|2|
      """
    let expected =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>a</th><th>b</th></tr></thead><tbody><tr><td><code>a|b</code></td><td>2</td></tr></tbody></table></div>"

    XCTAssertEqual(MarkdownRenderer.render(md), expected)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
  }

  func testEscapedPipesInHeadersMultiplePipesAndTripleBackslashesParity() {
    let md = """
      | `h\\|1` | `h2` |
      | --- | --- |
      | `x\\|y\\|z` | plain\\|pipe |
      | `a\\\\\\|b` | keep\\*star |
      """
    let expected =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th><code>h|1</code></th><th><code>h2</code></th></tr></thead><tbody><tr><td><code>x|y|z</code></td><td>plain|pipe</td></tr><tr><td><code>a\\\\|b</code></td><td>keep*star</td></tr></tbody></table></div>"

    XCTAssertEqual(MarkdownRenderer.render(md), expected)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
  }

  // MARK: - Bounded bracket stack preserves exact opener correspondence on overflow

  func testBracketDepthOverflowMatchesInnermostOpenerWithoutConsumingPrecedingBracket() {
    let md = String(repeating: "[", count: 65) + "a](u)" + String(repeating: "]", count: 64)
    let expected =
      "<p>"
      + String(repeating: "[", count: 64)
      + "<a href=\"u\">a</a>"
      + String(repeating: "]", count: 64)
      + "</p>"

    XCTAssertEqual(MarkdownRenderer.render(md), expected)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
  }

  func testBracketDepthOverflowMatchesTrueOuterOpenerWithinWindowAndRetiresOldest() {
    // 65 openers, close #64 literally, then turn #63 into a link: matches `[a]`, not `[[a]`.
    let nested = String(repeating: "[", count: 65) + "a]](u)" + String(repeating: "]", count: 63)
    let expectedNested =
      "<p>"
      + String(repeating: "[", count: 63)
      + "<a href=\"u\">[a]</a>"
      + String(repeating: "]", count: 63)
      + "</p>"

    XCTAssertEqual(MarkdownRenderer.render(nested), expectedNested)
    XCTAssertEqual(MarkdownRenderer.renderClient(nested), expectedNested)

    // After closing the 64 retained openers, the 65th closing bracket corresponds to
    // the retired oldest opener and must stay literal rather than pairing with any other opener.
    let retired = String(repeating: "[", count: 65) + String(repeating: "]", count: 64) + "](u)"
    let clientRetired = MarkdownRenderer.renderClient(retired)
    XCTAssertEqual(
      clientRetired,
      "<p>" + String(repeating: "[", count: 65) + String(repeating: "]", count: 65) + "(u)</p>"
    )
    XCTAssertFalse(clientRetired.contains("<a "), clientRetired)

    // Overflow with image opener inside the retained 64-opener window still resolves accurately.
    let imageOverflow =
      String(repeating: "[", count: 70) + "![alt](/img.png)" + String(repeating: "]", count: 70)
    let clientImage = MarkdownRenderer.renderClient(imageOverflow)
    XCTAssertEqual(
      clientImage,
      "<p>"
        + String(repeating: "[", count: 70)
        + "<img src=\"/img.png\" alt=\"alt\" />"
        + String(repeating: "]", count: 70)
        + "</p>"
    )
  }
}
