import Foundation
import XCTest
@testable import MarkdownUtilities

/// Wave 48 Track A (WP-48B, F01): Verifies iterative stack-safe Markdown nesting
/// pre-scans (`exceedsNestingLimit`), bounded plain-text fallback on SERVER
/// `render`, and early-stop `plainText(_:maxCharacters:)` previews.
final class Wave48MarkdownStackSafetyTests: XCTestCase {

  // MARK: - 1. Block-quote & container nesting depth boundary

  func testExceedsNestingLimitBoundaryAt32And33BlockQuotes() {
    let exactMaxSpaced = String(repeating: "> ", count: MarkdownRenderer.maxServerNestingDepth) + "ok"
    let overMaxSpaced = String(repeating: "> ", count: MarkdownRenderer.maxServerNestingDepth + 1) + "deep"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(exactMaxSpaced))
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(overMaxSpaced))

    let exactMaxCompact = String(repeating: ">", count: MarkdownRenderer.maxServerNestingDepth) + "ok"
    let overMaxCompact = String(repeating: ">", count: MarkdownRenderer.maxServerNestingDepth + 1) + "deep"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(exactMaxCompact))
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(overMaxCompact))

    // Normal depth-32 block quote still renders through Swift Markdown.
    let rendered32 = MarkdownRenderer.render(exactMaxSpaced)
    XCTAssertTrue(rendered32.contains("<blockquote>"), rendered32)
    XCTAssertTrue(rendered32.contains("ok"), rendered32)
  }

  func testExceedsNestingLimitIgnoresFencedCodeBlocks() {
    let fencedBackticks = "```text\n" + String(repeating: "> ", count: 50_000) + "code\n```"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(fencedBackticks))
    let renderedFence = MarkdownRenderer.render(fencedBackticks)
    XCTAssertTrue(renderedFence.hasPrefix("<pre><code class=\"language-text\">"), renderedFence)
    XCTAssertFalse(renderedFence.contains("<blockquote>"), renderedFence)

    let fencedTildes = "~~~\n" + String(repeating: ">", count: 50_000) + "\n~~~"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(fencedTildes))

    // Fenced code block inside an outer block quote is also ignored.
    let quotedFence = """
      > > ```
      > > \(String(repeating: ">", count: 100))
      > > ```
      """
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(quotedFence))

    // Ending the enclosing block quote closes the unclosed fence so subsequent deep nesting is caught.
    let closedByQuoteEnd = """
      > ```
      > inside
      normal line
      \(String(repeating: "> ", count: MarkdownRenderer.maxServerNestingDepth + 1))outside
      """
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(closedByQuoteEnd))
  }

  func testExceedsNestingLimitNestedListsFlatListsAndThematicBreaks() {
    // 200 flat top-level items stay at nesting depth 1.
    let flatList = (1...200).map { "- item \($0)" }.joined(separator: "\n")
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(flatList))

    // Indented nested list right at maxServerNestingDepth vs +1.
    let nested32 = (0..<MarkdownRenderer.maxServerNestingDepth)
      .map { String(repeating: "  ", count: $0) + "- level \($0)" }
      .joined(separator: "\n")
    let nested33 = (0...MarkdownRenderer.maxServerNestingDepth)
      .map { String(repeating: "  ", count: $0) + "- level \($0)" }
      .joined(separator: "\n")
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(nested32))
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(nested33))

    // Interleaved single-line block quotes and list items.
    let interleaved = String(repeating: "> - ", count: 17) + "deep"
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(interleaved))

    // Thematic break (`- - - ...`) takes precedence over list items and is depth 0.
    let thematic = Array(repeating: "-", count: 50).joined(separator: " ")
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(thematic))
  }

  // MARK: - 2. Stack-safe rendering & plainText on 50,000 nested block quotes

  func test50000NestedBlockQuotesRenderAndPlainTextSafelyWithoutStackOverflow() {
    let deep = String(repeating: "> ", count: 50_000) + "Hello <script>alert(1)</script>"
    XCTAssertTrue(MarkdownRenderer.exceedsNestingLimit(deep))

    let renderStart = Date()
    let html = MarkdownRenderer.render(deep)
    let renderElapsed = Date().timeIntervalSince(renderStart)

    XCTAssertLessThan(renderElapsed, 2.0, "Deep blockquote fallback render took too long: \(renderElapsed)s")
    XCTAssertTrue(html.hasPrefix("<p>"), html)
    XCTAssertTrue(html.hasSuffix("</p>"), html)
    XCTAssertTrue(html.contains("Hello"), html)
    XCTAssertTrue(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"), html)
    XCTAssertFalse(html.contains("<script>"), html)
    XCTAssertFalse(html.contains("<blockquote>"), html)

    let plainStart = Date()
    let plain = MarkdownRenderer.plainText(deep)
    let plainElapsed = Date().timeIntervalSince(plainStart)

    XCTAssertLessThan(plainElapsed, 2.0, "Deep blockquote plainText took too long: \(plainElapsed)s")
    XCTAssertEqual(plain, "Hello <script>alert(1)</script>")

    let truncated = MarkdownRenderer.plainText(deep, maxCharacters: 12)
    XCTAssertEqual(truncated, "Hello <scrip")
  }

  func testDeepNestedFallbackPreservesParagraphAndLineBreaksSafely() {
    let prefix = String(repeating: "> ", count: 40)
    let md = "\(prefix)First line\n\(prefix)Second line\n\n\(prefix)## Heading\n\(prefix)Third & final"
    let html = MarkdownRenderer.render(md)
    XCTAssertEqual(
      html,
      "<p>\(String(repeating: "&gt; ", count: 40))First line<br>\(String(repeating: "&gt; ", count: 40))Second line</p>\n<p>\(String(repeating: "&gt; ", count: 40))## Heading<br>\(String(repeating: "&gt; ", count: 40))Third &amp; final</p>")

    let plain = MarkdownRenderer.plainText(md)
    XCTAssertEqual(plain, "First line Second line Heading Third & final")
  }

  func testDeeplyNestedInlineEmphasisRendersSafelyWithoutStackOverflow() {
    let deepStars = String(repeating: "*", count: 5_000) + "payload" + String(repeating: "*", count: 5_000)
    let html = MarkdownRenderer.render(deepStars)
    XCTAssertTrue(html.hasPrefix("<p>"), html)
    XCTAssertTrue(html.contains("payload"), html)
    XCTAssertFalse(html.contains("<strong><strong><strong>"), html)

    let plain = MarkdownRenderer.plainText(deepStars, maxCharacters: 20)
    XCTAssertEqual(plain.count, 20)
  }

  // MARK: - 3. Early-stop plainText(_:maxCharacters:) parity & performance

  func testPlainTextMaxCharactersMatchesFullPrefixExactly() {
    let sample = "**Bold** and [a link](https://x.test) and `code`\n\n- item\n\nCafé लंगर — tail"
    let full = MarkdownRenderer.plainText(sample)
    XCTAssertEqual(full, "Bold and a link and code item Café लंगर — tail")
    XCTAssertEqual(MarkdownRenderer.plainText(sample, maxCharacters: 500), full)
    XCTAssertEqual(MarkdownRenderer.plainText(sample, maxCharacters: 0), "")

    for limit in [1, 4, 5, 10, 25, full.count - 1, full.count, full.count + 5] {
      XCTAssertEqual(
        MarkdownRenderer.plainText(sample, maxCharacters: limit),
        String(full.prefix(limit)),
        "Mismatch at maxCharacters=\(limit)")
    }

    // Space-boundary precision: trailing whitespace is never emitted, internal space is preserved when next char exists.
    XCTAssertEqual(MarkdownRenderer.plainText("abc def", maxCharacters: 3), "abc")
    XCTAssertEqual(MarkdownRenderer.plainText("abc def", maxCharacters: 4), "abc ")
    XCTAssertEqual(MarkdownRenderer.plainText("abc   ", maxCharacters: 4), "abc")
  }

  func testPlainText500CharPreviewOn100KBDocumentIsFastAndExact() {
    let paragraphs = (0..<500).map { i in
      "Paragraph \(i) with **bold**, *italic*, and [link \(i)](https://example.com/\(i)) plus `code_\(i)`."
    }
    let huge = paragraphs.joined(separator: "\n\n")
    XCTAssertGreaterThan(huge.utf8.count, 40_000)

    let start = Date()
    let preview = MarkdownRenderer.plainText(huge, maxCharacters: 500)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "500-char preview on huge markdown took too long: \(elapsed)s")
    XCTAssertEqual(preview.count, 500)
    XCTAssertEqual(preview, String(MarkdownRenderer.plainText(huge).prefix(500)))

    // Reference-style link at the bottom of a large document still resolves cleanly.
    let refDoc = "See [Hamlet Q1]\n\n" + huge + "\n\n[Hamlet Q1]: https://example.com/q1"
    let refPreview = MarkdownRenderer.plainText(refDoc, maxCharacters: 500)
    XCTAssertTrue(refPreview.hasPrefix("See Hamlet Q1 Paragraph 0"), refPreview)
  }
}
