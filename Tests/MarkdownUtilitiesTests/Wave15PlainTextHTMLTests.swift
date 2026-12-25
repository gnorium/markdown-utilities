import MarkdownUtilities
import XCTest

final class Wave15PlainTextHTMLTests: XCTestCase {
  func testStandaloneHTMLBlockIsRetained() {
    XCTAssertEqual(MarkdownRenderer.plainText("<div>Reading A</div>"), "<div>Reading A</div>")
    XCTAssertEqual(
      MarkdownRenderer.plainText("<div>\n  Reading A\n</div>"),
      "<div> Reading A </div>")
  }

  func testHTMLBlockBoundariesArePreserved() {
    XCTAssertEqual(
      MarkdownRenderer.plainText("Intro\n\n<div>Reading A</div>\n\nOutro"),
      "Intro <div>Reading A</div> Outro")
    XCTAssertEqual(
      MarkdownRenderer.plainText("Intro\n<div>Reading A</div>\n\nOutro"),
      "Intro <div>Reading A</div> Outro")
    XCTAssertEqual(
      MarkdownRenderer.plainText("<div>Reading A</div>\n\n<div>Reading B</div>"),
      "<div>Reading A</div> <div>Reading B</div>")
    XCTAssertEqual(
      MarkdownRenderer.plainText("<!-- comment -->\nOutro"),
      "<!-- comment --> Outro")
    XCTAssertEqual(
      MarkdownRenderer.plainText("> <div>Reading A</div>"),
      "<div>Reading A</div>")
  }

  func testInlineHTMLIsPreserved() {
    XCTAssertEqual(
      MarkdownRenderer.plainText("Compare <span class=\"x\">fo. 3r</span> and <br> next"),
      "Compare <span class=\"x\">fo. 3r</span> and <br> next")
    XCTAssertEqual(
      MarkdownRenderer.plainText("*See* [<span class=\"x\">fo. 3r</span>](https://example.com)"),
      "See <span class=\"x\">fo. 3r</span>")
  }

  func testRawScriptAndTagPayloadsRemainUnescapedForSinglePassEscaping() {
    let blockScript = MarkdownRenderer.plainText("<script>alert(1)</script>")
    XCTAssertEqual(blockScript, "<script>alert(1)</script>")
    XCTAssertFalse(blockScript.contains("&lt;"), blockScript)
    XCTAssertFalse(blockScript.contains("&gt;"), blockScript)

    let inlinePayload = MarkdownRenderer.plainText(
      "See <script>alert(1)</script> and <img src=x onerror=alert(1)>")
    XCTAssertEqual(
      inlinePayload,
      "See <script>alert(1)</script> and <img src=x onerror=alert(1)>")

    XCTAssertEqual(
      MarkdownRenderer.plainText("<img src=x onerror=alert(1)>"),
      "<img src=x onerror=alert(1)>")

    let blockWithSpecials = MarkdownRenderer.plainText("<div data-a=\"1&2\">A & B</div>")
    XCTAssertEqual(blockWithSpecials, "<div data-a=\"1&2\">A & B</div>")
    XCTAssertFalse(blockWithSpecials.contains("&amp;"), blockWithSpecials)
    XCTAssertFalse(blockWithSpecials.contains("&quot;"), blockWithSpecials)

    // Full HTML rendering still escapes the same raw HTML block once.
    XCTAssertEqual(
      MarkdownRenderer.render("<div>Reading A</div>"),
      "<p>&lt;div&gt;Reading A&lt;/div&gt;</p>")
  }
}
