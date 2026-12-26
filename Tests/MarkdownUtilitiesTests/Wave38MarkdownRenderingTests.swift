import Foundation
import XCTest
@testable import MarkdownUtilities

final class Wave38MarkdownRenderingTests: XCTestCase {

  // MARK: - Group 1: Finding #10 (Paragraph & Heading Distinct Backtick Runs)

  func testClientParagraphDistinctUnmatchedBacktickRunsStayLinear() {
    let distinctRuns = (1...1_000)
      .map { String(repeating: "`", count: $0) }
      .joined(separator: "x")
    let suffix = String(repeating: "a", count: 1_000_000)
    let md = "x" + distinctRuns + "x" + suffix

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Distinct backtick paragraph scan took too long: \(elapsed)s")
    XCTAssertFalse(html.contains("<code>"), "Unmatched distinct backtick runs must not emit <code>")
    XCTAssertTrue(html.hasPrefix("<p>x`x``x```"))
    XCTAssertTrue(html.hasSuffix("aaaaaaaaaa</p>"))
  }

  func testClientHeadingIDDistinctUnmatchedBacktickRunsStayLinear() {
    let distinctRuns = (1...1_000)
      .map { String(repeating: "`", count: $0) }
      .joined(separator: "x")
    let suffix = String(repeating: "a", count: 1_000_000)
    let md = "## x" + distinctRuns + "x" + suffix + " {#custom-id}"

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Distinct backtick heading scan took too long: \(elapsed)s")
    XCTAssertTrue(html.hasPrefix("<h3 id=\"custom-id\">x`x``x```"))
    XCTAssertFalse(html.contains("<code>"))
  }

  // MARK: - Group 2: Finding #10 (Table Row Distinct Backtick Runs)

  func testClientTableRowDistinctUnmatchedBacktickRunsStayLinearAndSplitColumns() {
    let distinctRuns = (1...1_000)
      .map { String(repeating: "`", count: $0) }
      .joined(separator: "x")
    let suffix = String(repeating: "a", count: 1_000_000)
    let md = """
      | Payload | Tail |
      | --- | --- |
      | x\(distinctRuns)x\(suffix) | tail |
      """

    let start = Date()
    let html = MarkdownRenderer.renderClient(md)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Distinct backtick table row scan took too long: \(elapsed)s")
    XCTAssertTrue(html.contains("<table>"), "Table within byte budget should render as table")
    XCTAssertTrue(html.contains("</td><td>tail</td></tr>"), "Trailing column must split intact")
    XCTAssertFalse(html.contains("<code>"), "Unmatched distinct backtick runs must not emit <code>")
  }

  // MARK: - Group 3: Escaped Backticks & Backslashes Around Code Spans

  func testClientEscapedBacktickBeforeCodeSpanAndBackslashInsideCodeSpan() {
    // Escaped leading backtick leaves one opening backtick that matches the closing run.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"\``foo`"#),
      "<p>`<code>foo</code></p>")

    // Multi-backtick escaped leading backtick leaves two opening backticks.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"\```foo``"#),
      "<p>`<code>foo</code></p>")

    // Backslash inside a code span is literal and does not escape the closing backtick.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"`a\`"#),
      "<p><code>a\\</code></p>")

    // Escaped single backtick does not open a code span.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"\`foo`"#),
      "<p>`foo`</p>")

    // Escaped backslash before a code span leaves the backtick active.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"\\`foo`"#),
      "<p>\\<code>foo</code></p>")

    // Longer backtick run preceded by backslash inside an unclosed length-1 span stays literal.
    XCTAssertEqual(
      MarkdownRenderer.renderClient(#"`a\``"#),
      "<p>`a``</p>")
  }

  // MARK: - Group 4: Finding #24 (CommonMark §6.2 Delimiter-Stack Emphasis)

  func testClientNestedEmphasisEndingInTripleDelimitersAndCrossNesting() {
    // Primary reproducer #24: outer strong wrapping inner em ending in `***`.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("**bold *inner***"),
      "<p><strong>bold <em>inner</em></strong></p>")

    // Outer em wrapping inner strong ending in `***`.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("*italic **inner***"),
      "<p><em>italic <strong>inner</strong></em></p>")

    // Equivalent underscore forms.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("__bold _inner___"),
      "<p><strong>bold <em>inner</em></strong></p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("_italic __inner___"),
      "<p><em>italic <strong>inner</strong></em></p>")

    // Mixed `*` and `_` nesting.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("**bold _inner_**"),
      "<p><strong>bold <em>inner</em></strong></p>")

    // Triple delimiters opening and closing together and staggered.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("***bold italic***"),
      "<p><em><strong>bold italic</strong></em></p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("***bold** italic*"),
      "<p><em><strong>bold</strong> italic</em></p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("***italic* bold**"),
      "<p><strong><em>italic</em> bold</strong></p>")

    // Cross-nested delimiters must never emit malformed interleaved tags.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("*a _b* c_"),
      "<p><em>a _b</em> c_</p>")

    // Extra unmatched leading/trailing delimiters stay outside balanced tags.
    XCTAssertEqual(
      MarkdownRenderer.renderClient("**bold *inner****"),
      "<p><strong>bold <em>inner</em></strong>*</p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("****bold *inner***"),
      "<p>**<strong>bold <em>inner</em></strong></p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("***bold** *italic***"),
      "<p><em><strong>bold</strong> <em>italic</em></em>*</p>")

    // CommonMark §6.2 rules 9 & 10 (multiple-of-3 intraword delimiter runs).
    XCTAssertEqual(
      MarkdownRenderer.renderClient("a*b**c*d"),
      "<p>a<em>b**c</em>d</p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("foo**bar*baz*qux"),
      "<p>foo**bar<em>baz</em>qux</p>")
    XCTAssertEqual(
      MarkdownRenderer.renderClient("a**b*c*d**e"),
      "<p>a<strong>b<em>c</em>d</strong>e</p>")
  }

  func testClientAdversarialEmphasisRunsStayLinear() {
    let stars20k = String(repeating: "*", count: 20_000)
    let unmatchedOpenersAndClosers =
      String(repeating: "**a ", count: 10_000) + String(repeating: "b_ ", count: 10_000)
    let deeplyNestedPair =
      String(repeating: "*", count: 5_000) + "a" + String(repeating: "*", count: 5_000)

    let start = Date()
    let inlineStars = MarkdownRenderer.renderClient("prefix " + stars20k + " suffix")
    let attachedStars = MarkdownRenderer.renderClient("a" + stars20k + "b")
    let crossUnmatched = MarkdownRenderer.renderClient(unmatchedOpenersAndClosers)
    let deepHTML = MarkdownRenderer.renderClient(deeplyNestedPair)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Adversarial emphasis cases took too long: \(elapsed)s")
    XCTAssertFalse(inlineStars.contains("<em>"))
    XCTAssertFalse(inlineStars.contains("<strong>"))
    XCTAssertFalse(attachedStars.contains("<em>"))
    XCTAssertFalse(attachedStars.contains("<strong>"))
    XCTAssertFalse(crossUnmatched.contains("<em>"))
    XCTAssertFalse(crossUnmatched.contains("<strong>"))
    XCTAssertTrue(deepHTML.hasPrefix("<p><strong>"))
    XCTAssertTrue(deepHTML.hasSuffix("</strong></p>"))
  }
}
