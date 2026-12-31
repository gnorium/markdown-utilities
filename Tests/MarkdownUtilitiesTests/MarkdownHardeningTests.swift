import Foundation
import XCTest
@testable import MarkdownUtilities

final class MarkdownHardeningTests: XCTestCase {

  // MARK: - 10-digit numeric lines never overflow 32-bit Int on wasm32

  func testOrderedListTenDigitBoundaryDoesNotOverflowOrFormList() {
    // 9-digit boundary remains a valid ordered list (max 999_999_999 < Int32.max).
    let maxNine = MarkdownRenderer.renderClient("999999999. ok")
    XCTAssertEqual(maxNine, "<ol start=\"999999999\">\n<li>ok</li>\n</ol>")

    let zeroStart = MarkdownRenderer.renderClient("0. zero")
    XCTAssertEqual(zeroStart, "<ol start=\"0\">\n<li>zero</li>\n</ol>")

    // 10+ digit lines (including values > Int32.max = 2_147_483_647) stay paragraphs.
    for input in [
      "2147483648",
      "2147483648. item",
      "9999999999",
      "9999999999. item",
      "1000000000. ten digits",
      "0000000001. ten with leading zeros",
      "999999999999999999999999999999. huge",
    ] {
      let html = MarkdownRenderer.renderClient(input)
      XCTAssertEqual(html, "<p>\(input)</p>", "Expected paragraph for \(input), got \(html)")
      XCTAssertFalse(html.contains("<ol"), html)
    }
  }

  // MARK: - Bounded client tables prevent quadratic memory amplification

  func testHugeClientTableAmplificationFallsBackToParagraphWithinBudget() {
    // 4,096 columns x 4,096 single-cell rows would expand to ~16.8M cells (>150 MB) unbounded.
    let cols = 4_096
    let header = "|" + (0..<cols).map { _ in "a" }.joined(separator: "|") + "|"
    let sep = "|" + (0..<cols).map { _ in "-" }.joined(separator: "|") + "|"
    let body = Array(repeating: "|x|", count: 4_096).joined(separator: "\n")
    let md = "\(header)\n\(sep)\n\(body)"

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 2.0, "Huge client table took too long: \(elapsed)s")
    XCTAssertFalse(html.contains("<table>"), "Oversized table should fall back to paragraph text")
    XCTAssertTrue(html.contains("<p>"), html)
    XCTAssertLessThan(html.utf8.count, MarkdownRenderer.maxClientTableBytes)
  }

  func testClientTableHeaderExceedingCellBudgetAloneFallsBack() {
    let cols = MarkdownRenderer.maxClientTableCells + 1
    let header = "|" + Array(repeating: "a", count: cols).joined(separator: "|") + "|"
    let sep = "|" + Array(repeating: "-", count: cols).joined(separator: "|") + "|"
    let md = "\(header)\n\(sep)\n|x|"

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 2.0)
    XCTAssertFalse(html.contains("<table>"))
    XCTAssertTrue(html.contains("<p>"))
  }

  func testClientTableCumulativeBudgetAcrossBlockquotesAndByteCap() {
    // Cumulative cell budget across multiple tables (including inside blockquotes):
    // 5 tables of 100 columns x 99 body rows (+ 1 header = 10,000 cells each) hit 50,000,
    // so a 6th table inside a blockquote falls back to paragraph text.
    let cols = 100
    let header = "|" + Array(repeating: "h", count: cols).joined(separator: "|") + "|"
    let sep = "|" + Array(repeating: "-", count: cols).joined(separator: "|") + "|"
    let body = Array(repeating: "|v|", count: 99).joined(separator: "\n")
    let oneTable = "\(header)\n\(sep)\n\(body)"
    let sixthQuoted = "> | A | B |\n> | --- | --- |\n> | 1 | 2 |"
    let md = Array(repeating: oneTable, count: 5).joined(separator: "\n\n") + "\n\n" + sixthQuoted

    let html = MarkdownRenderer.renderClient(md)
    XCTAssertEqual(html.components(separatedBy: "<table>").count - 1, 5)
    XCTAssertTrue(html.contains("<blockquote>\n<p>| A | B |"), html)

    // Byte budget cap: single-column table whose cells exceed maxClientTableBytes.
    let bigCell = String(repeating: "z", count: 50_000)
    let byteRows = Array(repeating: "|\(bigCell)|", count: 50).joined(separator: "\n")
    let byteMD = "| H |\n| --- |\n\(byteRows)"
    let byteHTML = MarkdownRenderer.renderClient(byteMD)
    XCTAssertFalse(byteHTML.contains("<table>"), "Byte-budget-exceeding table should fall back")
    XCTAssertTrue(byteHTML.contains("<p>"))
  }

  func testPathologicalRepeatedSeparatorRowsDoNotRetryQuadratically() {
    let sepRow = "|" + Array(repeating: "-", count: 1_000).joined(separator: "|") + "|"
    let md = Array(repeating: sepRow, count: 200).joined(separator: "\n")

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 2.0)
    XCTAssertFalse(html.contains("<table>"))
  }

  // MARK: - Backslash-unescaped link destinations on client

  func testEscapedLinkDestinationsUnescapePunctuationAndBlockUnsafeSchemes() {
    // Escaped parentheses in relative paths unescape cleanly on both server and client.
    let escapedParens = "[x](docs/a\\(b\\))"
    XCTAssertEqual(MarkdownRenderer.render(escapedParens), "<p><a href=\"docs/a(b)\">x</a></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient(escapedParens), "<p><a href=\"docs/a(b)\">x</a></p>")

    // Escaped punctuation inside URLs unescapes and attribute-escapes cleanly.
    let escapedQuery = "[q](https://example.com/a\\_b\\?k\\=1\\&m\\=2)"
    XCTAssertEqual(
      MarkdownRenderer.renderClient(escapedQuery),
      "<p><a href=\"https://example.com/a_b?k=1&amp;m=2\">q</a></p>")
    XCTAssertEqual(MarkdownRenderer.render(escapedQuery), MarkdownRenderer.renderClient(escapedQuery))

    // Backslash before non-punctuation does NOT swallow a following closing paren.
    let nonPunctBeforeClose = "[x](docs/foo\\a) tail"
    XCTAssertEqual(
      MarkdownRenderer.renderClient(nonPunctBeforeClose),
      "<p><a href=\"docs/foo\\a\">x</a> tail</p>")

    // Backslash-obfuscated protocol-relative and unsafe schemes stay blocked on BOTH server and client.
    for unsafeMD in [
      "[x](\\/\\/evil.com)",
      "[x](/\\/evil.com)",
      "[x](/\\evil.com)",
      "[x](/\\\\evil.com)",
      "[x](\\\\/evil.com)",
      "[x](javascript\\:alert(1))",
      "[x](javascript\\:alert\\(1\\))",
      "[x](data\\:text/html,hi)",
      "[x](vbscript\\:msgbox\\(1\\))",
    ] {
      let serverHTML = MarkdownRenderer.render(unsafeMD)
      let clientHTML = MarkdownRenderer.renderClient(unsafeMD)
      XCTAssertFalse(serverHTML.contains("href="), "Server failed to block \(unsafeMD): \(serverHTML)")
      XCTAssertFalse(clientHTML.contains("href="), "Client failed to block \(unsafeMD): \(clientHTML)")
      XCTAssertTrue(clientHTML.contains("x"), clientHTML)
    }

    // Escaped mailto: scheme still works since allowMailto is true for links.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("[mail](mailto\\:editor@example.com)"),
      "<p><a href=\"mailto:editor@example.com\">mail</a></p>")
  }

  // MARK: - Standalone <figure> without <p> vs inline <img> inside mixed elements

  func testStandaloneImageEmitsFigureWithoutParagraphWrapper() {
    let withAttribution = MarkdownRenderer.render(
      "![Desc | Credit](https://example.com/a.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      withAttribution,
      "<figure class=\"article-image\"><img src=\"https://example.com/a.png\" alt=\"Desc\" referrerpolicy=\"no-referrer\" /><figcaption>Desc<br><i>Credit</i></figcaption></figure>")
    XCTAssertFalse(withAttribution.contains("<p>"), withAttribution)
    XCTAssertFalse(withAttribution.contains("</p>"), withAttribution)

    let descriptionOnly = MarkdownRenderer.render(
      "![Desc](https://example.com/a.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      descriptionOnly,
      "<figure class=\"article-image\"><img src=\"https://example.com/a.png\" alt=\"Desc\" referrerpolicy=\"no-referrer\" /><figcaption>Desc</figcaption></figure>")
    XCTAssertFalse(descriptionOnly.contains("<p>"), descriptionOnly)

    let unsafeStandalone = MarkdownRenderer.render("![Desc](javascript:alert(1))")
    XCTAssertFalse(unsafeStandalone.contains("<p>"), unsafeStandalone)
    XCTAssertFalse(unsafeStandalone.contains("<img"), unsafeStandalone)
    XCTAssertFalse(unsafeStandalone.contains("javascript:"), unsafeStandalone)
  }

  func testInlineImageEmitsImgWithoutFigureAcrossInlineContexts() {
    // Mixed paragraph
    let mixed = MarkdownRenderer.render(
      "Before ![alt](https://example.com/a.png) after",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      mixed,
      "<p>Before <img src=\"https://example.com/a.png\" alt=\"alt\" referrerpolicy=\"no-referrer\" /> after</p>")
    XCTAssertFalse(mixed.contains("<figure"), mixed)

    // Heading
    let heading = MarkdownRenderer.render(
      "# Heading ![icon](https://example.com/i.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      heading,
      "<h2>Heading <img src=\"https://example.com/i.png\" alt=\"icon\" referrerpolicy=\"no-referrer\" /></h2>")
    XCTAssertFalse(heading.contains("<figure"), heading)

    // Linked image
    let linked = MarkdownRenderer.render(
      "[![badge](https://example.com/b.png)](https://example.com)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      linked,
      "<p><a href=\"https://example.com\"><img src=\"https://example.com/b.png\" alt=\"badge\" referrerpolicy=\"no-referrer\" /></a></p>")
    XCTAssertFalse(linked.contains("<figure"), linked)

    // Emphasis
    let emphasized = MarkdownRenderer.render(
      "*![star](https://example.com/s.png)*",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      emphasized,
      "<p><em><img src=\"https://example.com/s.png\" alt=\"star\" referrerpolicy=\"no-referrer\" /></em></p>")
    XCTAssertFalse(emphasized.contains("<figure"), emphasized)

    // List item with text
    let listItem = MarkdownRenderer.render(
      "- Item ![dot](https://example.com/d.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertTrue(
      listItem.contains(
        "<ul>\n<li>Item <img src=\"https://example.com/d.png\" alt=\"dot\" referrerpolicy=\"no-referrer\" /></li>\n</ul>"),
      listItem)
    XCTAssertFalse(listItem.contains("<figure"), listItem)

    // Unsafe inline image URLs (javascript:, mailto:, protocol-relative) emit neither <img> nor <figure>
    for unsafeInline in [
      "Before ![bad](javascript:alert(1)) after",
      "Before ![bad](mailto:a@b.com) after",
      "Before ![bad](//evil.com/x.png) after",
    ] {
      let html = MarkdownRenderer.render(unsafeInline)
      XCTAssertFalse(html.contains("<img"), html)
      XCTAssertFalse(html.contains("<figure"), html)
      XCTAssertEqual(html, "<p>Before  after</p>", html)
    }
  }

  // MARK: - Unmatched backticks in client table rows do not swallow pipes

  func testClientTableUnmatchedBackticksStillSplitColumnsWhileCodeSpansKeepPipes() {
    let unmatchedMD = """
      | Col 1 | Col 2 |
      | --- | --- |
      | a` | b |
      """
    let unmatchedHTML = MarkdownRenderer.renderClient(unmatchedMD)
    XCTAssertTrue(unmatchedHTML.contains("<td>a`</td><td>b</td>"), unmatchedHTML)

    let codeSpanPipeMD = """
      | Expr | Value |
      | --- | --- |
      | `a|b` | c |
      | ``x`y|z`` | d |
      """
    let codeSpanPipeHTML = MarkdownRenderer.renderClient(codeSpanPipeMD)
    XCTAssertTrue(codeSpanPipeHTML.contains("<td><code>a|b</code></td><td>c</td>"), codeSpanPipeHTML)
    XCTAssertTrue(codeSpanPipeHTML.contains("<td><code>x`y|z</code></td><td>d</td>"), codeSpanPipeHTML)

    // Mixed real code span + unmatched backtick in the same row.
    let mixedMD = """
      | A | B | C |
      | --- | --- | --- |
      | `a|b` | c` | d |
      """
    let mixedHTML = MarkdownRenderer.renderClient(mixedMD)
    XCTAssertTrue(mixedHTML.contains("<td><code>a|b</code></td><td>c`</td><td>d</td>"), mixedHTML)
  }

  func testClientTableTenThousandUnmatchedBackticksRunsInLinearTime() {
    // 10,000+ backticks in a single unmatched run plus a trailing column.
    let singleRunRow = "| " + String(repeating: "`", count: 10_000) + " | b |"
    let singleRunMD = "| A | B |\n| --- | --- |\n" + singleRunRow

    // Distinct unmatched backtick lengths summing to >10,000 backticks across columns.
    let distinctRuns = (1...142).map { String(repeating: "`", count: $0) }.joined(separator: " ")
    let distinctMD = "| A | B |\n| --- | --- |\n| \(distinctRuns) | end |"

    let start = Date()
    let html1 = MarkdownRenderer.renderClient(singleRunMD)
    let html2 = MarkdownRenderer.renderClient(distinctMD)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 2.0, "Backtick table parsing took too long: \(elapsed)s")
    XCTAssertTrue(html1.contains("</td><td>b</td>"), html1)
    XCTAssertTrue(html2.contains("</td><td>end</td>"), html2)
  }
}
