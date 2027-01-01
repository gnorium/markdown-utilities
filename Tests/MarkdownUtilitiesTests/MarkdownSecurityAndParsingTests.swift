import XCTest
@testable import MarkdownUtilities

final class MarkdownSecurityAndParsingTests: XCTestCase {

  // MARK: - Unicode combining-mark HTML and attribute escaping

  func testCombiningMarkAfterQuoteCannotBreakOutOfHTMLAttributes() {
    let imgPayload = "![x\"\u{034F} onerror=alert(1) x=\"](/missing)"
    for html in [MarkdownRenderer.render(imgPayload), MarkdownRenderer.renderClient(imgPayload)] {
      XCTAssertTrue(html.contains("&quot;\u{034F}"), html)
      XCTAssertFalse(html.contains("alt=\"x\"\u{034F}"), html)
      XCTAssertFalse(html.contains("\" onerror="), html)
    }

    let inlineImgPayload = "Before ![x\"\u{034F} onerror=alert(1) x=\"](/missing) after"
    for html in [
      MarkdownRenderer.render(inlineImgPayload),
      MarkdownRenderer.renderClient(inlineImgPayload),
    ] {
      XCTAssertTrue(html.contains("&quot;\u{034F}"), html)
      XCTAssertFalse(html.contains("\" onerror="), html)
    }

    let linkTitlePayload = "[ok](/doc \"t\\\"\u{0301} onclick=alert(1)\")"
    for html in [
      MarkdownRenderer.render(linkTitlePayload),
      MarkdownRenderer.renderClient(linkTitlePayload),
    ] {
      XCTAssertTrue(html.contains("&quot;\u{0301}"), html)
      XCTAssertFalse(html.contains("\" onclick="), html)
    }

    let videoPayload = "Before @[x\"\u{034F} onerror=alert(1)](/v.mp4) after"
    for html in [
      MarkdownRenderer.render(videoPayload),
      MarkdownRenderer.renderClient(videoPayload),
    ] {
      XCTAssertTrue(html.contains("&quot;\u{034F}"), html)
      XCTAssertFalse(html.contains("\" onerror="), html)
    }

    let fencePayload = "```swift\"\u{034F} onclick=alert(1)\nlet x = 1\n```"
    for html in [
      MarkdownRenderer.render(fencePayload),
      MarkdownRenderer.renderClient(fencePayload),
    ] {
      XCTAssertTrue(html.contains("&quot;\u{034F}"), html)
      XCTAssertFalse(html.contains("\" onclick="), html)
    }
  }

  func testCombiningMarkAfterHTMLMetacharactersStillEscapesTextAndFallbacks() {
    let combiningText = "a <\u{0338} b >\u{0338} c &\u{0301} \"\u{034F} '\u{0301}"
    let serverHTML = MarkdownRenderer.render(combiningText)
    let clientHTML = MarkdownRenderer.renderClient(combiningText)
    for html in [serverHTML, clientHTML] {
      XCTAssertTrue(html.contains("&lt;\u{0338}"), html)
      XCTAssertTrue(html.contains("&gt;\u{0338}"), html)
      XCTAssertTrue(html.contains("&amp;\u{0301}"), html)
      XCTAssertTrue(html.contains("&quot;\u{034F}"), html)
      XCTAssertTrue(html.contains("&#39;\u{0301}"), html)
    }

    // Custom codeBlock callback receives byte-escaped code even with combining marks.
    var receivedCode = ""
    let fenced = "```tex\na <\u{0338} b >\u{0338} &\u{0301} \"\u{034F} '\u{0301}\n```"
    _ = MarkdownRenderer.render(fenced) { _, escapedCode in
      receivedCode = escapedCode
      return "<pre>\(escapedCode)</pre>"
    }
    XCTAssertEqual(receivedCode, "a &lt;\u{0338} b &gt;\u{0338} &amp;\u{0301} &quot;\u{034F} &#39;\u{0301}")

    // Bounded plain-text fallback (deep blockquote nesting) also escapes combining-mark metacharacters.
    let deepPrefix = String(repeating: "> ", count: MarkdownRenderer.maxServerNestingDepth + 4)
    let fallbackHTML = MarkdownRenderer.render("\(deepPrefix)<\u{0338} >\u{0338} &\u{0301} \"\u{034F} '\u{0301}")
    XCTAssertTrue(fallbackHTML.contains("&lt;\u{0338}"), fallbackHTML)
    XCTAssertTrue(fallbackHTML.contains("&gt;\u{0338}"), fallbackHTML)
    XCTAssertTrue(fallbackHTML.contains("&amp;\u{0301}"), fallbackHTML)
    XCTAssertTrue(fallbackHTML.contains("&quot;\u{034F}"), fallbackHTML)
    XCTAssertTrue(fallbackHTML.contains("&#39;\u{0301}"), fallbackHTML)
  }

  // MARK: - CR + combining mark line-ending normalization

  func testCarriageReturnWithCombiningMarkNormalizesBeforeNestingGuardAndSourceIndex() {
    // Prefixing deeply nested inline markup with a closing fence terminated by `\r\u{0301}`
    // must still close the fence in `exceedsInlineNestingLimit` and trigger the safe fallback.
    let deepInline = String(repeating: "**", count: 300) + "x" + String(repeating: "**", count: 300)
    let payload = "```\n```\r\u{0301}\n\(deepInline)"
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety("```\n```\n\u{0301}\n\(deepInline)"))
    let rendered = MarkdownRenderer.render(payload)
    XCTAssertFalse(rendered.contains("<strong>"), "Deep inline after \\r\\u{0301} fence close must use bounded fallback")
    XCTAssertTrue(rendered.contains("<p>"), rendered)

    // `\r\u{0301}` on an earlier line must not desynchronize `ServerSourceIndex` for
    // subsequent heading IDs, tight lists, or escaped video markers.
    let syncedDoc = "intro\r\u{0301}\n# Title {#sec-1}\n\n- a\n- b\n\n\\@[Clip](/v.mp4)"
    let html = MarkdownRenderer.render(syncedDoc)
    XCTAssertTrue(html.contains("<h2 id=\"sec-1\">Title</h2>"), html)
    XCTAssertTrue(html.contains("<ul>\n<li>a</li>\n<li>b</li>\n</ul>"), html)
    XCTAssertTrue(html.contains("<p>@<a href=\"/v.mp4\">Clip</a></p>"), html)
    XCTAssertFalse(html.contains("<video"), html)

    let plain = MarkdownRenderer.plainText("line1\r\u{0301}line2")
    XCTAssertTrue(plain.contains("line1"), plain)
    XCTAssertTrue(plain.contains("line2"), plain)
  }

  // MARK: - Client table combined colspan (`||`) and rowspan (`^`)

  func testClientTableCombinedColspanAndRowspanAvoidsCorruptedSpans() {
    // Case 1: `^` directly below a `||`-absorbed cell must not mutate the unemitted cell
    // or drop itself to leave a missing-cell hole.
    let caretBelowColspan = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | A || C |
      | D | ^ | F |
      """
    let html1 = MarkdownRenderer.renderClient(caretBelowColspan)
    XCTAssertEqual(
      html1,
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\">A</td><td>C</td></tr><tr><td>D</td><td>^</td><td>F</td></tr></tbody></table></div>"
    )

    // Case 2: `^ ||` spans 2 columns below a 1-column `A`, so mismatched widths must
    // refuse to rowspan-merge rather than drop columns or corrupt the 3-column grid.
    let colspanAfterCaret = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | A | B | C |
      | ^ || D |
      """
    let html2 = MarkdownRenderer.renderClient(colspanAfterCaret)
    XCTAssertEqual(
      html2,
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td>A</td><td>B</td><td>C</td></tr><tr><td colspan=\"2\">^</td><td>D</td></tr></tbody></table></div>"
    )

    // Case 3: 3-row table where a middle `||` blocks `^` from leapfrogging to row 0.
    let blockedLeapfrogRow = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | X | Y | Z |
      | A || C |
      | D | ^ | F |
      """
    let html3 = MarkdownRenderer.renderClient(blockedLeapfrogRow)
    XCTAssertFalse(html3.contains("rowspan=\"2\">Y"), html3)
    XCTAssertTrue(html3.contains("<tr><td>D</td><td>^</td><td>F</td></tr>"), html3)

    // Case 4: 3-column row where middle `^ ||` has mismatched width below `B`:
    // `||` merges into `^` (never leapfrogging to `X`) and refuses to rowspan-merge into `B`.
    let blockedLeapfrogCol = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | A | B | C |
      | X | ^ ||
      """
    let html4 = MarkdownRenderer.renderClient(blockedLeapfrogCol)
    XCTAssertFalse(html4.contains("colspan=\"2\">X"), html4)
    XCTAssertTrue(html4.contains("<tr><td>X</td><td colspan=\"2\">^</td></tr>"), html4)
  }

  // MARK: - Client multi-table cumulative Phase 1/2 memory byte budget

  func testClientMultiTableCumulativeByteBudgetCapsBufferedTables() {
    // Each table has ~1.1 MiB of raw buffered row bytes (under the 2 MiB single-table
    // cap) while trimming to tiny `<td></td>` HTML (~300 B total). Without decrementing
    // the Phase 1/2 parse byte budget across tables, all three tables would buffer in
    // the AST (~3.3 MiB) and render as 3 `<table>` elements.
    let paddedCell = String(repeating: " ", count: 55_000)
    let rows = Array(repeating: "|\(paddedCell)|", count: 20).joined(separator: "\n")
    let oneTable = "| H |\n| --- |\n\(rows)"
    let md = [oneTable, oneTable, oneTable].joined(separator: "\n\n")

    let html = MarkdownRenderer.renderClient(md)
    let tableCount = html.components(separatedBy: "<table>").count - 1
    XCTAssertEqual(tableCount, 1, "Cumulative Phase 1/2 parse byte budget must cap buffered tables at 2 MiB")
    XCTAssertTrue(html.contains("<p>| H |"), "Overflowing tables must fall back to paragraph text")
  }

  // MARK: - CommonMark §6.3 angle-bracket link destination space preservation

  func testClientAngleBracketLinkDestinationPreservesSpacesLikeServer() {
    // Leading/trailing spaces inside `<...>` are percent-encoded, NOT trimmed,
    // so `< https://example.com >` becomes `%20https://...` (unsafe scheme) on both.
    let spacedScheme = "[x](< https://example.com >)"
    let serverSpaced = MarkdownRenderer.render(spacedScheme)
    let clientSpaced = MarkdownRenderer.renderClient(spacedScheme)
    XCTAssertFalse(serverSpaced.contains("href="), serverSpaced)
    XCTAssertFalse(clientSpaced.contains("href="), clientSpaced)
    XCTAssertEqual(clientSpaced, serverSpaced)

    // Relative path with leading/trailing spaces inside `<...>` encodes spaces identically.
    let spacedRelative = "[x](< /docs/a b >)"
    let serverRel = MarkdownRenderer.render(spacedRelative)
    let clientRel = MarkdownRenderer.renderClient(spacedRelative)
    XCTAssertEqual(serverRel, "<p><a href=\"%20/docs/a%20b%20\">x</a></p>")
    XCTAssertEqual(clientRel, serverRel)
  }

  // MARK: - Indented code blocks in `exceedsInlineNestingLimit`

  func testIndentedCodeBlockDoesNotTriggerInlineNestingLimit() {
    let nestedBrackets = String(repeating: "[", count: 200) + "x" + String(repeating: "]", count: 200)
    let indentedCode = "    \(nestedBrackets)"
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(indentedCode))
    let html = MarkdownRenderer.render(indentedCode)
    XCTAssertTrue(html.contains("<pre><code class=\"language-plaintext\">"), html)

    // Inside a blockquote, 4-space indented code is also skipped by inline nesting check.
    let quotedIndentedCode = ">     \(nestedBrackets)"
    XCTAssertFalse(MarkdownRenderer.exceedsServerNestingSafety(quotedIndentedCode))

    // Indented continuation of an open paragraph IS still parsed as inline Markdown,
    // so deep inline nesting there must still trigger the safety guard.
    let paraContinuation = "Paragraph line\n    \(nestedBrackets)"
    XCTAssertTrue(MarkdownRenderer.exceedsServerNestingSafety(paraContinuation))
  }

  // MARK: - `ServerSourceIndex.isUnescapedTrailingAt` anchored column matching

  func testEscapedVideoMarkerAfterEarlierAtBracketOnSameLineDoesNotRenderVideo() {
    let cases: [String] = [
      "See `@[` and \\@[Clip](/v.mp4)",
      ">   first line\n> `@[` and \\@[Clip](/v.mp4)",
      ">   first line\n> @[First](/a.mp4) and \\@[Second](/b.mp4)",
      "-   first line\n  `@[` and \\@[Clip](/v.mp4)",
      "&#64;[Entity](/v.mp4)",
      ">   first line\n> &#64;[Entity](/v.mp4)",
    ]

    for md in cases {
      let html = MarkdownRenderer.render(md)
      XCTAssertFalse(
        html.contains("src=\"/v.mp4\"") || html.contains("src=\"/b.mp4\""),
        "Escaped/entity video marker falsely rendered as <video> for: \(md)\nOutput: \(html)"
      )
      XCTAssertTrue(
        html.contains("href=\"/v.mp4\"") || html.contains("href=\"/b.mp4\""),
        "Escaped/entity marker should remain an <a> link for: \(md)\nOutput: \(html)"
      )
    }

    // Unescaped `@[First](/a.mp4)` on the shifted blockquote continuation line still renders `<video>`,
    // and double-backslash `\\@[Clip](/v.mp4)` is an escaped backslash + unescaped `@` -> `<video>`.
    let mixedBlockquote = ">   first line\n> @[First](/a.mp4) and \\@[Second](/b.mp4)"
    let mixedHTML = MarkdownRenderer.render(mixedBlockquote)
    XCTAssertTrue(mixedHTML.contains("<video controls src=\"/a.mp4\""), mixedHTML)
    XCTAssertTrue(mixedHTML.contains("@<a href=\"/b.mp4\">Second</a>"), mixedHTML)

    let escapedBackslash = ">   first line\n> \\\\@[Clip](/v.mp4)"
    let escapedBackslashHTML = MarkdownRenderer.render(escapedBackslash)
    XCTAssertTrue(escapedBackslashHTML.contains("<video controls src=\"/v.mp4\""), escapedBackslashHTML)
  }

  // MARK: - GFM alert detection boundaries and leading `<br>`

  func testGFMAlertsRejectEscapedOrPrefixedMarkersAndOmitStrayLeadingBreak() {
    // Escaped and non-boundary markers must stay ordinary blockquotes.
    for nonAlert in [
      "> \\[!NOTE] escaped bracket",
      "> [\\!NOTE] escaped bang",
      "> [!NOTE\\] escaped close",
      "> &#91;!NOTE] entity bracket",
      "> [!NOTE]foo",
      "> [!NOTE]: colon",
      "> [!NOTE]*em*",
      "> [!NOTE]\u{0301}",
    ] {
      let html = MarkdownRenderer.render(nonAlert)
      XCTAssertFalse(html.contains("markdown-alert"), "False alert match for: \(nonAlert)\nOutput: \(html)")
      XCTAssertTrue(html.hasPrefix("<blockquote>\n"), "Expected plain blockquote for: \(nonAlert)\nOutput: \(html)")
    }

    // Standard multi-line alert omits the stray leading `<br>`.
    let multiline = "> [!NOTE]\n> Body line 1\n> Body line 2"
    XCTAssertEqual(
      MarkdownRenderer.render(multiline),
      "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<p>Body line 1<br>Body line 2</p>\n</blockquote>"
    )

    // Trailing spaces creating a LineBreak after the marker also omit any stray `<br>`.
    let hardBreakAfterMarker = "> [!TIP]  \n> Helpful body"
    XCTAssertEqual(
      MarkdownRenderer.render(hardBreakAfterMarker),
      "<blockquote class=\"markdown-alert markdown-alert-tip\">\n<span class=\"markdown-alert-icon\">💡</span>\n<p>Helpful body</p>\n</blockquote>"
    )

    // Marker followed by a blank quote line and a second paragraph emits no empty `<p></p>`.
    let separateParagraph = "> [!WARNING]\n>\n> Careful now"
    XCTAssertEqual(
      MarkdownRenderer.render(separateParagraph),
      "<blockquote class=\"markdown-alert markdown-alert-warning\">\n<span class=\"markdown-alert-icon\">⚠️</span>\n<p>Careful now</p>\n</blockquote>"
    )

    // Same-line alert text preserves trailing space before inline code.
    let sameLine = "> [!IMPORTANT] See `x` now"
    XCTAssertEqual(
      MarkdownRenderer.render(sameLine),
      "<blockquote class=\"markdown-alert markdown-alert-important\">\n<span class=\"markdown-alert-icon\">📢</span>\n<p>See <code>x</code> now</p>\n</blockquote>"
    )

    // Nested alerts render independently without leaking prefix-stripping state.
    let nested = "> [!NOTE]\n> > [!CAUTION]\n> > Inner text"
    let nestedHTML = MarkdownRenderer.render(nested)
    XCTAssertEqual(
      nestedHTML,
      "<blockquote class=\"markdown-alert markdown-alert-note\">\n<span class=\"markdown-alert-icon\">ℹ️</span>\n<blockquote class=\"markdown-alert markdown-alert-caution\">\n<span class=\"markdown-alert-icon\">🛑</span>\n<p>Inner text</p>\n</blockquote>\n</blockquote>"
    )
  }
}
