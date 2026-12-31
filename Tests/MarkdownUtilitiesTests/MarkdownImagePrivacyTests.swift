import XCTest
@testable import MarkdownUtilities

/// Verifies WASI-safe `MarkdownRenderer.ImagePolicy` (`.sameOriginOnly` vs
/// `.allowRemoteNoReferrer`) blocks automatic third-party image loads by
/// converting remote `http://`/`https://` images into explicit reader-activated
/// links under `.sameOriginOnly`, preserves same-origin/relative images, and
/// attaches `referrerpolicy="no-referrer"` on permitted remote `<img>` elements.
final class MarkdownImagePrivacyTests: XCTestCase {

  func testIsRemoteURLClassifiesHTTPAndHTTPSCaseInsensitively() {
    XCTAssertTrue(MarkdownRenderer.isRemoteURL("https://tracker.example/p.png"))
    XCTAssertTrue(MarkdownRenderer.isRemoteURL("http://tracker.example/p.png"))
    XCTAssertTrue(MarkdownRenderer.isRemoteURL("HTTPS://TRACKER.EXAMPLE/p.png"))
    XCTAssertTrue(MarkdownRenderer.isRemoteURL("HtTp://tracker.example/p.png"))

    XCTAssertFalse(MarkdownRenderer.isRemoteURL("/images/local.png"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("images/local.png"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("./local.png"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("#section"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("//evil.example/p.png"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("/\\evil.example/p.png"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("javascript:alert(1)"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("mailto:a@b.example"))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL("data:image/png;base64,AA=="))
    XCTAssertFalse(MarkdownRenderer.isRemoteURL(""))
  }

  func testSameOriginOnlyConvertsInlineRemoteImagesIntoSafeLinksWithoutImg() {
    let inlineHTTPS = MarkdownRenderer.render(
      "Before ![beacon](https://tracker.example/p.png) after",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      inlineHTTPS,
      "<p>Before <a href=\"https://tracker.example/p.png\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">beacon</a> after</p>")
    XCTAssertFalse(inlineHTTPS.contains("<img"), inlineHTTPS)

    // Mixed-case HTTP scheme is also treated as remote.
    let inlineHTTP = MarkdownRenderer.render(
      "See ![pixel](HTTP://TRACKER.EXAMPLE/px.gif)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      inlineHTTP,
      "<p>See <a href=\"HTTP://TRACKER.EXAMPLE/px.gif\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">pixel</a></p>")
    XCTAssertFalse(inlineHTTP.contains("<img"), inlineHTTP)

    // Empty or whitespace-only alt falls back to "External image".
    let emptyAlt = MarkdownRenderer.render(
      "Before ![](https://tracker.example/p.png) after",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      emptyAlt,
      "<p>Before <a href=\"https://tracker.example/p.png\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">External image</a> after</p>")
    XCTAssertFalse(emptyAlt.contains("<img"), emptyAlt)

    let blankAlt = MarkdownRenderer.render(
      "Before ![   ](https://tracker.example/p.png) after",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(blankAlt, emptyAlt)

    // Reference-style remote images are also neutralized.
    let refImage = MarkdownRenderer.render(
      "Look at ![ref beacon][1]\n\n[1]: https://tracker.example/ref.png",
      imagePolicy: .sameOriginOnly)
    XCTAssertFalse(refImage.contains("<img"), refImage)
    XCTAssertTrue(
      refImage.contains(
        "<a href=\"https://tracker.example/ref.png\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">ref beacon</a>"),
      refImage)

    // Remote image nested inside a link avoids invalid nested <a> tags and emits zero <img>.
    let linkedImage = MarkdownRenderer.render(
      "[![badge](https://tracker.example/b.png)](https://dest.example)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      linkedImage,
      "<p><a href=\"https://dest.example\"><span class=\"markdown-external-image\">badge</span></a></p>")
    XCTAssertFalse(linkedImage.contains("<img"), linkedImage)

    // Special characters in alt text and URL query are escaped cleanly.
    let escaped = MarkdownRenderer.render(
      "Inline ![a <b&\"c\">](https://tracker.example/p.png?a=1&b=2)",
      imagePolicy: .sameOriginOnly)
    XCTAssertFalse(escaped.contains("<img"), escaped)
    XCTAssertEqual(
      escaped,
      "<p>Inline <a href=\"https://tracker.example/p.png?a=1&amp;b=2\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">a &lt;b&amp;&quot;c&quot;&gt;</a></p>")
  }

  func testSameOriginOnlyConvertsStandaloneRemoteFiguresWithoutImg() {
    let withAttribution = MarkdownRenderer.render(
      "![Beacon | Third Party](https://tracker.example/p.png)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      withAttribution,
      "<figure class=\"article-image\"><a href=\"https://tracker.example/p.png\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">Beacon</a><figcaption>Beacon<br><i>Third Party</i></figcaption></figure>")
    XCTAssertFalse(withAttribution.contains("<img"), withAttribution)

    let descriptionOnly = MarkdownRenderer.render(
      "![Beacon](https://tracker.example/p.png)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      descriptionOnly,
      "<figure class=\"article-image\"><a href=\"https://tracker.example/p.png\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">Beacon</a><figcaption>Beacon</figcaption></figure>")
    XCTAssertFalse(descriptionOnly.contains("<img"), descriptionOnly)

    let noCaption = MarkdownRenderer.render(
      "![](https://tracker.example/pixel.gif)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      noCaption,
      "<p><a href=\"https://tracker.example/pixel.gif\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">External image</a></p>")
    XCTAssertFalse(noCaption.contains("<img"), noCaption)

    // Unsafe standalone schemes still emit neither <img> nor <a>.
    for unsafeMD in [
      "![Bad](javascript:alert(1))",
      "![Bad](//evil.example/x.png)",
      "![Bad](/\\evil.example/x.png)",
      "![Bad](data:image/svg+xml,<svg/>)",
    ] {
      let html = MarkdownRenderer.render(unsafeMD, imagePolicy: .sameOriginOnly)
      XCTAssertFalse(html.contains("<img"), html)
      XCTAssertFalse(html.contains("href="), html)
    }
  }

  func testSameOriginOnlyPreservesLocalAndRelativeImages() {
    let standaloneLocal = MarkdownRenderer.render(
      "![Local](/images/local.png)",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      standaloneLocal,
      "<figure class=\"article-image\"><img src=\"/images/local.png\" alt=\"Local\" /><figcaption>Local</figcaption></figure>")

    let inlineLocal = MarkdownRenderer.render(
      "Before ![Local](/images/local.png) after",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      inlineLocal,
      "<p>Before <img src=\"/images/local.png\" alt=\"Local\" /> after</p>")

    let relativePath = MarkdownRenderer.render(
      "Before ![Rel](assets/local.png) after",
      imagePolicy: .sameOriginOnly)
    XCTAssertEqual(
      relativePath,
      "<p>Before <img src=\"assets/local.png\" alt=\"Rel\" /> after</p>")
  }

  func testAllowRemoteNoReferrerAddsNoReferrerOnlyToRemoteImages() {
    let remoteInline = MarkdownRenderer.render(
      "Before ![Photo](https://cdn.example/photo.png) after",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      remoteInline,
      "<p>Before <img src=\"https://cdn.example/photo.png\" alt=\"Photo\" referrerpolicy=\"no-referrer\" /> after</p>")

    let remoteStandalone = MarkdownRenderer.render(
      "![Photo](http://cdn.example/photo.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      remoteStandalone,
      "<figure class=\"article-image\"><img src=\"http://cdn.example/photo.png\" alt=\"Photo\" referrerpolicy=\"no-referrer\" /><figcaption>Photo</figcaption></figure>")

    let localStandalone = MarkdownRenderer.render(
      "![Local](/images/local.png)",
      imagePolicy: .allowRemoteNoReferrer)
    XCTAssertEqual(
      localStandalone,
      "<figure class=\"article-image\"><img src=\"/images/local.png\" alt=\"Local\" /><figcaption>Local</figcaption></figure>")
    XCTAssertFalse(localStandalone.contains("referrerpolicy="), localStandalone)
  }

  func testRawHTMLImgAndClientRendererNeverEmitLiveImgTags() {
    let rawHTML = "<img src=\"https://tracker.example/p.png\" />"
    for policy in [MarkdownRenderer.ImagePolicy.sameOriginOnly, .allowRemoteNoReferrer] {
      let rendered = MarkdownRenderer.render(rawHTML, imagePolicy: policy)
      XCTAssertFalse(rendered.contains("<img"), rendered)
      XCTAssertTrue(rendered.contains("&lt;img"), rendered)
    }

    let clientRendered = MarkdownRenderer.renderClient("![beacon](https://tracker.example/p.png)")
    XCTAssertFalse(clientRendered.contains("<img"), clientRendered)
  }

  func testRenderDefaultsToSameOriginOnly() {
    let remoteImage = MarkdownRenderer.render("![beacon](https://tracker.example/p.png)")
    XCTAssertFalse(remoteImage.contains("<img"), remoteImage)
    XCTAssertTrue(remoteImage.contains("class=\"markdown-external-image\""), remoteImage)

    let remoteVideo = MarkdownRenderer.render("@[clip](https://tracker.example/v.mp4)")
    XCTAssertFalse(remoteVideo.contains("<video"), remoteVideo)
    XCTAssertTrue(remoteVideo.contains("class=\"markdown-external-video\""), remoteVideo)

    let localImage = MarkdownRenderer.render("![local](/images/local.png)")
    XCTAssertTrue(localImage.contains("<img src=\"/images/local.png\""), localImage)
  }
}
