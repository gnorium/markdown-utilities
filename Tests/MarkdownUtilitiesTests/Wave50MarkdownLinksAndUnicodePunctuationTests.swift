import Foundation
import XCTest
@testable import MarkdownUtilities

/// Wave 50 Track B (`WP-50J`, Findings `F28`, `F29`):
/// - `F28`: CommonMark §6.3 inline link destination + optional title parsing
///   (`"..."`, `'...'`, `(...)`, `<angle-bracket>`, balanced parens, escaped
///   punctuation) with full server/client parity and linear-time bounds.
/// - `F29`: Complete Unicode General Category P + S table (CommonMark §2.1)
///   for client emphasis flanking across Arabic, Devanagari, Hebrew, CJK, and
///   Unicode symbols.
final class Wave50MarkdownLinksAndUnicodePunctuationTests: XCTestCase {

  // MARK: - F28: CommonMark §6.3 Inline Links & Titles (Client / Server Parity)

  func testInlineLinkWithTitlesDestinationsAndEscapesMatchesServerAndClient() {
    let cases: [(markdown: String, expected: String)] = [
      // Audit F28 primary reproducer: double-quoted title.
      (
        #"[Source](/record "Edition")"#,
        #"<p><a href="/record" title="Edition">Source</a></p>"#
      ),
      // Single-quoted title.
      (
        #"[Source](/record 'Edition')"#,
        #"<p><a href="/record" title="Edition">Source</a></p>"#
      ),
      // Parenthesized title.
      (
        #"[Source](/record (Edition))"#,
        #"<p><a href="/record" title="Edition">Source</a></p>"#
      ),
      // Angle-bracket destination containing spaces with title.
      (
        #"[Source](</record path> "Title")"#,
        #"<p><a href="/record%20path" title="Title">Source</a></p>"#
      ),
      // Balanced parentheses inside bare destination with title.
      (
        #"[Wiki](https://en.wikipedia.org/wiki/Foo_(bar) "Title")"#,
        #"<p><a href="https://en.wikipedia.org/wiki/Foo_(bar)" title="Title">Wiki</a></p>"#
      ),
      // Escaped quotes, apostrophes, and ampersands inside titles.
      (
        #"[Source](/record "Edition \"2nd\" & 'Revised'")"#,
        #"<p><a href="/record" title="Edition &quot;2nd&quot; &amp; &#39;Revised&#39;">Source</a></p>"#
      ),
      (
        #"[Source](/record 'O\'Brien')"#,
        #"<p><a href="/record" title="O&#39;Brien">Source</a></p>"#
      ),
      (
        #"[Source](/record (Note \(1\)))"#,
        #"<p><a href="/record" title="Note (1)">Source</a></p>"#
      ),
      // Leading and trailing whitespace inside inline link parentheses.
      (
        #"[Source](  /record   "Edition"  )"#,
        #"<p><a href="/record" title="Edition">Source</a></p>"#
      ),
      // Empty title omits `title` attribute.
      (
        #"[Source](/record "")"#,
        #"<p><a href="/record">Source</a></p>"#
      ),
      // Inline emphasis inside titled link label.
      (
        #"[*Source*](/record "Edition")"#,
        #"<p><a href="/record" title="Edition"><em>Source</em></a></p>"#
      ),
      // Escaped `>` inside angle-bracket destination.
      (
        #"[Source](</record\>path> "Title")"#,
        #"<p><a href="/record>path" title="Title">Source</a></p>"#
      ),
      // Multiple links on one line, including malformed link text before a valid titled link.
      (
        #"See [not a link](a b) and [Source](/record "Edition") and [Two](/two '2nd')"#,
        #"<p>See [not a link](a b) and <a href="/record" title="Edition">Source</a> and <a href="/two" title="2nd">Two</a></p>"#
      ),
    ]

    for sample in cases {
      let serverHTML = MarkdownRenderer.render(sample.markdown)
      let clientHTML = MarkdownRenderer.renderClient(sample.markdown)
      XCTAssertEqual(serverHTML, sample.expected, "Server mismatch for \(sample.markdown)")
      XCTAssertEqual(clientHTML, sample.expected, "Client mismatch for \(sample.markdown)")
      XCTAssertEqual(clientHTML, serverHTML, "Client/server divergence for \(sample.markdown)")
    }
  }

  func testMalformedAndUnsafeTitledLinksAreRejectedConsistently() {
    // Malformed CommonMark link syntax stays literal text on both server and client.
    for invalid in [
      #"[Bad](/record (nested (parens)))"#,
      #"[Bad](/record "title"extra)"#,
      #"[Bad](</record>"title")"#,
    ] {
      let serverHTML = MarkdownRenderer.render(invalid)
      let clientHTML = MarkdownRenderer.renderClient(invalid)
      XCTAssertFalse(serverHTML.contains("<a "), "Server should reject \(invalid): \(serverHTML)")
      XCTAssertFalse(clientHTML.contains("<a "), "Client should reject \(invalid): \(clientHTML)")
      XCTAssertEqual(clientHTML, serverHTML, "Divergence on invalid link \(invalid)")
    }

    // Unsafe schemes and protocol-relative destinations with titles are neutralized on both.
    for unsafe in [
      #"[Bad](javascript:alert(1) "Harmless")"#,
      #"[Bad](<javascript:alert(1)> "Harmless")"#,
      #"[Bad](<//evil.example/a b> "Harmless")"#,
      #"[Bad](</\evil.example/a b> "Harmless")"#,
      "[Bad](<java\tscript:alert(1)> \"Harmless\")",
      #"[Bad](data:text/html,hi "Harmless")"#,
    ] {
      let serverHTML = MarkdownRenderer.render(unsafe)
      let clientHTML = MarkdownRenderer.renderClient(unsafe)
      XCTAssertFalse(serverHTML.contains("href="), "Server leaked unsafe link \(unsafe): \(serverHTML)")
      XCTAssertFalse(clientHTML.contains("href="), "Client leaked unsafe link \(unsafe): \(clientHTML)")
      XCTAssertFalse(serverHTML.contains("title="), "Server leaked title on unsafe link \(unsafe): \(serverHTML)")
      XCTAssertFalse(clientHTML.contains("title="), "Client leaked title on unsafe link \(unsafe): \(clientHTML)")
      XCTAssertTrue(clientHTML.contains("Bad"), clientHTML)
    }
  }

  func testAdversarialUnclosedLinksAndTitlesStayLinearOnClient() {
    let repeatedUnclosed = String(repeating: #"[a](/b "c "#, count: 20_000)
    let repeatedOpenParens = "[a](" + String(repeating: "(", count: 40_000)
    let repeatedAngles = String(repeating: "[a](<b ", count: 20_000)

    let start = Date()
    let html1 = MarkdownRenderer.renderClient(repeatedUnclosed)
    let html2 = MarkdownRenderer.renderClient(repeatedOpenParens)
    let html3 = MarkdownRenderer.renderClient(repeatedAngles)
    let elapsed = Date().timeIntervalSince(start)

    XCTAssertLessThan(elapsed, 1.0, "Adversarial client link scanning took too long: \(elapsed)s")
    XCTAssertFalse(html1.contains("<a "))
    XCTAssertFalse(html2.contains("<a "))
    XCTAssertFalse(html3.contains("<a "))
  }

  // MARK: - F29: Unicode General Category P + S Table & Multilingual Emphasis

  func testUnicodePunctuationAndSymbolTableMatchesSwiftStdlibAcrossAllScalars() {
    for raw in UInt32(0)...UInt32(0x10FFFF) {
      guard let scalar = Unicode.Scalar(raw) else { continue }
      let expected: Bool
      switch scalar.properties.generalCategory {
      case .connectorPunctuation, .dashPunctuation, .closePunctuation, .finalPunctuation,
        .initialPunctuation, .otherPunctuation, .openPunctuation,
        .currencySymbol, .modifierSymbol, .mathSymbol, .otherSymbol:
        expected = true
      default:
        expected = false
      }
      let actual = MarkdownRenderer.isUnicodePunctuationOrSymbol(raw)
      if actual != expected {
        XCTFail(
          "Mismatch at U+\(String(raw, radix: 16, uppercase: true)) (category=\(scalar.properties.generalCategory)): expected=\(expected), actual=\(actual)")
        return
      }
    }
  }

  func testMultilingualPunctuationEmphasisMatchesServerAndClient() {
    let cases: [(markdown: String, expected: String)] = [
      // Audit F29 primary reproducer: Arabic comma U+060C.
      ("نص،_مهم_", "<p>نص،<em>مهم</em></p>"),
      ("_مهم_،نص", "<p><em>مهم</em>،نص</p>"),
      ("نص،__مهم__", "<p>نص،<strong>مهم</strong></p>"),
      // Arabic semicolon U+061B, question mark U+061F, percent U+066A.
      ("نص؛_مهم_", "<p>نص؛<em>مهم</em></p>"),
      ("هل؟_نعم_", "<p>هل؟<em>نعم</em></p>"),
      ("100٪_تقريبا_", "<p>100٪<em>تقريبا</em></p>"),
      // Devanagari danda U+0964 and double danda U+0965.
      ("शब्द।_महत्व_", "<p>शब्द।<em>महत्व</em></p>"),
      ("वाक्य॥_विशेष_", "<p>वाक्य॥<em>विशेष</em></p>"),
      // Hebrew maqaf U+05BE, geresh U+05F3, gershayim U+05F4.
      ("בית־_ספר_", "<p>בית־<em>ספר</em></p>"),
      ("ג׳_בדיקה_", "<p>ג׳<em>בדיקה</em></p>"),
      ("צה״_חדש_", "<p>צה״<em>חדש</em></p>"),
      // CJK punctuation (ideographic comma, full stop, corner brackets).
      ("東京、_京都_", "<p>東京、<em>京都</em></p>"),
      ("終了。_開始_", "<p>終了。<em>開始</em></p>"),
      ("「_重要_」", "<p>「<em>重要</em>」</p>"),
      // Mixed-script delimiters adjacent to punctuation.
      ("word،_عربي_،tail", "<p>word،<em>عربي</em>،tail</p>"),
      // Intraword underscores across Arabic/Devanagari/Latin must NOT open emphasis.
      ("نص_مهم_آخر", "<p>نص_مهم_آخر</p>"),
      ("शब्द_महत्व_अंत", "<p>शब्द_महत्व_अंत</p>"),
      ("alpha_beta_gamma", "<p>alpha_beta_gamma</p>"),
    ]

    for sample in cases {
      let serverHTML = MarkdownRenderer.render(sample.markdown)
      let clientHTML = MarkdownRenderer.renderClient(sample.markdown)
      XCTAssertEqual(serverHTML, sample.expected, "Server mismatch for \(sample.markdown)")
      XCTAssertEqual(clientHTML, sample.expected, "Client mismatch for \(sample.markdown)")
      XCTAssertEqual(clientHTML, serverHTML, "Client/server divergence for \(sample.markdown)")
    }
  }

  func testClientSupportsUnicodeSymbolsPerCommonMark21() {
    // CommonMark 0.31.2 §2.1 includes Unicode General Category S (Sc/Sk/Sm/So)
    // alongside P for emphasis flanking rules.
    XCTAssertEqual(MarkdownRenderer.renderClient("€_price_"), "<p>€<em>price</em></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("£_note_"), "<p>£<em>note</em></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("±_delta_"), "<p>±<em>delta</em></p>")
    XCTAssertEqual(MarkdownRenderer.renderClient("x≤_y_"), "<p>x≤<em>y</em></p>")
  }
}
