import Foundation
import XCTest
@testable import MarkdownUtilities

final class Wave58MarkdownParityAndVideoTests: XCTestCase {

  // MARK: - F25: Overflow-safe plainText preview slicing and nesting depth bounds

  func testExtremeMaxCharactersDoNotOverflowOrTrap() {
    XCTAssertEqual(MarkdownRenderer.plainText("hello world", maxCharacters: Int.max), "hello world")
    XCTAssertEqual(
      MarkdownRenderer.plainText("hello world", maxCharacters: Int.max / 16 + 1),
      "hello world")
    XCTAssertEqual(
      MarkdownRenderer.plainText("hello world", maxCharacters: Int.max / 4 + 1),
      "hello world")
    XCTAssertEqual(MarkdownRenderer.plainText("hello world", maxCharacters: Int.min), "")
    XCTAssertEqual(MarkdownRenderer.render("x"), "<p>x</p>")
  }

  // MARK: - F26: Grapheme-safe plainText truncation across inline boundaries

  func testPlainTextTruncationPreservesExtendedGraphemeClustersAcrossInlineNodes() {
    // Combining acute accent (U+0301) attached across code-span / emphasis boundaries.
    let codeCombining = "`a`\u{0301}"
    XCTAssertEqual(MarkdownRenderer.plainText(codeCombining, maxCharacters: 1), "a\u{0301}")

    let codeCombiningTail = "`a`\u{0301}b"
    XCTAssertEqual(MarkdownRenderer.plainText(codeCombiningTail, maxCharacters: 1), "a\u{0301}")
    XCTAssertEqual(MarkdownRenderer.plainText(codeCombiningTail, maxCharacters: 2), "a\u{0301}b")

    let emCombining = "*e*\u{0301}x"
    XCTAssertEqual(MarkdownRenderer.plainText(emCombining, maxCharacters: 1), "e\u{0301}")

    // Regional indicator pair (US flag) split across an inline boundary.
    let splitFlag = "`\u{1F1FA}`\u{1F1F8}x"
    XCTAssertEqual(
      MarkdownRenderer.plainText(splitFlag, maxCharacters: 1),
      "\u{1F1FA}\u{1F1F8}")

    // ZWJ emoji sequence split across an inline boundary.
    let splitZWJ = "`\u{1F469}`\u{200D}\u{1F52C}x"
    XCTAssertEqual(
      MarkdownRenderer.plainText(splitZWJ, maxCharacters: 1),
      "\u{1F469}\u{200D}\u{1F52C}")

    // Exact prefix parity across every limit.
    let sample = "`a`\u{0301} *e*\u{0301} `\u{1F1FA}`\u{1F1F8} end"
    let full = MarkdownRenderer.plainText(sample)
    for limit in 0...full.count {
      XCTAssertEqual(
        MarkdownRenderer.plainText(sample, maxCharacters: limit),
        String(full.prefix(limit)),
        "Mismatch at limit=\(limit)")
    }

    // Large document pre-slice boundary with a combining mark at the 500th character.
    let prefix499 = String(repeating: "x", count: 499)
    let largeDoc = prefix499 + "`a`\u{0301} " + String(repeating: "word ", count: 3_000)
    let largePreview = MarkdownRenderer.plainText(largeDoc, maxCharacters: 500)
    let largeExpected = String(MarkdownRenderer.plainText(largeDoc).prefix(500))
    XCTAssertEqual(largePreview, largeExpected)
    XCTAssertTrue(largePreview.hasSuffix("a\u{0301}"))
  }

  // MARK: - F27: Linear-time server backtick pre-scan on distinct unmatched runs

  func testServerDistinctUnmatchedBacktickRunsStayLinear() {
    let distinctRuns = (1...1_000)
      .map { String(repeating: "`", count: $0) }
      .joined(separator: " ")

    let start = Date()
    let html = MarkdownRenderer.render(distinctRuns)
    let plain = MarkdownRenderer.plainText(distinctRuns)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 2.0, "Server distinct backtick pre-scan took too long: \(elapsed)s")
    XCTAssertFalse(html.contains("<code>"))
    XCTAssertTrue(plain.hasPrefix("` `` ```"))
  }

  // MARK: - F28: Disabled smart typography on server matches literal client output

  func testSmartTypographyIsDisabledAcrossServerClientAndPlainText() {
    let md = #"a...b "quoted" 'single' -- ---"#
    let expectedHTML = "<p>a...b &quot;quoted&quot; &#39;single&#39; -- ---</p>"

    XCTAssertEqual(MarkdownRenderer.render(md), expectedHTML)
    XCTAssertEqual(MarkdownRenderer.renderClient(md), expectedHTML)
    XCTAssertEqual(MarkdownRenderer.plainText(md), md)
  }

  // MARK: - F29: Paragraph-level client inline parsing and CommonMark §6.1 code spans

  func testMultilineInlinesAndCodeSpanNormalizationParity() {
    let samples: [(String, String)] = [
      ("*a\nb*", "<p><em>a<br>b</em></p>"),
      ("**a\nb**", "<p><strong>a<br>b</strong></p>"),
      ("[L](/u\n\"Title\")", "<p><a href=\"/u\" title=\"Title\">L</a></p>"),
      ("[L](/u \"L1\nL2\")", "<p><a href=\"/u\" title=\"L1\nL2\">L</a></p>"),
      ("` foo `", "<p><code>foo</code></p>"),
      ("`  `", "<p><code>  </code></p>"),
      ("`  foo  `", "<p><code> foo </code></p>"),
      ("`a\nb`", "<p><code>a b</code></p>"),
      ("`` ` ``", "<p><code>`</code></p>"),
      ("` foo\n`", "<p><code>foo</code></p>"),
      ("a\\\nb", "<p>a<br>b</p>"),
      ("a  \nb", "<p>a<br>b</p>"),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F30: Balanced client bracket stack & no nested links

  func testBalancedBracketsAndNestedLinkProhibitionParity() {
    let samples: [(String, String)] = [
      ("[a [b] c](/x)", "<p><a href=\"/x\">a [b] c</a></p>"),
      ("[a `]` b](/x)", "<p><a href=\"/x\">a <code>]</code> b</a></p>"),
      ("[a \\[b\\] c](/x)", "<p><a href=\"/x\">a [b] c</a></p>"),
      ("[outer [inner](/in)](/out)", "<p>[outer <a href=\"/in\">inner</a>](/out)</p>"),
      ("[![b](/b.png)](/d)", "<p><a href=\"/d\"><img src=\"/b.png\" alt=\"b\" /></a></p>"),
      (
        "![a [b](/c)](/i.png)",
        "<figure class=\"article-image\"><img src=\"/i.png\" alt=\"a b\" /><figcaption>a b</figcaption></figure>"
      ),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F31: HTML5 entity & numeric character reference decoding without double-escaping

  func testHTML5CharacterReferencesAndSchemeBypassDefenseParity() {
    let samples: [(String, String)] = [
      ("[L](/p?a=1&amp;b=2)", "<p><a href=\"/p?a=1&amp;b=2\">L</a></p>"),
      ("[L](/p?a=1\\&amp;b=2)", "<p><a href=\"/p?a=1&amp;amp;b=2\">L</a></p>"),
      ("[L](/p?a=1&#38;b=2)", "<p><a href=\"/p?a=1&amp;b=2\">L</a></p>"),
      ("[L](/p?a=1&#x26;b=2)", "<p><a href=\"/p?a=1&amp;b=2\">L</a></p>"),
      ("`&amp;`", "<p><code>&amp;amp;</code></p>"),
      (
        "A &amp; B &copy; &lt;x&gt; &#0; &#x1F600;",
        "<p>A &amp; B © &lt;x&gt; \u{FFFD} 😀</p>"
      ),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }

    for entityXSS in [
      "[L](java&#115;cript:alert(1))",
      "[L](&#x6a;avascript:alert(1))",
      "[L](&#106;avascript&#58;alert(1))",
    ] {
      let serverHTML = MarkdownRenderer.render(entityXSS)
      let clientHTML = MarkdownRenderer.renderClient(entityXSS)
      XCTAssertEqual(serverHTML, "<p>L</p>", "Server failed to block \(entityXSS)")
      XCTAssertEqual(clientHTML, "<p>L</p>", "Client failed to block \(entityXSS)")
    }
  }

  // MARK: - F32: Indentation-first block parsing, ATX tabs/closing hashes, Setext headings

  func testIndentedCodeATXClosingHashesAndSetextHeadingsParity() {
    let samples: [(String, String)] = [
      ("    # title", "<pre><code class=\"language-plaintext\"># title</code></pre>"),
      ("   # title", "<h2>title</h2>"),
      ("#\tTitle", "<h2>Title</h2>"),
      ("# Title ##", "<h2>Title</h2>"),
      ("# Title ###   ", "<h2>Title</h2>"),
      ("# Title#", "<h2>Title#</h2>"),
      ("Title\n===", "<h2>Title</h2>"),
      ("Title\n---", "<h3>Title</h3>"),
      ("Title\n- - -", "<p>Title</p>\n<hr>"),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F33: Nested lists, marker families, delimiters, and ordered interruption rules

  func testListNestingMarkerFamiliesAndInterruptionRulesParity() {
    let samples: [(String, String)] = [
      (
        "- a\n  - b\n  - c\n- d",
        "<ul>\n<li>a\n<ul>\n<li>b</li>\n<li>c</li>\n</ul>\n</li>\n<li>d</li>\n</ul>"
      ),
      (
        "- a\n* b\n+ c",
        "<ul>\n<li>a</li>\n</ul>\n<ul>\n<li>b</li>\n</ul>\n<ul>\n<li>c</li>\n</ul>"
      ),
      (
        "1. a\n2) b",
        "<ol>\n<li>a</li>\n</ol>\n<ol start=\"2\">\n<li>b</li>\n</ol>"
      ),
      ("1. a\n2. b", "<ol>\n<li>a</li>\n<li>b</li>\n</ol>"),
      ("a\n2. b", "<p>a<br>2. b</p>"),
      ("a\n1. b", "<p>a</p>\n<ol>\n<li>b</li>\n</ol>"),
      ("- line 1\n  line 2", "<ul>\n<li>line 1<br>line 2</li>\n</ul>"),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F34: CommonMark §5.1 lazy blockquote continuations

  func testBlockquoteLazyContinuationsParity() {
    let samples: [(String, String)] = [
      ("> line1\nline2", "<blockquote>\n<p>line1<br>line2</p>\n</blockquote>"),
      (
        "> > line1\nline2",
        "<blockquote>\n<blockquote>\n<p>line1<br>line2</p>\n</blockquote>\n</blockquote>"
      ),
      ("> line1\n\nline2", "<blockquote>\n<p>line1</p>\n</blockquote>\n<p>line2</p>"),
      ("> line1\n# H", "<blockquote>\n<p>line1</p>\n</blockquote>\n<h2>H</h2>"),
      ("> Title\n---", "<blockquote>\n<p>Title</p>\n</blockquote>\n<hr>"),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F35: Image destination normalization, empty alt="", and optional title

  func testImageDestinationNormalizationAltAndTitleParity() {
    let samples: [(String, String)] = [
      (
        "![Map](</maps/a b.png>)",
        "<figure class=\"article-image\"><img src=\"/maps/a%20b.png\" alt=\"Map\" /><figcaption>Map</figcaption></figure>"
      ),
      (
        "![](/maps/a.png)",
        "<figure class=\"article-image\"><img src=\"/maps/a.png\" alt=\"\" /></figure>"
      ),
      (
        "![Map](/maps/a.png \"World Map\")",
        "<figure class=\"article-image\"><img src=\"/maps/a.png\" alt=\"Map\" title=\"World Map\" /><figcaption>Map</figcaption></figure>"
      ),
      (
        "Before ![Map](</maps/a b.png> \"T\") after",
        "<p>Before <img src=\"/maps/a%20b.png\" alt=\"Map\" title=\"T\" /> after</p>"
      ),
      (
        "Before ![](/maps/a.png) after",
        "<p>Before <img src=\"/maps/a.png\" alt=\"\" /> after</p>"
      ),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }

    let unsafeAngle = "![Bad](<javascript:alert(1)>)"
    let serverUnsafe = MarkdownRenderer.render(unsafeAngle)
    let clientUnsafe = MarkdownRenderer.renderClient(unsafeAngle)
    XCTAssertFalse(serverUnsafe.contains("<img"), serverUnsafe)
    XCTAssertFalse(clientUnsafe.contains("<img"), clientUnsafe)
    XCTAssertFalse(serverUnsafe.contains("javascript:"), serverUnsafe)
    XCTAssertFalse(clientUnsafe.contains("javascript:"), clientUnsafe)
  }

  // MARK: - F36: Escaped heading IDs preserved and real {#id} stripped from plainText

  func testEscapedHeadingIDsAndPlainTextStrippingParity() {
    let cases: [(md: String, html: String, plain: String)] = [
      ("# Name \\{#literal}", "<h2>Name {#literal}</h2>", "Name {#literal}"),
      ("# Name {\\#literal}", "<h2>Name {#literal}</h2>", "Name {#literal}"),
      ("# Name {#literal\\}", "<h2>Name {#literal}</h2>", "Name {#literal}"),
      ("# Name {#real-id}", "<h2 id=\"real-id\">Name</h2>", "Name"),
      ("# Name \\\\{#real-id}", "<h2 id=\"real-id\">Name \\</h2>", "Name \\"),
      ("Title {#setext-id}\n---", "<h3 id=\"setext-id\">Title</h3>", "Title"),
    ]

    for item in cases {
      XCTAssertEqual(MarkdownRenderer.render(item.md), item.html, "Server HTML mismatch for \(item.md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(item.md), item.html, "Client HTML mismatch for \(item.md)")
      XCTAssertEqual(MarkdownRenderer.plainText(item.md), item.plain, "plainText mismatch for \(item.md)")
    }
  }

  // MARK: - F37: GFM task list checkboxes on server, client, and plainText

  func testGFMTaskListCheckboxesParity() {
    let tightMD = "- [x] Done\n- [ ] Todo\n- [X] Upper"
    let expectedTight = """
      <ul>
      <li><input type="checkbox" disabled checked> Done</li>
      <li><input type="checkbox" disabled> Todo</li>
      <li><input type="checkbox" disabled checked> Upper</li>
      </ul>
      """
    XCTAssertEqual(MarkdownRenderer.render(tightMD), expectedTight)
    XCTAssertEqual(MarkdownRenderer.renderClient(tightMD), expectedTight)
    XCTAssertEqual(MarkdownRenderer.plainText(tightMD), "[x] Done [ ] Todo [x] Upper")

    let looseMD = "- [x] Done\n\n- [ ] Todo"
    let expectedLoose = """
      <ul>
      <li><p><input type="checkbox" disabled checked> Done</p>
      </li>
      <li><p><input type="checkbox" disabled> Todo</p>
      </li>
      </ul>
      """
    XCTAssertEqual(MarkdownRenderer.render(looseMD), expectedLoose)
    XCTAssertEqual(MarkdownRenderer.renderClient(looseMD), expectedLoose)
  }

  // MARK: - F38: Table colspan (`||`) and rowspan (`^`) spans on server & client

  func testTableRowspanAndColspanParity() {
    let rowspanMD = """
      | A | B |
      | --- | --- |
      | 1 | x |
      | ^ | y |
      | ^ | z |
      """
    let expectedRowspan =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>A</th><th>B</th></tr></thead><tbody><tr><td rowspan=\"3\">1</td><td>x</td></tr><tr><td>y</td></tr><tr><td>z</td></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(rowspanMD), expectedRowspan)
    XCTAssertEqual(MarkdownRenderer.renderClient(rowspanMD), expectedRowspan)
    XCTAssertEqual(MarkdownRenderer.plainText(rowspanMD), "A B 1 x y z")

    let colspanMD = """
      | H1 | H2 | H3 |
      | --- | --- | --- |
      | Wide || Right |
      | All |||
      """
    let expectedColspan =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th>H1</th><th>H2</th><th>H3</th></tr></thead><tbody><tr><td colspan=\"2\">Wide</td><td>Right</td></tr><tr><td colspan=\"3\">All</td></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(colspanMD), expectedColspan)
    XCTAssertEqual(MarkdownRenderer.renderClient(colspanMD), expectedColspan)

    let headerColspanMD = """
      | Span ||
      | --- | --- |
      | a | b |
      """
    let expectedHeaderColspan =
      "<div class=\"markdown-table-scroll\"><table><thead><tr><th colspan=\"2\">Span</th></tr></thead><tbody><tr><td>a</td><td>b</td></tr></tbody></table></div>"
    XCTAssertEqual(MarkdownRenderer.render(headerColspanMD), expectedHeaderColspan)
    XCTAssertEqual(MarkdownRenderer.renderClient(headerColspanMD), expectedHeaderColspan)
  }

  // MARK: - F39: CommonMark §5.3 tight vs. loose list semantics on server & client

  func testTightAndLooseListSemanticsParity() {
    let samples: [(String, String)] = [
      ("- a\n- b", "<ul>\n<li>a</li>\n<li>b</li>\n</ul>"),
      ("- a\n\n- b", "<ul>\n<li><p>a</p>\n</li>\n<li><p>b</p>\n</li>\n</ul>"),
      ("- a\n\n  b", "<ul>\n<li><p>a</p>\n<p>b</p>\n</li>\n</ul>"),
      (
        "- a\n  - b\n\n  - c\n- d",
        "<ul>\n<li>a\n<ul>\n<li><p>b</p>\n</li>\n<li><p>c</p>\n</li>\n</ul>\n</li>\n<li>d</li>\n</ul>"
      ),
    ]

    for (md, expected) in samples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }
  }

  // MARK: - F40: CommonMark §6.2 triple-delimiter emphasis nesting parity

  func testTripleDelimiterEmphasisNestingParity() {
    for md in ["***x***", "___x___"] {
      let expected = "<p><em><strong>x</strong></em></p>"
      XCTAssertEqual(MarkdownRenderer.render(md), expected)
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected)
    }
  }

  // MARK: - F41: `@[Caption | Author](/v.mp4)` video syntax across server, client, policy, and plainText

  func testVideoExtensionRenderingPolicyAndPlainTextParity() {
    let sameOriginSamples: [(String, String)] = [
      (
        "@[Caption | Author](/v.mp4)",
        "<figure class=\"article-video\"><video controls src=\"/v.mp4\"></video><figcaption>Caption<br><i>Author</i></figcaption></figure>"
      ),
      (
        "@[Caption | Author](</videos/a b.mp4> \"Demo\")",
        "<figure class=\"article-video\"><video controls src=\"/videos/a%20b.mp4\" title=\"Demo\"></video><figcaption>Caption<br><i>Author</i></figcaption></figure>"
      ),
      (
        "@[Caption](/v.mp4)",
        "<figure class=\"article-video\"><video controls src=\"/v.mp4\"></video><figcaption>Caption</figcaption></figure>"
      ),
      (
        "@[](/v.mp4)",
        "<figure class=\"article-video\"><video controls src=\"/v.mp4\"></video></figure>"
      ),
      (
        "Before @[Clip](/v.mp4) after",
        "<p>Before <video controls src=\"/v.mp4\" aria-label=\"Clip\"></video> after</p>"
      ),
      (
        "\\@[Caption](/v.mp4)",
        "<p>@<a href=\"/v.mp4\">Caption</a></p>"
      ),
    ]

    for (md, expected) in sameOriginSamples {
      XCTAssertEqual(MarkdownRenderer.render(md), expected, "Server mismatch for: \(md)")
      XCTAssertEqual(MarkdownRenderer.renderClient(md), expected, "Client mismatch for: \(md)")
    }

    // Remote videos under `.sameOriginOnly` must never emit `<video>`.
    let remoteFigureMD = "@[Clip | Dir](https://cdn.example/v.mp4)"
    let expectedRemoteSameOrigin =
      "<figure class=\"article-video\"><a href=\"https://cdn.example/v.mp4\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">Clip</a><figcaption>Clip<br><i>Dir</i></figcaption></figure>"
    XCTAssertEqual(
      MarkdownRenderer.render(remoteFigureMD, imagePolicy: .sameOriginOnly),
      expectedRemoteSameOrigin)
    XCTAssertEqual(
      MarkdownRenderer.renderClient(remoteFigureMD, imagePolicy: .sameOriginOnly),
      expectedRemoteSameOrigin)

    let remoteInlineMD = "See @[Clip](https://cdn.example/v.mp4)"
    let expectedRemoteInlineSameOrigin =
      "<p>See <a href=\"https://cdn.example/v.mp4\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">Clip</a></p>"
    XCTAssertEqual(
      MarkdownRenderer.render(remoteInlineMD, imagePolicy: .sameOriginOnly),
      expectedRemoteInlineSameOrigin)
    XCTAssertEqual(
      MarkdownRenderer.renderClient(remoteInlineMD, imagePolicy: .sameOriginOnly),
      expectedRemoteInlineSameOrigin)

    // Remote videos under `.allowRemoteNoReferrer` emit `<video controls>`.
    let expectedRemoteAllowed =
      "<figure class=\"article-video\"><video controls src=\"https://cdn.example/v.mp4\"></video><figcaption>Clip<br><i>Dir</i></figcaption></figure>"
    XCTAssertEqual(
      MarkdownRenderer.render(remoteFigureMD, imagePolicy: .allowRemoteNoReferrer),
      expectedRemoteAllowed)
    XCTAssertEqual(
      MarkdownRenderer.renderClient(remoteFigureMD, imagePolicy: .allowRemoteNoReferrer),
      expectedRemoteAllowed)

    // Unsafe video destinations are rejected identically on server and client.
    for unsafeMD in [
      "@[Bad](javascript:alert(1))",
      "@[Bad](data:video/mp4,xx)",
      "@[Bad](mailto:a@b.com)",
      "@[Bad](//evil.example/v.mp4)",
      "@[Bad](/\\evil.example/v.mp4)",
      "Before @[Bad](javascript:alert(1)) after",
    ] {
      let serverHTML = MarkdownRenderer.render(unsafeMD, imagePolicy: .allowRemoteNoReferrer)
      let clientHTML = MarkdownRenderer.renderClient(unsafeMD, imagePolicy: .allowRemoteNoReferrer)
      XCTAssertFalse(serverHTML.contains("<video"), "Server emitted <video> for \(unsafeMD): \(serverHTML)")
      XCTAssertFalse(clientHTML.contains("<video"), "Client emitted <video> for \(unsafeMD): \(clientHTML)")
      XCTAssertFalse(serverHTML.contains("javascript:"), serverHTML)
      XCTAssertFalse(clientHTML.contains("javascript:"), clientHTML)
      XCTAssertFalse(serverHTML.contains("evil.example"), serverHTML)
      XCTAssertFalse(clientHTML.contains("evil.example"), clientHTML)
    }

    // Plain-text extraction strips the `@` marker for video embeds while preserving escaped `\@`.
    XCTAssertEqual(MarkdownRenderer.plainText("@[Caption | Author](/v.mp4)"), "Caption | Author")
    XCTAssertEqual(MarkdownRenderer.plainText("Before @[Clip](/v.mp4) after"), "Before Clip after")
    XCTAssertEqual(MarkdownRenderer.plainText("\\@[Caption](/v.mp4)"), "@Caption")
  }
}
