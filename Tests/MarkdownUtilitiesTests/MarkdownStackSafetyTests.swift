import Foundation
import XCTest
@testable import MarkdownUtilities

/// Verifies iterative stack-safe Markdown nesting
/// pre-scans (`exceedsNestingLimit`), bounded plain-text fallback on SERVER
/// `render`, and early-stop `plainText(_:maxCharacters:)` previews.
final class MarkdownStackSafetyTests: XCTestCase {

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

  // MARK: - 4. HTML block, container-scoped fence, and Unicode/dual-flanking inline guards

  func testHTMLBlocksPreventFencesInsideHTMLFromBypassingBlockAndInlineNestingGuards() {
    let deepBlockQuotes = String(repeating: "> ", count: MarkdownRenderer.maxServerNestingDepth + 8) + "boom"
    let deepInlineStars = String(repeating: "*", count: 5_000) + "payload" + String(repeating: "*", count: 5_000)

    // CommonMark §4.6 types 1–7 containing unclosed fences must not flip `inFence = true`.
    let htmlWrappers: [(name: String, prefix: String)] = [
      ("type 1 <pre>", "<pre>\n```\n</pre>\n"),
      ("type 2 comment", "<!--\n```\n-->\n"),
      ("type 3 processing instruction", "<?\n```\n?>\n"),
      ("type 4 declaration", "<!DOCTYPE\n```\n>\n"),
      ("type 5 CDATA", "<![CDATA[\n```\n]]>\n"),
      ("type 6 block tag", "<div>\n```\n\n"),
      ("type 7 standalone open tag", "<span>\n```\n\n"),
      ("quoted comment", "> <!--\n> ```\n> -->\n"),
    ]
    for wrapper in htmlWrappers {
      let blockPayload = wrapper.prefix + deepBlockQuotes
      XCTAssertTrue(
        MarkdownRenderer.exceedsNestingLimit(blockPayload),
        "Block nesting guard bypassed via \(wrapper.name)")
      XCTAssertTrue(
        MarkdownRenderer.exceedsServerNestingSafety(blockPayload),
        "Server nesting safety bypassed via \(wrapper.name)")

      let inlinePayload = wrapper.prefix + deepInlineStars
      XCTAssertTrue(
        MarkdownRenderer.exceedsServerNestingSafety(inlinePayload),
        "Inline nesting guard bypassed via \(wrapper.name)")
      let rendered = MarkdownRenderer.render(inlinePayload)
      XCTAssertFalse(rendered.contains("<strong><strong><strong>"), "Unexpected recursive emphasis for \(wrapper.name)")
    }

    // Valid markdown: a same-line closed comment followed by a real fenced code block stays allowed.
    let validCommentThenFence = "<!-- ok -->\n```\n" + String(repeating: "> ", count: 1_000) + "code\n```"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(validCommentThenFence))
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(validCommentThenFence))
    XCTAssertTrue(MarkdownRenderer.render(validCommentThenFence).contains("<pre><code>"))

    // Valid markdown: type-7 tag cannot interrupt a paragraph, so the following fence opens normally.
    let paragraphThenSpanThenFence =
      "Hello paragraph\n<span>\n```\n" + String(repeating: "> ", count: 1_000) + "code\n```"
    XCTAssertFalse(MarkdownRenderer.exceedsNestingLimit(paragraphThenSpanThenFence))
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(paragraphThenSpanThenFence))
  }

  func testUnclosedFenceInsideContainerClosesAtContainerEndForInlineNestingGuard() {
    let deepStars = String(repeating: "*a ", count: 5_000) + String(repeating: " a*", count: 5_000)

    // Unclosed fence inside blockquote closed by blank line or unquoted continuation.
    let quoteFenceBlank = "> ```\n\n" + deepStars
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(quoteFenceBlank))
    let renderedQuoteBlank = MarkdownRenderer.render(quoteFenceBlank)
    XCTAssertFalse(renderedQuoteBlank.contains("<em><em><em>"), renderedQuoteBlank)

    let quoteFenceImmediate = "> ```\n" + deepStars
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(quoteFenceImmediate))

    // Unclosed fence inside list item closed when dedenting back to column 0.
    let listFenceDedented = "- item\n  ```\n\n" + deepStars
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(listFenceDedented))

    // Valid markdown: properly enclosed fenced code block inside a block quote still renders as code.
    let validQuotedFence = "> ```\n> " + deepStars + "\n> ```"
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(validQuotedFence))
    let renderedValid = MarkdownRenderer.render(validQuotedFence)
    XCTAssertTrue(renderedValid.contains("<blockquote>"), renderedValid)
    XCTAssertTrue(renderedValid.contains("<pre><code>"), renderedValid)
  }

  func testUnicodeWhitespacePunctuationAndDualFlankingCannotBypassInlineNestingGuard() {
    // Non-breaking space (U+00A0) around `*` and `_` delimiters.
    let nbspStars =
      String(repeating: "\u{00A0}*a", count: 5_000) + String(repeating: "a*\u{00A0}", count: 5_000)
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(nbspStars))
    let renderedNbspStars = MarkdownRenderer.render(nbspStars)
    XCTAssertFalse(renderedNbspStars.contains("<em><em><em>"), renderedNbspStars)

    let nbspUnders =
      String(repeating: "\u{00A0}_a", count: 5_000) + String(repeating: "a_\u{00A0}", count: 5_000)
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(nbspUnders))

    // Unicode punctuation (Arabic comma U+060C) around `_` delimiters.
    let arabicCommaUnders =
      String(repeating: "،_a", count: 5_000) + String(repeating: "a_،", count: 5_000)
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(arabicCommaUnders))

    // Dual-flanking intraword rule-of-3 and GFM tilde runs cannot shrink active depth.
    let dualFlankingStars =
      String(repeating: "a**b*c", count: 500) + String(repeating: "c*b**a", count: 500)
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(dualFlankingStars))

    let dualFlankingTildes =
      String(repeating: "a~b~~c", count: 500) + String(repeating: "c~~b~a", count: 500)
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(dualFlankingTildes))

    // Normal valid markdown stays well under the nesting limit and renders emphasis normally.
    let manySequentialEmphasis = (0..<200).map { "*word\($0)*" }.joined(separator: " ")
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(manySequentialEmphasis))
    XCTAssertTrue(MarkdownRenderer.render(manySequentialEmphasis).contains("<em>word0</em>"))

    let manySnakeCase = (0..<200).map { "alpha_beta_\($0)" }.joined(separator: " ")
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(manySnakeCase))
    XCTAssertEqual(MarkdownRenderer.render("نص،_مهم_"), "<p>نص،<em>مهم</em></p>")
  }
}
