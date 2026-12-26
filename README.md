# MarkdownUtilities, as used in [gnorium.com](https://gnorium.com)

A Swift package for rendering Markdown to HTML with extended syntax support for media.

## Overview

MarkdownUtilities provides a robust `MarkdownRenderer` built on top of `swift-markdown`. It adds custom processing for media attributions to support rich storytelling with proper credits.

### Features
- **Standard Markdown**: CommonMark 0.31.2 + GFM tables (including `||` / `^` spans) and task lists on both server (`swift-markdown`) and Embedded Swift / WebAssembly client.
- **Image captions with attribution**: `![Description | Attribution](/path/to/image.jpg)`
- **Video embeds with attribution**: `@[Description | Attribution](/path/to/video.mp4)`

### Extended Syntax

**Images**
```markdown
![Description | Attribution](/path/to/image.jpg)
```
Standalone images render as `<figure class="article-image"><img src="..." alt="..." /><figcaption>Description<br><i>Attribution</i></figcaption></figure>`. Inline images render as `<img>`. Under `ImagePolicy.sameOriginOnly`, remote `http://` / `https://` image URLs render as external links (`class="markdown-external-image"`) instead of loading `<img>`.

**Videos**
```markdown
@[Description | Attribution](/path/to/video.mp4)
```
Standalone videos render as `<figure class="article-video"><video controls src="..."></video><figcaption>Description<br><i>Attribution</i></figcaption></figure>`. Inline videos render as `<video controls src="..."></video>`. Destinations are normalized and validated with the same safety and `ImagePolicy` rules as images (under `.sameOriginOnly`, remote video URLs render as external links with `class="markdown-external-video"` instead of `<video>`). Escape the leading `@` (`\@[...]`) to render a literal `@` followed by a standard link.

## Installation

### Swift Package Manager

Add MarkdownUtilities to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/gnorium/markdown-utilities.git", branch: "main")
]
```

Then add it to your target dependencies:

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "MarkdownUtilities", package: "markdown-utilities")
    ]
)
```

## Requirements

- Swift 6.2+

## Usage

```swift
import MarkdownUtilities

let html = MarkdownRenderer.render("""
# Hello World

![A beautiful sunset | John Doe](/images/sunset.jpg)

@[Time-lapse of flowers blooming | Jane Smith](/videos/flowers.mp4)
""")
```

## License

Apache License 2.0 - See [LICENSE](LICENSE) for details

## Contributing

Contributions welcome! Please open an issue or submit a pull request.

## Related Packages

- [admin-core](https://github.com/gnorium/admin-core) - Core admin functionalities for web applications
- [artifact-core](https://github.com/gnorium/artifact-core) - IIIF Presentation API v3 types + deep zoom viewer
- [design-tokens](https://github.com/gnorium/design-tokens) - Universal design tokens based on Apple HIG
- [diff-engine](https://github.com/gnorium/diff-engine) - Platform-agnostic character-level diff engine
- [embedded-swift-utilities](https://github.com/gnorium/embedded-swift-utilities) - Utility functions for Embedded Swift environments
- [tex-utilities](https://github.com/gnorium/tex-utilities) - TeX formula rendering with locally served KaTeX
- [web-apis](https://github.com/gnorium/web-apis) - Web API implementations for Swift WebAssembly
- [web-builders](https://github.com/gnorium/web-builders) - HTML, CSS, JS, and SVG DSL builders
- [web-components](https://github.com/gnorium/web-components) - Reusable UI components for web applications
- [web-formats](https://github.com/gnorium/web-formats) - Structured data format builders
- [web-security](https://github.com/gnorium/web-security) - Portable security utilities for web applications
- [web-tests](https://github.com/gnorium/web-tests) - Swift browser testing across Chrome and Safari
- [web-types](https://github.com/gnorium/web-types) - Shared web types for web applications
- [xml-utilities](https://github.com/gnorium/xml-utilities) - XML and TEI rendering utilities
