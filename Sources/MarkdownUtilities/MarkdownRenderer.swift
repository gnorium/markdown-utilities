import EmbeddedSwiftUtilities
#if SERVER
  import Foundation
  import Markdown
#endif

public struct MarkdownRenderer {
  /// Policy controlling how Markdown images (`![alt](src)`) are rendered.
  ///
  /// Plain enum (no `String` raw value) so `MarkdownUtilities` stays safe for
  /// Embedded Swift / WASI builds without referencing `_swift_stdlib_getNormData`.
  public enum ImagePolicy: Sendable {
    /// Automatically loads ONLY same-origin / relative image paths (`/...` excluding `//`
    /// and `/\`, or scheme-less relative paths). Remote `http://` / `https://` image
    /// URLs never emit `<img>`; instead they render as explicit reader-activated links
    /// `<a href="..." rel="noopener noreferrer" referrerpolicy="no-referrer" class="markdown-external-image">`.
    case sameOriginOnly
    /// Permits remote `http://` / `https://` images with `referrerpolicy="no-referrer"`.
    case allowRemoteNoReferrer
  }

  /// Maximum block container nesting depth (block quotes + nested lists) allowed
  /// before switching to bounded escaped plain-text rendering on SERVER.
  public static let maxServerNestingDepth = 32

  /// Maximum nested inline emphasis/strikethrough/bracket depth allowed on SERVER
  /// before switching to bounded escaped plain-text rendering.
  private static let maxServerInlineNestingDepth = 128

  /// Renders markdown to an HTML fragment string.
  ///
  /// - SERVER: swift-markdown + media extensions
  /// - CLIENT (WASM): lightweight CommonMark subset—streaming-safe for live SSE
  /// `codeBlock` writes a fence (its language and its escaped code) as the
  /// page frames one; a bare `<pre><code class="language-…">` without it.
  /// The client renders bare fences, framed on the page.
  ///
  /// Headings render one level down (`#` is an `<h2>`, `######` stays an
  /// `<h6>`): the text sits inside a page that owns its one `<h1>`. They
  /// carry an id only where the text names one (`{#custom-id}`), as the
  /// same text may stand on a page more than once.
  public static func render(
    _ markdown: String,
    imagePolicy: ImagePolicy = .sameOriginOnly,
    codeBlock: ((String, String) -> String)? = nil
  ) -> String {
    #if CLIENT
      let _ = codeBlock
      return renderClient(markdown, imagePolicy: imagePolicy)
    #elseif SERVER
      let normalized = normalizeLineEndings(markdown)
      if exceedsServerNestingSafety(normalized) {
        return renderBoundedPlainTextHTML(normalized)
      }
      let document = Document(parsing: normalized, options: .disableSmartOpts)
      let sourceIndex = ServerSourceIndex(normalized)
      var visitor = HTMLVisitor(imagePolicy: imagePolicy, sourceIndex: sourceIndex)
      visitor.codeBlock = codeBlock
      visitor.visit(document)
      return visitor.html.trimmingCharacters(in: .whitespacesAndNewlines)
    #else
      #error("MarkdownRenderer requires either CLIENT or SERVER to be defined")
    #endif
  }

  /// Normalizes `\r\n` and standalone `\r` to `\n` at the UTF-8 byte level so
  /// combining marks after `\r` (e.g. `\r\u{0301}`) never bypass normalization.
  /// Pure byte scan: zero stdlib Unicode normalization tables (WASI-safe).
  private static func normalizeLineEndings(_ markdown: String) -> String {
    var hasCR = false
    for b in markdown.utf8 {
      if b == 0x0D {
        hasCR = true
        break
      }
    }
    if !hasCR { return markdown }
    let bytes = Array(markdown.utf8)
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var i = 0
    while i < bytes.count {
      let b = bytes[i]
      if b == 0x0D {
        out.append(0x0A)
        if i + 1 < bytes.count && bytes[i + 1] == 0x0A {
          i += 2
        } else {
          i += 1
        }
      } else {
        out.append(b)
        i += 1
      }
    }
    return String(decoding: out, as: UTF8.self)
  }

  /// CommonMark 0.31.2 §4.6 HTML block kinds (types 1–7). Plain enum (no raw
  /// value) so shared pre-scans stay Embedded Swift / WASM safe.
  private enum HTMLBlockKind {
    case type1
    case type2
    case type3
    case type4
    case type5
    case type6
    case type7
  }

  /// CommonMark 0.31.2 §4.6 type-6 HTML block tag names delimited by `|`.
  /// Scanned via `StaticString.withUTF8Buffer` (zero heap allocations, WASI-safe).
  private static let htmlBlockType6Tags: StaticString =
    "|address|article|aside|base|basefont|blockquote|body|caption|center|col|colgroup|dd|details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|frame|frameset|h1|h2|h3|h4|h5|h6|head|header|hr|html|iframe|legend|li|link|main|menu|menuitem|nav|noframes|ol|optgroup|option|p|param|search|section|summary|table|tbody|td|tfoot|th|thead|title|tr|track|ul|"

  @inline(__always)
  private static func lowerASCIIByte(_ b: UInt8) -> UInt8 {
    (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
  }

  private static func matchesASCIIWord(
    in bytes: [UInt8],
    start: Int,
    end: Int,
    expected: StaticString
  ) -> Bool {
    let len = end - start
    return expected.withUTF8Buffer { buf in
      guard buf.count == len else { return false }
      var k = 0
      while k < len {
        if lowerASCIIByte(bytes[start + k]) != buf[k] { return false }
        k += 1
      }
      return true
    }
  }

  private static func isHTMLBlockType1Tag(in bytes: [UInt8], start: Int, end: Int) -> Bool {
    let len = end - start
    switch len {
    case 3: return matchesASCIIWord(in: bytes, start: start, end: end, expected: "pre")
    case 5: return matchesASCIIWord(in: bytes, start: start, end: end, expected: "style")
    case 6: return matchesASCIIWord(in: bytes, start: start, end: end, expected: "script")
    case 8: return matchesASCIIWord(in: bytes, start: start, end: end, expected: "textarea")
    default: return false
    }
  }

  private static func isHTMLBlockType6Tag(in bytes: [UInt8], start: Int, end: Int) -> Bool {
    let len = end - start
    guard len >= 1 && len <= 10 else { return false }
    return htmlBlockType6Tags.withUTF8Buffer { buf in
      let total = buf.count
      var p = 0
      while p < total {
        if buf[p] == 0x7C {  // '|'
          let candStart = p + 1
          if candStart + len < total && buf[candStart + len] == 0x7C {
            var matched = true
            var k = 0
            while k < len {
              if lowerASCIIByte(bytes[start + k]) != buf[candStart + k] {
                matched = false
                break
              }
              k += 1
            }
            if matched { return true }
          }
        }
        p += 1
      }
      return false
    }
  }

  /// Detects a CommonMark 0.31.2 §4.6 HTML block start (types 1–7) at `pos`
  /// (after 0–3 columns of indentation). Pure UTF-8 byte arithmetic (WASI-safe).
  private static func detectHTMLBlockStart(
    in bytes: [UInt8],
    from pos: Int,
    to lineEnd: Int,
    inParagraph: Bool
  ) -> HTMLBlockKind? {
    guard pos < lineEnd && bytes[pos] == 0x3C else { return nil }  // '<'
    guard pos + 1 < lineEnd else { return nil }
    let b1 = bytes[pos + 1]

    if b1 == 0x21 {  // '!'
      if pos + 3 < lineEnd && bytes[pos + 2] == 0x2D && bytes[pos + 3] == 0x2D {
        return .type2  // <!--
      }
      if pos + 8 < lineEnd
        && bytes[pos + 2] == 0x5B && bytes[pos + 3] == 0x43 && bytes[pos + 4] == 0x44
        && bytes[pos + 5] == 0x41 && bytes[pos + 6] == 0x54 && bytes[pos + 7] == 0x41
        && bytes[pos + 8] == 0x5B
      {
        return .type5  // <![CDATA[
      }
      if pos + 2 < lineEnd {
        let b2 = bytes[pos + 2]
        if (b2 >= 0x41 && b2 <= 0x5A) || (b2 >= 0x61 && b2 <= 0x7A) {
          return .type4  // <![A-Za-z]
        }
      }
      return nil
    }

    if b1 == 0x3F {  // '?'
      return .type3  // <?
    }

    let isClosing = (b1 == 0x2F)  // '/'
    let nameStart = isClosing ? (pos + 2) : (pos + 1)
    guard nameStart < lineEnd else { return nil }
    let first = bytes[nameStart]
    guard (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A) else {
      return nil
    }
    var nameEnd = nameStart + 1
    while nameEnd < lineEnd {
      let c = bytes[nameEnd]
      let isIdent = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
        || (c >= 0x30 && c <= 0x39) || c == 0x2D
      if !isIdent { break }
      nameEnd += 1
    }

    // Type 1: opening <pre, <script, <style, or <textarea followed by space, tab, `>`, or EOL.
    if !isClosing && isHTMLBlockType1Tag(in: bytes, start: nameStart, end: nameEnd) {
      if nameEnd == lineEnd || bytes[nameEnd] == 0x20 || bytes[nameEnd] == 0x09 || bytes[nameEnd] == 0x3E {
        return .type1
      }
    }

    // Type 6: opening or closing block tag followed by space, tab, EOL, `>`, or `/>`.
    if isHTMLBlockType6Tag(in: bytes, start: nameStart, end: nameEnd) {
      if nameEnd == lineEnd || bytes[nameEnd] == 0x20 || bytes[nameEnd] == 0x09 || bytes[nameEnd] == 0x3E
        || (bytes[nameEnd] == 0x2F && nameEnd + 1 < lineEnd && bytes[nameEnd + 1] == 0x3E)
      {
        return .type6
      }
    }

    // Type 7: complete open tag (excluding type-1 tag names) or closing tag alone on the line;
    // cannot interrupt a paragraph.
    if inParagraph { return nil }
    if isClosing {
      var p = nameEnd
      while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
      guard p < lineEnd && bytes[p] == 0x3E else { return nil }
      p += 1
      while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
      return p == lineEnd ? .type7 : nil
    }
    if isHTMLBlockType1Tag(in: bytes, start: nameStart, end: nameEnd) {
      return nil
    }
    var p = nameEnd
    while p < lineEnd {
      let wsStart = p
      while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
      guard p < lineEnd else { return nil }
      if bytes[p] == 0x3E {
        p += 1
        while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
        return p == lineEnd ? .type7 : nil
      }
      if bytes[p] == 0x2F && p + 1 < lineEnd && bytes[p + 1] == 0x3E {
        p += 2
        while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
        return p == lineEnd ? .type7 : nil
      }
      guard p > wsStart else { return nil }
      let attrFirst = bytes[p]
      let validAttrStart = (attrFirst >= 0x41 && attrFirst <= 0x5A)
        || (attrFirst >= 0x61 && attrFirst <= 0x7A) || attrFirst == 0x5F || attrFirst == 0x3A
      guard validAttrStart else { return nil }
      p += 1
      while p < lineEnd {
        let c = bytes[p]
        let validAttrChar = (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
          || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2E || c == 0x3A || c == 0x2D
        if !validAttrChar { break }
        p += 1
      }
      let afterAttrName = p
      while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
      if p < lineEnd && bytes[p] == 0x3D {  // '='
        p += 1
        while p < lineEnd && (bytes[p] == 0x20 || bytes[p] == 0x09) { p += 1 }
        guard p < lineEnd else { return nil }
        if bytes[p] == 0x27 {  // '\''
          p += 1
          while p < lineEnd && bytes[p] != 0x27 { p += 1 }
          guard p < lineEnd else { return nil }
          p += 1
        } else if bytes[p] == 0x22 {  // '"'
          p += 1
          while p < lineEnd && bytes[p] != 0x22 { p += 1 }
          guard p < lineEnd else { return nil }
          p += 1
        } else {
          let valStart = p
          while p < lineEnd {
            let c = bytes[p]
            if c == 0x20 || c == 0x09 || c == 0x22 || c == 0x27 || c == 0x3D
              || c == 0x3C || c == 0x3E || c == 0x60
            {
              break
            }
            p += 1
          }
          guard p > valStart else { return nil }
        }
      } else {
        p = afterAttrName
      }
    }
    return nil
  }

  /// Checks CommonMark 0.31.2 §4.6 closing conditions on a line for HTML block
  /// types 1–5 (types 6–7 close only on blank lines). Pure UTF-8 byte arithmetic.
  private static func htmlBlockClosesOnLine(
    _ kind: HTMLBlockKind,
    in bytes: [UInt8],
    from pos: Int,
    to lineEnd: Int
  ) -> Bool {
    switch kind {
    case .type1:
      var k = pos
      while k + 5 < lineEnd {
        if bytes[k] == 0x3C && bytes[k + 1] == 0x2F {  // "</"
          var closeEnd = k + 2
          while closeEnd < lineEnd && bytes[closeEnd] != 0x3E && (closeEnd - (k + 2)) <= 8 {
            closeEnd += 1
          }
          if closeEnd < lineEnd && bytes[closeEnd] == 0x3E
            && isHTMLBlockType1Tag(in: bytes, start: k + 2, end: closeEnd)
          {
            return true
          }
        }
        k += 1
      }
      return false
    case .type2:
      var k = pos
      while k + 2 < lineEnd {
        if bytes[k] == 0x2D && bytes[k + 1] == 0x2D && bytes[k + 2] == 0x3E { return true }
        k += 1
      }
      return false
    case .type3:
      var k = pos
      while k + 1 < lineEnd {
        if bytes[k] == 0x3F && bytes[k + 1] == 0x3E { return true }
        k += 1
      }
      return false
    case .type4:
      var k = pos
      while k < lineEnd {
        if bytes[k] == 0x3E { return true }
        k += 1
      }
      return false
    case .type5:
      var k = pos
      while k + 2 < lineEnd {
        if bytes[k] == 0x5D && bytes[k + 1] == 0x5D && bytes[k + 2] == 0x3E { return true }
        k += 1
      }
      return false
    case .type6, .type7:
      return false
    }
  }

  private static func isATXHeadingLine(in bytes: [UInt8], from pos: Int, to lineEnd: Int) -> Int? {
    guard pos < lineEnd && bytes[pos] == 0x23 else { return nil }  // '#'
    var run = 0
    while pos + run < lineEnd && bytes[pos + run] == 0x23 && run < 7 { run += 1 }
    guard run >= 1 && run <= 6 else { return nil }
    let after = pos + run
    guard after == lineEnd || bytes[after] == 0x20 || bytes[after] == 0x09 else { return nil }
    var content = after
    while content < lineEnd && (bytes[content] == 0x20 || bytes[content] == 0x09) { content += 1 }
    return content
  }

  private static func isSetextUnderline(in bytes: [UInt8], from pos: Int, to lineEnd: Int) -> Bool {
    guard pos < lineEnd && (bytes[pos] == 0x3D || bytes[pos] == 0x2D) else { return false }
    let ch = bytes[pos]
    var k = pos
    while k < lineEnd && bytes[k] == ch { k += 1 }
    while k < lineEnd && (bytes[k] == 0x20 || bytes[k] == 0x09) { k += 1 }
    return k == lineEnd
  }

  private static func decodeUTF8ScalarAt(_ pos: Int, in bytes: [UInt8], end: Int) -> UInt32? {
    guard pos >= 0, pos < end else { return nil }
    let b0 = bytes[pos]
    if b0 < 0x80 { return UInt32(b0) }
    if (b0 & 0xE0) == 0xC0, pos + 1 < end {
      return (UInt32(b0 & 0x1F) << 6) | UInt32(bytes[pos + 1] & 0x3F)
    }
    if (b0 & 0xF0) == 0xE0, pos + 2 < end {
      return (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[pos + 1] & 0x3F) << 6) | UInt32(bytes[pos + 2] & 0x3F)
    }
    if (b0 & 0xF8) == 0xF0, pos + 3 < end {
      return (UInt32(b0 & 0x07) << 18) | (UInt32(bytes[pos + 1] & 0x3F) << 12)
        | (UInt32(bytes[pos + 2] & 0x3F) << 6) | UInt32(bytes[pos + 3] & 0x3F)
    }
    return UInt32(b0)
  }

  private static func decodeUTF8ScalarBefore(_ pos: Int, in bytes: [UInt8], start bound: Int) -> UInt32? {
    guard pos > bound else { return nil }
    var start = pos - 1
    var steps = 0
    while start > bound && steps < 3 && (bytes[start] & 0xC0) == 0x80 {
      start -= 1
      steps += 1
    }
    return decodeUTF8ScalarAt(start, in: bytes, end: pos)
  }

  /// CommonMark §2.1 Unicode whitespace check (ASCII controls/space + Unicode `Zs`).
  /// `nil` (start/end of line) counts as whitespace. Pure integer arithmetic (WASI-safe).
  private static func isUnicodeWhitespace(_ cp: UInt32?) -> Bool {
    guard let cp else { return true }
    return cp == 32 || (cp >= 9 && cp <= 13) || cp == 0x00A0 || cp == 0x1680
      || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x202F || cp == 0x205F || cp == 0x3000
  }

  /// Iterative O(N), O(1)-stack pre-scan checking whether `markdown` exceeds
  /// `maxDepth` block-quote/container levels (respecting fenced code blocks,
  /// CommonMark §4.6 HTML blocks, and thematic breaks). Pure UTF-8 byte arithmetic
  /// (Embedded Swift / WASM safe).
  public static func exceedsNestingLimit(
    _ markdown: String,
    maxDepth: Int = maxServerNestingDepth
  ) -> Bool {
    if maxDepth < 0 { return true }
    let bytes = Array(markdown.utf8)
    let count = bytes.count
    if count == 0 { return false }

    enum BlockContainer {
      case quote
      case listItem(contentCol: Int)
    }

    func isRestBlank(from pos: Int, to end: Int) -> Bool {
      var k = pos
      while k < end {
        let b = bytes[k]
        if b != 0x20 && b != 0x09 { return false }
        k += 1
      }
      return true
    }

    func consumeListPostMarkerSpaces(
      pos: inout Int,
      col: inout Int,
      partialTab: inout Int,
      lineEnd: Int
    ) -> Int {
      let savedPos = pos
      let savedCol = col
      let savedPartial = partialTab
      var spaces = 0
      while spaces < 5 {
        if partialTab > 0 {
          partialTab -= 1
          col += 1
          spaces += 1
        } else if pos < lineEnd && bytes[pos] == 0x20 {
          pos += 1
          col += 1
          spaces += 1
        } else if pos < lineEnd && bytes[pos] == 0x09 {
          let tabWidth = 4 - (col % 4)
          pos += 1
          col += 1
          spaces += 1
          partialTab = tabWidth - 1
        } else {
          break
        }
      }
      if spaces == 0 || pos >= lineEnd || spaces >= 5 {
        // CommonMark §5.2: empty list item or indented code (>= 5 spaces) advances 1 col.
        pos = savedPos
        col = savedCol
        partialTab = savedPartial
        if partialTab > 0 {
          partialTab -= 1
          col += 1
        } else if pos < lineEnd && bytes[pos] == 0x20 {
          pos += 1
          col += 1
        } else if pos < lineEnd && bytes[pos] == 0x09 {
          let tabWidth = 4 - (col % 4)
          pos += 1
          col += 1
          partialTab = tabWidth - 1
        }
        return 1
      }
      return spaces
    }

    var openContainers: [BlockContainer] = []
    var inFence = false
    var fenceChar: UInt8 = 0
    var fenceLen = 0
    var fenceContainerDepth = 0
    var htmlBlockKind: HTMLBlockKind? = nil
    var htmlBlockContainerDepth = 0
    var inParagraph = false

    var lineStart = 0
    while lineStart <= count {
      var lineEnd = lineStart
      while lineEnd < count && bytes[lineEnd] != 0x0A && bytes[lineEnd] != 0x0D {
        lineEnd += 1
      }
      let nextLineStart: Int
      if lineEnd < count {
        if bytes[lineEnd] == 0x0D && lineEnd + 1 < count && bytes[lineEnd + 1] == 0x0A {
          nextLineStart = lineEnd + 2
        } else {
          nextLineStart = lineEnd + 1
        }
      } else {
        nextLineStart = count + 1
      }

      var pos = lineStart
      var col = 0
      var partialTab = 0

      // 1. Match existing open block containers from outermost to innermost.
      var matched = 0
      while matched < openContainers.count {
        switch openContainers[matched] {
        case .quote:
          let savedPos = pos
          let savedCol = col
          let savedPartial = partialTab
          var spaces = 0
          while spaces < 4 {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              spaces += 1
            } else if pos < lineEnd && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              spaces += 1
            } else if pos < lineEnd && bytes[pos] == 0x09 {
              let tabWidth = 4 - (col % 4)
              if spaces + tabWidth > 3 { break }
              pos += 1
              col += tabWidth
              spaces += tabWidth
            } else {
              break
            }
          }
          if spaces <= 3 && pos < lineEnd && bytes[pos] == 0x3E {
            pos += 1
            col += 1
            if pos < lineEnd {
              if bytes[pos] == 0x20 {
                pos += 1
                col += 1
              } else if bytes[pos] == 0x09 {
                let tabWidth = 4 - (col % 4)
                pos += 1
                col += 1
                partialTab = tabWidth - 1
              }
            }
            matched += 1
          } else {
            pos = savedPos
            col = savedCol
            partialTab = savedPartial
            matched = -matched - 1  // break out
          }
        case .listItem(let requiredCol):
          let savedPos = pos
          let savedCol = col
          let savedPartial = partialTab
          var consumed = 0
          while consumed < requiredCol {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              consumed += 1
            } else if pos < lineEnd && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              consumed += 1
            } else if pos < lineEnd && bytes[pos] == 0x09 {
              let tabWidth = 4 - (col % 4)
              pos += 1
              col += 1
              consumed += 1
              partialTab = tabWidth - 1
            } else {
              break
            }
          }
          if consumed == requiredCol {
            matched += 1
          } else if isRestBlank(from: pos, to: lineEnd) {
            // Loose lists stay open across blank lines.
            pos = lineEnd
            partialTab = 0
            matched += 1
          } else {
            pos = savedPos
            col = savedCol
            partialTab = savedPartial
            matched = -matched - 1  // break out
          }
        }
        if matched < 0 {
          matched = -(matched + 1)
          break
        }
      }

      if inFence {
        if matched < fenceContainerDepth {
          inFence = false
          inParagraph = false
          while openContainers.count > matched { openContainers.removeLast() }
        } else {
          // Inside an active fenced code block: only a closing fence can exit.
          var fPos = pos
          var fCol = col
          var fPartial = partialTab
          var spaces = 0
          while spaces < 4 {
            if fPartial > 0 {
              fPartial -= 1
              fCol += 1
              spaces += 1
            } else if fPos < lineEnd && bytes[fPos] == 0x20 {
              fPos += 1
              fCol += 1
              spaces += 1
            } else if fPos < lineEnd && bytes[fPos] == 0x09 {
              let tabWidth = 4 - (fCol % 4)
              if spaces + tabWidth > 3 { break }
              fPos += 1
              fCol += tabWidth
              spaces += tabWidth
            } else {
              break
            }
          }
          if spaces <= 3 && fPos < lineEnd && bytes[fPos] == fenceChar {
            var run = 0
            while fPos + run < lineEnd && bytes[fPos + run] == fenceChar { run += 1 }
            if run >= fenceLen && isRestBlank(from: fPos + run, to: lineEnd) {
              inFence = false
              inParagraph = false
            }
          }
          lineStart = nextLineStart
          continue
        }
      } else if let kind = htmlBlockKind {
        if matched < htmlBlockContainerDepth {
          htmlBlockKind = nil
          inParagraph = false
          while openContainers.count > matched { openContainers.removeLast() }
        } else {
          switch kind {
          case .type6, .type7:
            if isRestBlank(from: pos, to: lineEnd) {
              htmlBlockKind = nil
              inParagraph = false
            }
          case .type1, .type2, .type3, .type4, .type5:
            if htmlBlockClosesOnLine(kind, in: bytes, from: pos, to: lineEnd) {
              htmlBlockKind = nil
              inParagraph = false
            }
          }
          lineStart = nextLineStart
          continue
        }
      } else {
        while openContainers.count > matched { openContainers.removeLast() }
      }

      if isRestBlank(from: pos, to: lineEnd) {
        inParagraph = false
        lineStart = nextLineStart
        continue
      }

      // 2. Peel new block-container markers on the remainder of this line.
      while pos < lineEnd {
        var indent = 0
        while indent < 4 {
          if partialTab > 0 {
            partialTab -= 1
            col += 1
            indent += 1
          } else if pos < lineEnd && bytes[pos] == 0x20 {
            pos += 1
            col += 1
            indent += 1
          } else if pos < lineEnd && bytes[pos] == 0x09 {
            let tabWidth = 4 - (col % 4)
            pos += 1
            col += 1
            indent += 1
            partialTab = tabWidth - 1
          } else {
            break
          }
        }
        if pos >= lineEnd {
          inParagraph = false
          break
        }
        if indent >= 4 { break }

        let b = bytes[pos]

        // Block quote (`>`)
        if b == 0x3E {
          pos += 1
          col += 1
          if pos < lineEnd {
            if bytes[pos] == 0x20 {
              pos += 1
              col += 1
            } else if bytes[pos] == 0x09 {
              let tabWidth = 4 - (col % 4)
              pos += 1
              col += 1
              partialTab = tabWidth - 1
            }
          }
          openContainers.append(.quote)
          inParagraph = false
          if openContainers.count > maxDepth { return true }
          continue
        }

        // Opening fenced code block (``` or ~~~)
        if b == 0x60 || b == 0x7E {
          var run = 0
          while pos + run < lineEnd && bytes[pos + run] == b { run += 1 }
          if run >= 3 {
            var validFence = true
            if b == 0x60 {
              var k = pos + run
              while k < lineEnd {
                if bytes[k] == 0x60 {
                  validFence = false
                  break
                }
                k += 1
              }
            }
            if validFence {
              inFence = true
              fenceChar = b
              fenceLen = run
              fenceContainerDepth = openContainers.count
              inParagraph = false
              break
            }
          }
        }

        // CommonMark §4.6 HTML block (types 1–7): fences inside HTML blocks are raw HTML, not code fences.
        if b == 0x3C, let kind = detectHTMLBlockStart(in: bytes, from: pos, to: lineEnd, inParagraph: inParagraph) {
          inParagraph = false
          if !htmlBlockClosesOnLine(kind, in: bytes, from: pos, to: lineEnd) {
            htmlBlockKind = kind
            htmlBlockContainerDepth = openContainers.count
          }
          break
        }

        // Thematic break (`---`, `***`, `___`) takes precedence over list items.
        if b == 0x2D || b == 0x2A || b == 0x5F {
          var tbCount = 0
          var isTB = true
          var k = pos
          while k < lineEnd {
            let kb = bytes[k]
            if kb == b {
              tbCount += 1
            } else if kb != 0x20 && kb != 0x09 {
              isTB = false
              break
            }
            k += 1
          }
          if isTB && tbCount >= 3 {
            inParagraph = false
            break
          }
        }

        // ATX heading (`#`..`######`) or Setext underline closes any open paragraph.
        if isATXHeadingLine(in: bytes, from: pos, to: lineEnd) != nil {
          inParagraph = false
          break
        }
        if inParagraph && isSetextUnderline(in: bytes, from: pos, to: lineEnd) {
          inParagraph = false
          break
        }

        // Unordered list item (`-`, `*`, `+` followed by space/tab/EOL)
        if b == 0x2D || b == 0x2A || b == 0x2B {
          let afterMarker = pos + 1
          if afterMarker == lineEnd || bytes[afterMarker] == 0x20 || bytes[afterMarker] == 0x09 {
            pos = afterMarker
            col += 1
            let postSpaces = consumeListPostMarkerSpaces(
              pos: &pos, col: &col, partialTab: &partialTab, lineEnd: lineEnd)
            openContainers.append(.listItem(contentCol: indent + 1 + postSpaces))
            inParagraph = false
            if openContainers.count > maxDepth { return true }
            continue
          }
        }

        // Ordered list item (1–9 digits + `.` or `)` followed by space/tab/EOL)
        if b >= 0x30 && b <= 0x39 {
          var dEnd = pos
          while dEnd < lineEnd && bytes[dEnd] >= 0x30 && bytes[dEnd] <= 0x39 && (dEnd - pos) < 9 {
            dEnd += 1
          }
          if dEnd < lineEnd && (bytes[dEnd] == 0x2E || bytes[dEnd] == 0x29) {
            let afterMarker = dEnd + 1
            if afterMarker == lineEnd || bytes[afterMarker] == 0x20 || bytes[afterMarker] == 0x09 {
              let markerWidth = afterMarker - pos
              pos = afterMarker
              col += markerWidth
              let postSpaces = consumeListPostMarkerSpaces(
                pos: &pos, col: &col, partialTab: &partialTab, lineEnd: lineEnd)
              openContainers.append(.listItem(contentCol: indent + markerWidth + postSpaces))
              inParagraph = false
              if openContainers.count > maxDepth { return true }
              continue
            }
          }
        }

        inParagraph = true
        break
      }

      lineStart = nextLineStart
    }

    return false
  }

  /// Returns `true` iff `destination` starts case-insensitively with `http://`
  /// or `https://`. Pure UTF-8 byte arithmetic (Embedded Swift / WASM safe).
  static func isRemoteURL(_ destination: String) -> Bool {
    let bytes = Array(destination.utf8)
    func hasASCIIPrefix(_ prefix: [UInt8]) -> Bool {
      guard bytes.count >= prefix.count else { return false }
      for i in 0..<prefix.count {
        var b = bytes[i]
        if b >= 65 && b <= 90 { b += 32 }
        if b != prefix[i] { return false }
      }
      return true
    }
    if hasASCIIPrefix([104, 116, 116, 112, 115, 58, 47, 47]) { return true }  // https://
    if hasASCIIPrefix([104, 116, 116, 112, 58, 47, 47]) { return true }       // http://
    return false
  }

  /// Shared URL destination allowlist enforced identically on SERVER and CLIENT.
  /// Permits `https://`, `http://`, optional `mailto:`, fragment `#...`,
  /// root-relative `/...`, and relative paths whose first path segment contains
  /// no scheme colon (`:`), while rejecting control/whitespace bytes,
  /// protocol-relative `//`, `/\`, and leading `\`. Pure UTF-8 byte arithmetic
  /// (Embedded Swift / WASM safe).
  static func isSafeDestination(_ destination: String, allowMailto: Bool) -> Bool {
    let bytes = Array(destination.utf8)
    guard !bytes.isEmpty else { return false }
    for b in bytes where b <= 32 || b == 127 { return false }
    if bytes[0] == 92 /* '\' */ { return false }
    if bytes[0] == 47 /* '/' */ {
      if bytes.count >= 2 && (bytes[1] == 47 /* '/' */ || bytes[1] == 92 /* '\' */) {
        return false
      }
      return true
    }
    if bytes[0] == 35 /* '#' */ { return true }
    var hasSchemeColon = false
    for b in bytes {
      if b == 58 /* ':' */ {
        hasSchemeColon = true
        break
      }
      if b == 47 /* '/' */ || b == 63 /* '?' */ || b == 35 /* '#' */ {
        break
      }
    }
    if !hasSchemeColon { return true }

    func hasASCIIPrefix(_ prefix: [UInt8]) -> Bool {
      guard bytes.count >= prefix.count else { return false }
      for i in 0..<prefix.count {
        var b = bytes[i]
        if b >= 65 && b <= 90 { b += 32 }
        if b != prefix[i] { return false }
      }
      return true
    }
    if hasASCIIPrefix([104, 116, 116, 112, 115, 58, 47, 47]) { return true }  // https://
    if hasASCIIPrefix([104, 116, 116, 112, 58, 47, 47]) { return true }       // http://
    if allowMailto && hasASCIIPrefix([109, 97, 105, 108, 116, 111, 58]) { return true }  // mailto:
    return false
  }

  #if SERVER
    /// Markdown as the text it reads (user, 2026-10-11): what its syntax
    /// says, not the syntax—emphasis, list and heading marks gone, a link
    /// its text, code its code, raw HTML its literal text, an image its
    /// description—its white space collapsed to single spaces on one line.
    ///
    /// Stops early once `maxCharacters` collapsed characters have been emitted
    /// (used by `LocutionsView.preview` with `500`), guarded by
    /// `exceedsNestingLimit` so deep nesting never enters recursive cmark
    /// conversion.
    public static func plainText(_ markdown: String, maxCharacters: Int? = nil) -> String {
      if let maxCharacters, maxCharacters <= 0 { return "" }
      let normalized = normalizeLineEndings(markdown)
      if exceedsServerNestingSafety(normalized) {
        return iterativePlainText(normalized, maxCharacters: maxCharacters)
      }
      if let maxCharacters,
        let sliced = sliceForPlainTextPreview(normalized, maxCharacters: maxCharacters)
      {
        let slicedIndex = ServerSourceIndex(sliced)
        var reader = PlainTextReader(maxCharacters: maxCharacters, sourceIndex: slicedIndex)
        reader.visit(Document(parsing: sliced, options: .disableSmartOpts))
        if reader.reachedLimit {
          return reader.result
        }
      }
      let sourceIndex = ServerSourceIndex(normalized)
      var reader = PlainTextReader(maxCharacters: maxCharacters, sourceIndex: sourceIndex)
      reader.visit(Document(parsing: normalized, options: .disableSmartOpts))
      return reader.result
    }

    static func exceedsServerNestingSafety(_ normalized: String) -> Bool {
      exceedsNestingLimit(normalized, maxDepth: maxServerNestingDepth)
        || exceedsInlineNestingLimit(normalized, maxDepth: maxServerInlineNestingDepth)
    }

    /// Iterative O(N) guard against deeply nested inline emphasis, strikethrough,
    /// or image/link brackets (e.g. 5,000 nested `**...**` or `![![...`) that
    /// would otherwise recurse proportionally in `swift-markdown`'s converter.
    private static func exceedsInlineNestingLimit(_ normalized: String, maxDepth: Int) -> Bool {
      let bytes = Array(normalized.utf8)
      let count = bytes.count
      if maxDepth > count / 2 { return false }

      enum BlockContainer {
        case quote
        case listItem(contentCol: Int)
      }

      func isRestBlank(from pos: Int, to end: Int) -> Bool {
        var k = pos
        while k < end {
          let b = bytes[k]
          if b != 0x20 && b != 0x09 { return false }
          k += 1
        }
        return true
      }

      func consumeListPostMarkerSpaces(
        pos: inout Int,
        col: inout Int,
        partialTab: inout Int,
        lineEnd: Int
      ) -> Int {
        let savedPos = pos
        let savedCol = col
        let savedPartial = partialTab
        var spaces = 0
        while spaces < 5 {
          if partialTab > 0 {
            partialTab -= 1
            col += 1
            spaces += 1
          } else if pos < lineEnd && bytes[pos] == 0x20 {
            pos += 1
            col += 1
            spaces += 1
          } else if pos < lineEnd && bytes[pos] == 0x09 {
            let tabWidth = 4 - (col % 4)
            pos += 1
            col += 1
            spaces += 1
            partialTab = tabWidth - 1
          } else {
            break
          }
        }
        if spaces == 0 || pos >= lineEnd || spaces >= 5 {
          pos = savedPos
          col = savedCol
          partialTab = savedPartial
          if partialTab > 0 {
            partialTab -= 1
            col += 1
          } else if pos < lineEnd && bytes[pos] == 0x20 {
            pos += 1
            col += 1
          } else if pos < lineEnd && bytes[pos] == 0x09 {
            let tabWidth = 4 - (col % 4)
            pos += 1
            col += 1
            partialTab = tabWidth - 1
          }
          return 1
        }
        return spaces
      }

      // Lazy O(n) shared backtick run index eliminates quadratic rescans on
      // unmatched backtick runs of distinct lengths.
      var backticks: BacktickIndex? = nil
      func closingBacktick(after minPos: Int, length: Int) -> Int? {
        if let existing = backticks {
          return existing.closingRun(after: minPos, length: length)
        }
        let built = BacktickIndex(bytes: bytes, start: 0, end: count)
        backticks = built
        return built.closingRun(after: minPos, length: length)
      }

      var openContainers: [BlockContainer] = []
      var inFence = false
      var fenceChar: UInt8 = 0
      var fenceLen = 0
      var fenceContainerDepth = 0
      var htmlBlockKind: HTMLBlockKind? = nil
      var htmlBlockContainerDepth = 0
      var inParagraph = false

      // Per-paragraph active opener depth + closed opener count.
      var activeStar = 0
      var peakStar = 0
      var closedStar = 0
      var activeUnder = 0
      var peakUnder = 0
      var closedUnder = 0
      var activeTilde = 0
      var peakTilde = 0
      var closedTilde = 0
      var activeBracket = 0
      var peakBracket = 0
      var closedBracket = 0

      func resetParagraph() {
        activeStar = 0; peakStar = 0; closedStar = 0
        activeUnder = 0; peakUnder = 0; closedUnder = 0
        activeTilde = 0; peakTilde = 0; closedTilde = 0
        activeBracket = 0; peakBracket = 0; closedBracket = 0
      }

      var lineStart = 0
      while lineStart < count {
        var lineEnd = lineStart
        while lineEnd < count && bytes[lineEnd] != 0x0A { lineEnd += 1 }
        let nextLine = lineEnd < count ? lineEnd + 1 : count

        var pos = lineStart
        var col = 0
        var partialTab = 0

        // 1. Match existing open block containers from outermost to innermost.
        var matched = 0
        while matched < openContainers.count {
          switch openContainers[matched] {
          case .quote:
            let savedPos = pos
            let savedCol = col
            let savedPartial = partialTab
            var spaces = 0
            while spaces < 4 {
              if partialTab > 0 {
                partialTab -= 1
                col += 1
                spaces += 1
              } else if pos < lineEnd && bytes[pos] == 0x20 {
                pos += 1
                col += 1
                spaces += 1
              } else if pos < lineEnd && bytes[pos] == 0x09 {
                let tabWidth = 4 - (col % 4)
                if spaces + tabWidth > 3 { break }
                pos += 1
                col += tabWidth
                spaces += tabWidth
              } else {
                break
              }
            }
            if spaces <= 3 && pos < lineEnd && bytes[pos] == 0x3E {
              pos += 1
              col += 1
              if pos < lineEnd {
                if bytes[pos] == 0x20 {
                  pos += 1
                  col += 1
                } else if bytes[pos] == 0x09 {
                  let tabWidth = 4 - (col % 4)
                  pos += 1
                  col += 1
                  partialTab = tabWidth - 1
                }
              }
              matched += 1
            } else {
              pos = savedPos
              col = savedCol
              partialTab = savedPartial
              matched = -matched - 1
            }
          case .listItem(let requiredCol):
            let savedPos = pos
            let savedCol = col
            let savedPartial = partialTab
            var consumed = 0
            while consumed < requiredCol {
              if partialTab > 0 {
                partialTab -= 1
                col += 1
                consumed += 1
              } else if pos < lineEnd && bytes[pos] == 0x20 {
                pos += 1
                col += 1
                consumed += 1
              } else if pos < lineEnd && bytes[pos] == 0x09 {
                let tabWidth = 4 - (col % 4)
                pos += 1
                col += 1
                consumed += 1
                partialTab = tabWidth - 1
              } else {
                break
              }
            }
            if consumed == requiredCol {
              matched += 1
            } else if isRestBlank(from: pos, to: lineEnd) {
              pos = lineEnd
              partialTab = 0
              matched += 1
            } else {
              pos = savedPos
              col = savedCol
              partialTab = savedPartial
              matched = -matched - 1
            }
          }
          if matched < 0 {
            matched = -(matched + 1)
            break
          }
        }

        if inFence {
          if matched < fenceContainerDepth {
            inFence = false
            inParagraph = false
            while openContainers.count > matched { openContainers.removeLast() }
          } else {
            var fPos = pos
            var fCol = col
            var fPartial = partialTab
            var spaces = 0
            while spaces < 4 {
              if fPartial > 0 {
                fPartial -= 1
                fCol += 1
                spaces += 1
              } else if fPos < lineEnd && bytes[fPos] == 0x20 {
                fPos += 1
                fCol += 1
                spaces += 1
              } else if fPos < lineEnd && bytes[fPos] == 0x09 {
                let tabWidth = 4 - (fCol % 4)
                if spaces + tabWidth > 3 { break }
                fPos += 1
                fCol += tabWidth
                spaces += tabWidth
              } else {
                break
              }
            }
            if spaces <= 3 && fPos < lineEnd && bytes[fPos] == fenceChar {
              var run = 0
              while fPos + run < lineEnd && bytes[fPos + run] == fenceChar { run += 1 }
              if run >= fenceLen && isRestBlank(from: fPos + run, to: lineEnd) {
                inFence = false
                inParagraph = false
              }
            }
            lineStart = nextLine
            continue
          }
        } else if let kind = htmlBlockKind {
          if matched < htmlBlockContainerDepth {
            htmlBlockKind = nil
            inParagraph = false
            while openContainers.count > matched { openContainers.removeLast() }
          } else {
            switch kind {
            case .type6, .type7:
              if isRestBlank(from: pos, to: lineEnd) {
                htmlBlockKind = nil
                inParagraph = false
                resetParagraph()
              }
            case .type1, .type2, .type3, .type4, .type5:
              if htmlBlockClosesOnLine(kind, in: bytes, from: pos, to: lineEnd) {
                htmlBlockKind = nil
                inParagraph = false
              }
            }
            lineStart = nextLine
            continue
          }
        } else {
          while openContainers.count > matched { openContainers.removeLast() }
        }

        if isRestBlank(from: pos, to: lineEnd) {
          resetParagraph()
          inParagraph = false
          lineStart = nextLine
          continue
        }

        // 2. Peel new block containers & leaf block boundaries on this line.
        var skipInline = false
        var resetAfterLine = false
        var inlineStart = pos
        while pos < lineEnd {
          var indent = 0
          while indent < 4 {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              indent += 1
            } else if pos < lineEnd && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              indent += 1
            } else if pos < lineEnd && bytes[pos] == 0x09 {
              let tabWidth = 4 - (col % 4)
              pos += 1
              col += 1
              indent += 1
              partialTab = tabWidth - 1
            } else {
              break
            }
          }
          if pos >= lineEnd {
            resetParagraph()
            inParagraph = false
            skipInline = true
            break
          }
          if indent >= 4 {
            if !inParagraph {
              resetParagraph()
              skipInline = true
            }
            inlineStart = pos
            break
          }

          let b = bytes[pos]

          // Block quote (`>`)
          if b == 0x3E {
            pos += 1
            col += 1
            if pos < lineEnd {
              if bytes[pos] == 0x20 {
                pos += 1
                col += 1
              } else if bytes[pos] == 0x09 {
                let tabWidth = 4 - (col % 4)
                pos += 1
                col += 1
                partialTab = tabWidth - 1
              }
            }
            openContainers.append(.quote)
            resetParagraph()
            inParagraph = false
            continue
          }

          // Opening fenced code block (``` or ~~~)
          if b == 0x60 || b == 0x7E {
            var run = 0
            while pos + run < lineEnd && bytes[pos + run] == b { run += 1 }
            if run >= 3 {
              var valid = true
              if b == 0x60 {
                var k = pos + run
                while k < lineEnd {
                  if bytes[k] == 0x60 { valid = false; break }
                  k += 1
                }
              }
              if valid {
                resetParagraph()
                inFence = true
                fenceChar = b
                fenceLen = run
                fenceContainerDepth = openContainers.count
                inParagraph = false
                skipInline = true
                break
              }
            }
          }

          // CommonMark §4.6 HTML block (types 1–7): prevents fences inside HTML blocks from flipping `inFence`.
          if b == 0x3C, let kind = detectHTMLBlockStart(in: bytes, from: pos, to: lineEnd, inParagraph: inParagraph) {
            resetParagraph()
            inParagraph = false
            if !htmlBlockClosesOnLine(kind, in: bytes, from: pos, to: lineEnd) {
              htmlBlockKind = kind
              htmlBlockContainerDepth = openContainers.count
            }
            skipInline = true
            break
          }

          // Thematic break (`---`, `***`, `___`)
          if b == 0x2D || b == 0x2A || b == 0x5F {
            var tbCount = 0
            var isTB = true
            var k = pos
            while k < lineEnd {
              let kb = bytes[k]
              if kb == b {
                tbCount += 1
              } else if kb != 0x20 && kb != 0x09 {
                isTB = false
                break
              }
              k += 1
            }
            if isTB && tbCount >= 3 {
              resetParagraph()
              inParagraph = false
              skipInline = true
              break
            }
          }

          // ATX heading (`#`..`######`): still scan its inline content, then reset.
          if let contentStart = isATXHeadingLine(in: bytes, from: pos, to: lineEnd) {
            resetParagraph()
            inParagraph = false
            inlineStart = contentStart
            resetAfterLine = true
            break
          }

          // Setext underline closes any open paragraph.
          if inParagraph && isSetextUnderline(in: bytes, from: pos, to: lineEnd) {
            resetParagraph()
            inParagraph = false
            skipInline = true
            break
          }

          // Unordered list item (`-`, `*`, `+` followed by space/tab/EOL)
          if b == 0x2D || b == 0x2A || b == 0x2B {
            let afterMarker = pos + 1
            if afterMarker == lineEnd || bytes[afterMarker] == 0x20 || bytes[afterMarker] == 0x09 {
              pos = afterMarker
              col += 1
              let postSpaces = consumeListPostMarkerSpaces(
                pos: &pos, col: &col, partialTab: &partialTab, lineEnd: lineEnd)
              openContainers.append(.listItem(contentCol: indent + 1 + postSpaces))
              resetParagraph()
              inParagraph = false
              continue
            }
          }

          // Ordered list item (1–9 digits + `.` or `)` followed by space/tab/EOL)
          if b >= 0x30 && b <= 0x39 {
            var dEnd = pos
            while dEnd < lineEnd && bytes[dEnd] >= 0x30 && bytes[dEnd] <= 0x39 && (dEnd - pos) < 9 {
              dEnd += 1
            }
            if dEnd < lineEnd && (bytes[dEnd] == 0x2E || bytes[dEnd] == 0x29) {
              let afterMarker = dEnd + 1
              if afterMarker == lineEnd || bytes[afterMarker] == 0x20 || bytes[afterMarker] == 0x09 {
                let markerWidth = afterMarker - pos
                pos = afterMarker
                col += markerWidth
                let postSpaces = consumeListPostMarkerSpaces(
                  pos: &pos, col: &col, partialTab: &partialTab, lineEnd: lineEnd)
                openContainers.append(.listItem(contentCol: indent + markerWidth + postSpaces))
                resetParagraph()
                inParagraph = false
                continue
              }
            }
          }

          inParagraph = true
          inlineStart = pos
          break
        }

        if skipInline {
          lineStart = nextLine
          continue
        }

        // Scan inline tokens on this line (skipping backslash escapes and inline code spans).
        var i = inlineStart
        while i < lineEnd {
          let b = bytes[i]
          if b == 0x5C && i + 1 < lineEnd && isASCIIPunctuation(bytes[i + 1]) {
            i += 2
            continue
          }
          if b == 0x60 {
            var run = 1
            while i + run < lineEnd && bytes[i + run] == 0x60 { run += 1 }
            // Skip inline code span if closed on this line via shared O(log K) BacktickIndex.
            if let closing = closingBacktick(after: i + run, length: run), closing < lineEnd {
              i = closing + run
            } else {
              i += run
            }
            continue
          }
          if b == 0x5B {  // '['
            activeBracket += 1
            if activeBracket > peakBracket { peakBracket = activeBracket }
            i += 1
            continue
          }
          if b == 0x5D {  // ']'
            if activeBracket > 0 {
              activeBracket -= 1
              closedBracket += 1
              if peakBracket > maxDepth && closedBracket > maxDepth { return true }
            }
            i += 1
            continue
          }
          if b == 0x2A || b == 0x5F || b == 0x7E {  // '*', '_', '~'
            var runEnd = i + 1
            while runEnd < lineEnd && bytes[runEnd] == b { runEnd += 1 }
            let runLen = runEnd - i
            let before = decodeUTF8ScalarBefore(i, in: bytes, start: inlineStart)
            let after = decodeUTF8ScalarAt(runEnd, in: bytes, end: lineEnd)
            let beforeWS = isUnicodeWhitespace(before)
            let afterWS = isUnicodeWhitespace(after)
            let beforePunct = !beforeWS && (before.map(isUnicodePunctuationOrSymbol) ?? false)
            let afterPunct = !afterWS && (after.map(isUnicodePunctuationOrSymbol) ?? false)
            let leftFlank = !afterWS && (!afterPunct || beforeWS || beforePunct)
            let rightFlank = !beforeWS && (!beforePunct || afterWS || afterPunct)
            let canOpen: Bool
            let canClose: Bool
            if b == 0x5F {
              canOpen = leftFlank && (!rightFlank || beforePunct)
              canClose = rightFlank && (!leftFlank || afterPunct)
            } else {
              canOpen = leftFlank
              canClose = rightFlank
            }
            if canOpen || canClose {
              func stepDelim(_ active: inout Int, _ peak: inout Int, _ closed: inout Int) -> Bool {
                if canOpen && canClose {
                  // Dual-flanking delimiters may fail to close prior runs (e.g.
                  // CommonMark §6.2 rule-of-3 or mismatched GFM `~`/`~~`), so never
                  // let them shrink the conservative active-opener depth bound.
                  if active > 0 {
                    closed += min(active, runLen)
                  }
                  active += runLen
                  if active > peak { peak = active }
                  if peak > maxDepth && closed > maxDepth { return true }
                  return false
                }
                var remaining = runLen
                if canClose && active > 0 {
                  let matched = min(active, remaining)
                  active -= matched
                  closed += matched
                  remaining -= matched
                  if peak > maxDepth && closed > maxDepth { return true }
                }
                if canOpen && remaining > 0 {
                  active += remaining
                  if active > peak { peak = active }
                }
                return false
              }
              if b == 0x2A {
                if stepDelim(&activeStar, &peakStar, &closedStar) { return true }
              } else if b == 0x5F {
                if stepDelim(&activeUnder, &peakUnder, &closedUnder) { return true }
              } else {
                if stepDelim(&activeTilde, &peakTilde, &closedTilde) { return true }
              }
            }
            i = runEnd
            continue
          }
          i += 1
        }
        if resetAfterLine {
          resetParagraph()
        }
        lineStart = nextLine
      }
      return false
    }

    /// Safe `<p>`-wrapped HTML-escaped plain-text fallback when a stored
    /// Markdown body exceeds `maxServerNestingDepth`, preserving
    /// paragraph and line breaks without invoking recursive cmark conversion.
    private static func renderBoundedPlainTextHTML(_ normalized: String) -> String {
      let bytes = Array(normalized.utf8)
      let count = bytes.count
      var paragraphs: [String] = []
      var currentLines: [String] = []

      func escapeBytes(_ slice: ArraySlice<UInt8>) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(slice.count)
        for b in slice {
          switch b {
          case 38: out.append(contentsOf: [38, 97, 109, 112, 59])        // &amp;
          case 60: out.append(contentsOf: [38, 108, 116, 59])            // &lt;
          case 62: out.append(contentsOf: [38, 103, 116, 59])            // &gt;
          case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59])  // &quot;
          case 39: out.append(contentsOf: [38, 35, 51, 57, 59])          // &#39;
          default: out.append(b)
          }
        }
        return String(decoding: out, as: UTF8.self)
      }

      func flushParagraph() {
        guard !currentLines.isEmpty else { return }
        paragraphs.append("<p>" + currentLines.joined(separator: "<br>") + "</p>")
        currentLines.removeAll(keepingCapacity: true)
      }

      var lineStart = 0
      while lineStart <= count {
        var lineEnd = lineStart
        while lineEnd < count && bytes[lineEnd] != 0x0A { lineEnd += 1 }
        var isBlank = true
        var i = lineStart
        while i < lineEnd {
          if bytes[i] != 0x20 && bytes[i] != 0x09 {
            isBlank = false
            break
          }
          i += 1
        }
        if isBlank {
          flushParagraph()
        } else {
          currentLines.append(escapeBytes(bytes[lineStart..<lineEnd]))
        }
        if lineEnd >= count { break }
        lineStart = lineEnd + 1
      }
      flushParagraph()
      return paragraphs.joined(separator: "\n")
    }

    /// Grapheme-safe whitespace-collapsing plain-text accumulator.
    /// Keeps the trailing extended grapheme cluster open across inline-node
    /// boundaries so combining marks (e.g. `` `a` `` + U+0301), ZWJ sequences,
    /// and regional indicators never split at `maxCharacters`.
    private struct CollapsedPlainTextAccumulator {
      let maxCharacters: Int?
      private var finalized = ""
      private var trailingCluster = ""
      private var finalizedCount = 0
      private var pendingSpace = false
      var reachedLimit = false

      var hasOutput: Bool {
        !finalized.isEmpty || !trailingCluster.isEmpty
      }

      var result: String {
        trailingCluster.isEmpty ? finalized : finalized + trailingCluster
      }

      init(maxCharacters: Int? = nil) {
        self.maxCharacters = maxCharacters
        if let limit = maxCharacters {
          finalized.reserveCapacity(min(limit, 1_024))
        }
      }

      mutating func markBreak() {
        guard !reachedLimit else { return }
        if hasOutput { pendingSpace = true }
      }

      private mutating func emitScalar(_ scalar: Unicode.Scalar) {
        guard !reachedLimit else { return }
        if trailingCluster.isEmpty {
          if let limit = maxCharacters, finalizedCount >= limit {
            reachedLimit = true
            return
          }
          trailingCluster.unicodeScalars.append(scalar)
          return
        }
        trailingCluster.unicodeScalars.append(scalar)
        let nextBoundary = trailingCluster.index(after: trailingCluster.startIndex)
        if nextBoundary < trailingCluster.endIndex {
          // The leading extended grapheme cluster is now definitively finalized.
          finalized.append(contentsOf: trailingCluster[..<nextBoundary])
          finalizedCount += 1
          if let limit = maxCharacters, finalizedCount >= limit {
            trailingCluster = ""
            reachedLimit = true
            return
          }
          trailingCluster = String(trailingCluster[nextBoundary...])
        }
      }

      mutating func appendCollapsed(_ chunk: String) {
        guard !reachedLimit else { return }
        for scalar in chunk.unicodeScalars {
          if scalar.properties.isWhitespace {
            if hasOutput { pendingSpace = true }
          } else {
            if pendingSpace {
              emitScalar(" ")
              pendingSpace = false
              if reachedLimit { return }
            }
            emitScalar(scalar)
            if reachedLimit { return }
          }
        }
      }
    }

    /// Iterative plain-text extraction used when Markdown exceeds server nesting
    /// limits: strips block-quote, list, and ATX heading prefixes without
    /// recursion, collapsing whitespace and stopping at `maxCharacters`.
    private static func iterativePlainText(_ normalized: String, maxCharacters: Int?) -> String {
      var acc = CollapsedPlainTextAccumulator(maxCharacters: maxCharacters)

      let bytes = Array(normalized.utf8)
      let count = bytes.count
      var lineStart = 0

      while lineStart < count && !acc.reachedLimit {
        var lineEnd = lineStart
        while lineEnd < count && bytes[lineEnd] != 0x0A { lineEnd += 1 }
        let nextLine = lineEnd < count ? lineEnd + 1 : count

        // Iteratively strip leading block-quote (`>`) and list markers.
        var pos = lineStart
        while pos < lineEnd {
          while pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
          if pos >= lineEnd { break }
          let b = bytes[pos]
          if b == 0x3E {  // '>'
            pos += 1
            if pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
            continue
          }
          if (b == 0x2D || b == 0x2A || b == 0x2B)
            && (pos + 1 == lineEnd || bytes[pos + 1] == 0x20 || bytes[pos + 1] == 0x09)
          {
            pos += 1
            if pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
            continue
          }
          if b >= 0x30 && b <= 0x39 {
            var dEnd = pos
            while dEnd < lineEnd && bytes[dEnd] >= 0x30 && bytes[dEnd] <= 0x39 && (dEnd - pos) < 9 {
              dEnd += 1
            }
            if dEnd < lineEnd && (bytes[dEnd] == 0x2E || bytes[dEnd] == 0x29)
              && (dEnd + 1 == lineEnd || bytes[dEnd + 1] == 0x20 || bytes[dEnd + 1] == 0x09)
            {
              pos = dEnd + 1
              if pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
              continue
            }
          }
          break
        }

        // Strip ATX heading prefix (`#`..`######` followed by whitespace or EOL).
        var strippedHeading = false
        if pos < lineEnd && bytes[pos] == 0x23 {
          var hashes = 0
          while pos + hashes < lineEnd && hashes < 6 && bytes[pos + hashes] == 0x23 { hashes += 1 }
          if pos + hashes == lineEnd
            || bytes[pos + hashes] == 0x20
            || bytes[pos + hashes] == 0x09
          {
            pos += hashes
            while pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
            strippedHeading = true
          }
        }

        if pos < lineEnd {
          acc.markBreak()
          var lineStr = String(decoding: bytes[pos..<lineEnd], as: UTF8.self)
          if strippedHeading {
            lineStr = extractHeadingID(lineStr).text
          }
          acc.appendCollapsed(lineStr)
        }

        lineStart = nextLine
      }
      return acc.result
    }

    /// Pre-slices very large Markdown inputs on a safe top-level blank-line
    /// boundary once generous non-syntax content has accumulated (and no
    /// reference-style link pattern was seen), avoiding full-body AST allocation
    /// for 500-character previews.
    private static func sliceForPlainTextPreview(_ normalized: String, maxCharacters: Int) -> String? {
      let byteCount = normalized.utf8.count
      guard maxCharacters < byteCount else { return nil }
      let scaled16 = maxCharacters.multipliedReportingOverflow(by: 16)
      guard !scaled16.overflow else { return nil }
      let minTotalBytes = max(scaled16.partialValue, 8_192)
      guard byteCount > minTotalBytes else { return nil }
      let scaled4 = maxCharacters.multipliedReportingOverflow(by: 4)
      guard !scaled4.overflow else { return nil }
      let targetVisibleUnits = max(scaled4.partialValue, 2_048)
      let bytes = Array(normalized.utf8)

      var visibleUnits = 0
      var inFence = false
      var fenceChar: UInt8 = 0
      var fenceLen = 0
      var parenDepth = 0
      var lineStart = 0

      while lineStart < bytes.count {
        var lineEnd = lineStart
        while lineEnd < bytes.count && bytes[lineEnd] != 0x0A { lineEnd += 1 }
        let nextLine = lineEnd < bytes.count ? lineEnd + 1 : bytes.count

        var lead = lineStart
        while lead < lineEnd && (bytes[lead] == 0x20 || bytes[lead] == 0x09) { lead += 1 }

        if inFence {
          if lead - lineStart <= 3 && lead < lineEnd && bytes[lead] == fenceChar {
            var run = 0
            while lead + run < lineEnd && bytes[lead + run] == fenceChar { run += 1 }
            if run >= fenceLen {
              var k = lead + run
              var blankAfter = true
              while k < lineEnd {
                if bytes[k] != 0x20 && bytes[k] != 0x09 { blankAfter = false; break }
                k += 1
              }
              if blankAfter { inFence = false }
            }
          }
          lineStart = nextLine
          continue
        }

        if lead == lineEnd {
          if visibleUnits >= targetVisibleUnits && parenDepth == 0 {
            return String(decoding: bytes[0..<lineStart], as: UTF8.self)
          }
          parenDepth = 0
          lineStart = nextLine
          continue
        }

        if lead - lineStart <= 3 && (bytes[lead] == 0x60 || bytes[lead] == 0x7E) {
          let ch = bytes[lead]
          var run = 0
          while lead + run < lineEnd && bytes[lead + run] == ch { run += 1 }
          if run >= 3 {
            var valid = true
            if ch == 0x60 {
              var k = lead + run
              while k < lineEnd {
                if bytes[k] == 0x60 { valid = false; break }
                k += 1
              }
            }
            if valid {
              inFence = true
              fenceChar = ch
              fenceLen = run
              lineStart = nextLine
              continue
            }
          }
        }

        var i = lead
        while i < lineEnd {
          let b = bytes[i]
          if b == 0x5D {  // ']' not followed by '(' could be a reference-style link.
            if i + 1 >= lineEnd || bytes[i + 1] != 0x28 {
              return nil
            }
          } else if b == 0x28 {
            parenDepth += 1
          } else if b == 0x29 {
            if parenDepth > 0 { parenDepth -= 1 }
          } else if parenDepth == 0 {
            if (b >= 0x30 && b <= 0x39)
              || (b >= 0x41 && b <= 0x5A)
              || (b >= 0x61 && b <= 0x7A)
              || (b >= 0xC0)
            {
              visibleUnits += 1
            }
          }
          i += 1
        }

        lineStart = nextLine
      }
      return nil
    }

    /// Original UTF-8 line index for SERVER `swift-markdown` AST inspection:
    /// preserves raw escapes for heading IDs and video `@[...]` markers,
    /// and determines CommonMark §5.3 tight vs. loose lists.
    fileprivate struct ServerSourceIndex {
      let bytes: [UInt8]
      let lineStarts: [Int]
      let lineEnds: [Int]

      init(_ normalized: String) {
        let utf8 = Array(normalized.utf8)
        self.bytes = utf8
        var starts: [Int] = []
        var ends: [Int] = []
        var pos = 0
        while true {
          starts.append(pos)
          var end = pos
          while end < utf8.count && utf8[end] != 0x0A { end += 1 }
          ends.append(end)
          if end >= utf8.count { break }
          pos = end + 1
        }
        self.lineStarts = starts
        self.lineEnds = ends
      }

      func lineBytes(at line: Int) -> ArraySlice<UInt8>? {
        guard line >= 1 && line <= lineStarts.count else { return nil }
        return bytes[lineStarts[line - 1]..<lineEnds[line - 1]]
      }

      func slice(_ range: SourceRange) -> [UInt8]? {
        let startLine = range.lowerBound.line
        let endLine = range.upperBound.line
        guard startLine >= 1 && startLine <= lineStarts.count,
          endLine >= 1 && endLine <= lineStarts.count
        else { return nil }
        let startByte = lineStarts[startLine - 1] + (range.lowerBound.column - 1)
        let endByte = lineStarts[endLine - 1] + (range.upperBound.column - 1)
        guard startByte >= 0 && startByte <= endByte && endByte <= bytes.count else {
          return nil
        }
        return Array(bytes[startByte..<endByte])
      }

      func isBlankLine(_ line: Int, quoteDepth: Int) -> Bool {
        guard line >= 1 && line <= lineStarts.count else { return false }
        var pos = lineStarts[line - 1]
        let end = lineEnds[line - 1]
        var col = 0
        var partialTab = 0
        var q = 0
        while q < quoteDepth {
          var spaces = 0
          let savedPos = pos
          let savedCol = col
          let savedPartial = partialTab
          while spaces < 4 {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x09 {
              let tw = 4 - (col % 4)
              if spaces + tw > 3 { break }
              pos += 1
              col += tw
              spaces += tw
            } else {
              break
            }
          }
          if spaces <= 3 && pos < end && bytes[pos] == 0x3E {
            pos += 1
            col += 1
            if pos < end {
              if bytes[pos] == 0x20 {
                pos += 1
                col += 1
              } else if bytes[pos] == 0x09 {
                let tw = 4 - (col % 4)
                pos += 1
                col += 1
                partialTab = tw - 1
              }
            }
            q += 1
          } else {
            pos = savedPos
            col = savedCol
            partialTab = savedPartial
            break
          }
        }
        while pos < end {
          let b = bytes[pos]
          if b != 0x20 && b != 0x09 { return false }
          pos += 1
        }
        return true
      }

      private func isFencedCodeStartLine(_ line: Int, quoteDepth: Int) -> Bool {
        guard line >= 1 && line <= lineStarts.count else { return false }
        var pos = lineStarts[line - 1]
        let end = lineEnds[line - 1]
        var col = 0
        var partialTab = 0
        var q = 0
        while q < quoteDepth {
          var spaces = 0
          let savedPos = pos
          let savedCol = col
          let savedPartial = partialTab
          while spaces < 4 {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x09 {
              let tw = 4 - (col % 4)
              if spaces + tw > 3 { break }
              pos += 1
              col += tw
              spaces += tw
            } else {
              break
            }
          }
          if spaces <= 3 && pos < end && bytes[pos] == 0x3E {
            pos += 1
            col += 1
            if pos < end && bytes[pos] == 0x20 { pos += 1; col += 1 }
            q += 1
          } else {
            pos = savedPos
            col = savedCol
            partialTab = savedPartial
            break
          }
        }
        // Skip list markers/indentation on the opening line up to fence delimiter.
        while pos < end && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
        guard pos < end && (bytes[pos] == 0x60 || bytes[pos] == 0x7E) else { return false }
        let ch = bytes[pos]
        var run = 0
        while pos + run < end && bytes[pos + run] == ch { run += 1 }
        return run >= 3
      }

      private func lastContentLine(of block: any Markup, quoteDepth: Int) -> Int? {
        if let item = block as? ListItem {
          if let lastChild = Array(item.children).last {
            return lastContentLine(of: lastChild, quoteDepth: quoteDepth)
          }
          return item.range?.lowerBound.line
        }
        if let ul = block as? UnorderedList {
          if let lastItem = Array(ul.listItems).last {
            return lastContentLine(of: lastItem, quoteDepth: quoteDepth)
          }
          return ul.range?.lowerBound.line
        }
        if let ol = block as? OrderedList {
          if let lastItem = Array(ol.listItems).last {
            return lastContentLine(of: lastItem, quoteDepth: quoteDepth)
          }
          return ol.range?.lowerBound.line
        }
        if let bq = block as? BlockQuote {
          if let lastChild = Array(bq.children).last {
            return lastContentLine(of: lastChild, quoteDepth: quoteDepth + 1)
          }
          return bq.range?.lowerBound.line
        }
        if let cb = block as? CodeBlock, let range = cb.range {
          var endL = range.upperBound.line
          let startL = range.lowerBound.line
          if cb.language == nil && !isFencedCodeStartLine(startL, quoteDepth: quoteDepth) {
            while endL > startL && isBlankLine(endL, quoteDepth: quoteDepth) {
              endL -= 1
            }
          }
          return endL
        }
        return block.range?.upperBound.line
      }

      /// CommonMark §5.3 list tightness computed at the list-container level.
      func isTightList(_ list: any ListItemContainer) -> Bool {
        var qDepth = 0
        var ancestor = list.parent
        while let current = ancestor {
          if current is BlockQuote { qDepth += 1 }
          ancestor = current.parent
        }

        func hasBlankLine(after endLine: Int, before nextStartLine: Int) -> Bool {
          guard endLine + 1 < nextStartLine else { return false }
          for line in (endLine + 1)..<nextStartLine {
            if isBlankLine(line, quoteDepth: qDepth) { return true }
          }
          return false
        }

        let items = Array(list.listItems)
        if items.count > 1 {
          for idx in 0..<(items.count - 1) {
            if let endL = lastContentLine(of: items[idx], quoteDepth: qDepth),
              let nextL = items[idx + 1].range?.lowerBound.line,
              hasBlankLine(after: endL, before: nextL)
            {
              return false
            }
          }
        }
        for item in items {
          let blocks = Array(item.children)
          if blocks.count > 1 {
            for idx in 0..<(blocks.count - 1) {
              if let endL = lastContentLine(of: blocks[idx], quoteDepth: qDepth),
                let nextL = blocks[idx + 1].range?.lowerBound.line,
                hasBlankLine(after: endL, before: nextL)
              {
                return false
              }
            }
          }
        }
        return true
      }

      /// Identifies `{#custom-id}` against original source bytes BEFORE backslash
      /// unescaping, reused identically across HTML and plain-text output.
      func extractHeadingParts(
        _ heading: Heading
      ) -> (children: [any Markup], trailingText: String?, id: String?) {
        let children = Array(heading.children)
        guard let lastText = children.last as? Text else {
          return (children, nil, nil)
        }
        let rawToInspect: String?
        if let range = lastText.range, let rawBytes = slice(range) {
          let rawStr = String(decoding: rawBytes, as: UTF8.self)
          if MarkdownRenderer.unescapeMarkdownText(rawBytes) == lastText.string {
            rawToInspect = rawStr
          } else if let lineSlice = lineBytes(at: range.upperBound.line) {
            // Multiline blockquote/list indentation shifted cmark's block_offset;
            // inspect the raw line itself for unescaped `{#id}`.
            let lineStr = String(decoding: lineSlice, as: UTF8.self)
            let extractedLine = MarkdownRenderer.extractHeadingID(lineStr)
            if let id = extractedLine.id {
              let extractedUnescaped = MarkdownRenderer.extractHeadingID(lastText.string)
              if extractedUnescaped.id == id {
                var prefixChildren = Array(children.dropLast())
                if extractedUnescaped.text.isEmpty && prefixChildren.last is SoftBreak {
                  prefixChildren.removeLast()
                }
                return (
                  prefixChildren,
                  extractedUnescaped.text.isEmpty ? nil : extractedUnescaped.text,
                  id
                )
              }
            }
            return (children, nil, nil)
          } else {
            rawToInspect = nil
          }
        } else {
          rawToInspect = lastText.string
        }

        guard let rawSource = rawToInspect else {
          return (children, nil, nil)
        }
        let extracted = MarkdownRenderer.extractHeadingID(rawSource)
        guard let id = extracted.id else {
          return (children, nil, nil)
        }
        let unescapedTail = MarkdownRenderer.unescapeMarkdownText(Array(extracted.text.utf8))
        var prefixChildren = Array(children.dropLast())
        if unescapedTail.isEmpty && prefixChildren.last is SoftBreak {
          prefixChildren.removeLast()
        }
        return (prefixChildren, unescapedTail.isEmpty ? nil : unescapedTail, id)
      }

      /// Peels up to `quoteDepth` blockquote prefixes (`<= 3` spaces/tabs + `>` +
      /// optional 1 space/tab) and leading ASCII spaces/tabs on `line`, returning
      /// the byte offset where stripped inline content starts on that line.
      private func strippedContentStart(at line: Int, quoteDepth: Int) -> Int? {
        guard line >= 1 && line <= lineStarts.count else { return nil }
        var pos = lineStarts[line - 1]
        let end = lineEnds[line - 1]
        var col = 0
        var partialTab = 0
        var q = 0
        while q < quoteDepth {
          var spaces = 0
          let savedPos = pos
          let savedCol = col
          let savedPartial = partialTab
          while spaces < 4 {
            if partialTab > 0 {
              partialTab -= 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x20 {
              pos += 1
              col += 1
              spaces += 1
            } else if pos < end && bytes[pos] == 0x09 {
              let tw = 4 - (col % 4)
              if spaces + tw > 3 { break }
              pos += 1
              col += tw
              spaces += tw
            } else {
              break
            }
          }
          if spaces <= 3 && pos < end && bytes[pos] == 0x3E {
            pos += 1
            col += 1
            if pos < end {
              if bytes[pos] == 0x20 {
                pos += 1
                col += 1
              } else if bytes[pos] == 0x09 {
                let tw = 4 - (col % 4)
                pos += 1
                col += 1
                partialTab = tw - 1
              }
            }
            q += 1
          } else {
            pos = savedPos
            col = savedCol
            partialTab = savedPartial
            break
          }
        }
        while pos < end && (bytes[pos] == 0x20 || bytes[pos] == 0x09) {
          pos += 1
        }
        return pos
      }

      /// Returns whether `bytes[linkByte]` is `'['` immediately preceded by an
      /// unescaped literal `'@'` within `floorBound..<lineEnd`, or `nil` when
      /// `linkByte` does not point to `'['`.
      private func isUnescapedAtBeforeBracket(
        at linkByte: Int, floorBound: Int, lineEnd: Int
      ) -> Bool? {
        guard linkByte > floorBound && linkByte < lineEnd && bytes[linkByte] == 0x5B /* '[' */ else {
          return nil
        }
        guard bytes[linkByte - 1] == 0x40 /* '@' */ else {
          return false
        }
        var bs = 0
        var k = linkByte - 2
        while k >= floorBound && bytes[k] == 0x5C {
          bs += 1
          k -= 1
        }
        return bs % 2 == 0
      }

      /// Returns `true` iff `text` ends with a literal, unescaped `@` immediately
      /// preceding a bracketed `[label](dest)` / `[label][ref]` `Link`.
      func isUnescapedTrailingAt(_ text: Text, before link: Link) -> Bool {
        guard !link.isAutolink else { return false }
        guard text.string.utf8.last == 0x40 /* '@' */ else { return false }
        guard let textRange = text.range, let linkRange = link.range else {
          return true
        }
        guard textRange.upperBound == linkRange.lowerBound else { return false }
        let line = linkRange.lowerBound.line
        guard line >= 1 && line <= lineStarts.count else { return false }

        // Resolve the enclosing leaf block and blockquote depth so continuation
        // lines inside blockquotes/lists anchor to the exact column of `link`
        // despite cmark's fixed first-line `block_offset`.
        var leafBlock: (any Markup)? = link.parent
        while let current = leafBlock {
          if current is Paragraph || current is Heading || current is Table.Cell {
            break
          }
          leafBlock = current.parent
        }
        var qDepth = 0
        var ancestor = leafBlock?.parent
        while let current = ancestor {
          if current is BlockQuote { qDepth += 1 }
          ancestor = current.parent
        }

        let lineStart = lineStarts[line - 1]
        let lineEnd = lineEnds[line - 1]

        if let blockRange = leafBlock?.range, line > blockRange.lowerBound.line {
          if let contentStart = strippedContentStart(at: line, quoteDepth: qDepth) {
            let blockOffset = blockRange.lowerBound.column - 1
            let relOffset = (linkRange.lowerBound.column - 1) - blockOffset
            let linkByte = contentStart + relOffset
            if let result = isUnescapedAtBeforeBracket(
              at: linkByte, floorBound: contentStart, lineEnd: lineEnd)
            {
              return result
            }
          }
        } else {
          let linkByte = lineStart + (linkRange.lowerBound.column - 1)
          let matchesRawText = slice(textRange).map {
            MarkdownRenderer.unescapeMarkdownText($0) == text.string
          } ?? false
          if matchesRawText || leafBlock?.range?.upperBound.line == line {
            if let result = isUnescapedAtBeforeBracket(
              at: linkByte, floorBound: lineStart, lineEnd: lineEnd)
            {
              return result
            }
          }
        }

        // If a paragraph started with link reference definitions (which cmark
        // strips without advancing `start_line`), check the exact relative column
        // on subsequent lines within the enclosing block only.
        if let blockRange = leafBlock?.range, blockRange.upperBound.line > line {
          let blockOffset = blockRange.lowerBound.column - 1
          let relOffset = (linkRange.lowerBound.column - 1) - blockOffset
          if relOffset > 0 {
            for candLine in (line + 1)...min(blockRange.upperBound.line, lineStarts.count) {
              if let contentStart = strippedContentStart(at: candLine, quoteDepth: qDepth) {
                let candLinkByte = contentStart + relOffset
                if let result = isUnescapedAtBeforeBracket(
                  at: candLinkByte, floorBound: contentStart, lineEnd: lineEnds[candLine - 1])
                {
                  return result
                }
              }
            }
          }
        }

        return false
      }
    }

    /// The text a document's syntax holds, in order, a space between blocks,
    /// collapsing whitespace incrementally and stopping early at `maxCharacters`.
    private struct PlainTextReader: MarkupWalker {
      let sourceIndex: ServerSourceIndex
      private var acc: CollapsedPlainTextAccumulator

      var reachedLimit: Bool { acc.reachedLimit }
      var result: String { acc.result }

      init(maxCharacters: Int? = nil, sourceIndex: ServerSourceIndex) {
        self.sourceIndex = sourceIndex
        self.acc = CollapsedPlainTextAccumulator(maxCharacters: maxCharacters)
      }

      private mutating func visitInlineChildren(_ children: [any Markup]) {
        var idx = 0
        while idx < children.count && !acc.reachedLimit {
          if let text = children[idx] as? Text,
            idx + 1 < children.count,
            let link = children[idx + 1] as? Link,
            sourceIndex.isUnescapedTrailingAt(text, before: link)
          {
            let prefix = String(decoding: text.string.utf8.dropLast(), as: UTF8.self)
            if !prefix.isEmpty {
              acc.appendCollapsed(prefix)
            }
            visit(link)
            idx += 2
            continue
          }
          visit(children[idx])
          idx += 1
        }
      }

      mutating func defaultVisit(_ markup: any Markup) {
        guard !acc.reachedLimit else { return }
        if markup is BlockMarkup { acc.markBreak() }
        for child in markup.children {
          if acc.reachedLimit { break }
          visit(child)
        }
      }
      mutating func visitHeading(_ heading: Heading) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
        let parts = sourceIndex.extractHeadingParts(heading)
        visitInlineChildren(parts.children)
        if let tail = parts.trailingText {
          acc.appendCollapsed(tail)
        }
      }
      mutating func visitParagraph(_ paragraph: Paragraph) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
        visitInlineChildren(Array(paragraph.children))
      }
      mutating func visitEmphasis(_ emphasis: Emphasis) {
        guard !acc.reachedLimit else { return }
        visitInlineChildren(Array(emphasis.children))
      }
      mutating func visitStrong(_ strong: Strong) {
        guard !acc.reachedLimit else { return }
        visitInlineChildren(Array(strong.children))
      }
      mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
        guard !acc.reachedLimit else { return }
        visitInlineChildren(Array(strikethrough.children))
      }
      mutating func visitTableCell(_ tableCell: Table.Cell) {
        guard !acc.reachedLimit else { return }
        guard tableCell.colspan > 0 && tableCell.rowspan > 0 else { return }
        acc.markBreak()
        visitInlineChildren(Array(tableCell.children))
      }
      mutating func visitListItem(_ listItem: ListItem) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
        if let checkbox = listItem.checkbox {
          switch checkbox {
          case .checked:
            acc.appendCollapsed("[x] ")
          case .unchecked:
            acc.appendCollapsed("[ ] ")
          }
        }
        for child in listItem.children {
          if acc.reachedLimit { break }
          visit(child)
        }
      }
      mutating func visitText(_ text: Text) {
        guard !acc.reachedLimit else { return }
        acc.appendCollapsed(text.string)
      }
      mutating func visitInlineCode(_ code: InlineCode) {
        guard !acc.reachedLimit else { return }
        acc.appendCollapsed(code.code)
      }
      mutating func visitCodeBlock(_ code: CodeBlock) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
        acc.appendCollapsed(code.code)
        acc.markBreak()
      }
      mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
      }
      mutating func visitLineBreak(_ lineBreak: LineBreak) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
      }
      mutating func visitInlineHTML(_ html: InlineHTML) {
        guard !acc.reachedLimit else { return }
        acc.appendCollapsed(html.rawHTML)
      }
      mutating func visitHTMLBlock(_ html: HTMLBlock) {
        guard !acc.reachedLimit else { return }
        acc.markBreak()
        acc.appendCollapsed(html.rawHTML)
        acc.markBreak()
      }
      mutating func visitImage(_ image: Image) {
        guard !acc.reachedLimit else { return }
        acc.appendCollapsed(image.plainText)
      }
    }
  #endif
}

extension MarkdownRenderer {
  private static let maxClientDepth = 16
  private static let maxClientBracketDepth = 64
  static let maxClientTableCells = 50_000
  static let maxClientTableBytes = 2 * 1024 * 1024

  private enum ClientListKind {
    case unordered(marker: UInt8)
    case ordered(delimiter: UInt8, start: Int)

    func matches(_ other: ClientListKind) -> Bool {
      switch (self, other) {
      case (.unordered(let a), .unordered(let b)):
        return a == b
      case (.ordered(let a, _), .ordered(let b, _)):
        return a == b
      default:
        return false
      }
    }
  }

  private enum ClientCheckbox {
    case none
    case unchecked
    case checked
  }

  private struct ClientTableCellData {
    var text: String
    var rawEmpty: Bool
    var colspan: Int
    var rowspan: Int
  }

  private enum ClientTableAlignment {
    case none
    case left
    case center
    case right
  }

  private enum ClientAlertKind {
    case tip
    case note
    case important
    case warning
    case caution

    var className: String {
      switch self {
      case .tip: return "markdown-alert-tip"
      case .note: return "markdown-alert-note"
      case .important: return "markdown-alert-important"
      case .warning: return "markdown-alert-warning"
      case .caution: return "markdown-alert-caution"
      }
    }

    var icon: String {
      switch self {
      case .tip: return "\u{1F4A1}"
      case .note: return "\u{2139}\u{FE0F}"
      case .important: return "\u{1F4E2}"
      case .warning: return "\u{26A0}\u{FE0F}"
      case .caution: return "\u{1F6D1}"
      }
    }
  }

  private enum ClientBlockKind {
    case document
    case blockquote
    case list(kind: ClientListKind, tight: Bool)
    case listItem(contentIndent: Int, checkbox: ClientCheckbox, startsBlank: Bool)
    case paragraph
    case heading(level: Int, isSetext: Bool)
    case fencedCode(fenceByte: UInt8, fenceLength: Int, fenceIndent: Int, info: String)
    case indentedCode
    case htmlBlock(kind: HTMLBlockKind)
    case thematicBreak
    case table(
      alignments: [ClientTableAlignment],
      headerCells: [ClientTableCellData],
      bodyRows: [[ClientTableCellData]],
      usedCells: Int,
      bufferedBytes: Int
    )
  }

  private struct ClientBlock {
    var kind: ClientBlockKind
    var parent: Int
    var children: [Int]
    var lines: [String]
    var open: Bool
    var endsWithBlank: Bool
  }

  private struct ClientLineCursor {
    let bytes: [UInt8]
    var pos: Int = 0
    var col: Int = 0
    var partialTab: Int = 0

    func peekIndent() -> (indent: Int, nextPos: Int, nextCol: Int, nextPartial: Int) {
      var p = pos
      var c = col
      var pt = partialTab
      var ind = 0
      while true {
        if pt > 0 {
          ind += pt
          c += pt
          pt = 0
        } else if p < bytes.count && bytes[p] == 0x20 {
          p += 1
          c += 1
          ind += 1
        } else if p < bytes.count && bytes[p] == 0x09 {
          let tw = 4 - (c % 4)
          p += 1
          c += tw
          ind += tw
        } else {
          break
        }
      }
      return (ind, p, c, pt)
    }

    mutating func consumeColumns(_ cols: Int) -> Bool {
      let savedPos = pos
      let savedCol = col
      let savedPartial = partialTab
      var consumed = 0
      while consumed < cols {
        if partialTab > 0 {
          partialTab -= 1
          col += 1
          consumed += 1
        } else if pos < bytes.count && bytes[pos] == 0x20 {
          pos += 1
          col += 1
          consumed += 1
        } else if pos < bytes.count && bytes[pos] == 0x09 {
          let tw = 4 - (col % 4)
          pos += 1
          col += 1
          consumed += 1
          partialTab = tw - 1
        } else {
          pos = savedPos
          col = savedCol
          partialTab = savedPartial
          return false
        }
      }
      return true
    }

    mutating func consumeUpToColumns(_ maxCols: Int) {
      var consumed = 0
      while consumed < maxCols {
        if partialTab > 0 {
          partialTab -= 1
          col += 1
          consumed += 1
        } else if pos < bytes.count && bytes[pos] == 0x20 {
          pos += 1
          col += 1
          consumed += 1
        } else if pos < bytes.count && bytes[pos] == 0x09 {
          let tw = 4 - (col % 4)
          pos += 1
          col += 1
          consumed += 1
          partialTab = tw - 1
        } else {
          break
        }
      }
    }

    func remainingString() -> String {
      if partialTab == 0 {
        if pos >= bytes.count { return "" }
        return String(decoding: bytes[pos..<bytes.count], as: UTF8.self)
      }
      var out: [UInt8] = []
      let tailCount = pos < bytes.count ? (bytes.count - pos) : 0
      out.reserveCapacity(partialTab + tailCount)
      var k = 0
      while k < partialTab {
        out.append(0x20)
        k += 1
      }
      if pos < bytes.count {
        out.append(contentsOf: bytes[pos..<bytes.count])
      }
      return String(decoding: out, as: UTF8.self)
    }

    func isRestBlank() -> Bool {
      var p = pos
      while p < bytes.count {
        if bytes[p] != 0x20 && bytes[p] != 0x09 { return false }
        p += 1
      }
      return true
    }
  }

  /// CommonMark 0.31.2 client renderer for Embedded Swift / WASM (no swift-markdown,
  /// no Foundation). Streaming-safe: an unclosed `` ``` `` or `~~~` fence renders
  /// as an open code block.
  static func renderClient(
    _ markdown: String,
    imagePolicy: ImagePolicy = .sameOriginOnly,
    depth: Int = 0
  ) -> String {
    if stringIsEmpty(markdown) { return "" }
    let normalized = normalizeLineEndings(markdown)
    let lines = stringSplit(normalized, separator: "\n")

    var remainingTableCells = maxClientTableCells
    var remainingTableParseBytes = maxClientTableBytes
    var remainingTableBytes = maxClientTableBytes

    var nodes: [ClientBlock] = [
      ClientBlock(
        kind: .document,
        parent: -1,
        children: [],
        lines: [],
        open: true,
        endsWithBlank: false
      )
    ]
    var openChain: [Int] = [0]

    func currentContainerDepth() -> Int {
      var d = depth
      var k = 1
      while k < openChain.count {
        switch nodes[openChain[k]].kind {
        case .blockquote, .listItem:
          d += 1
        default:
          break
        }
        k += 1
      }
      return d
    }

    func finalizeBlock(_ idx: Int) {
      nodes[idx].open = false
      switch nodes[idx].kind {
      case .list(let kind, _):
        var tight = true
        let items = nodes[idx].children
        var itemPos = 0
        while itemPos < items.count {
          let itemIdx = items[itemPos]
          let isLastItem = (itemPos == items.count - 1)
          if !isLastItem && nodes[itemIdx].endsWithBlank {
            tight = false
            break
          }
          let subblocks = nodes[itemIdx].children
          var subPos = 0
          while subPos < subblocks.count {
            let subIdx = subblocks[subPos]
            let isLastSub = (subPos == subblocks.count - 1)
            if (!isLastItem || !isLastSub) && nodes[subIdx].endsWithBlank {
              tight = false
              break
            }
            subPos += 1
          }
          if !tight { break }
          itemPos += 1
        }
        nodes[idx].kind = .list(kind: kind, tight: tight)
      case .indentedCode:
        var strippedTrailingBlank = false
        while let last = nodes[idx].lines.last, isBlankLineString(last) {
          nodes[idx].lines.removeLast()
          strippedTrailingBlank = true
        }
        if strippedTrailingBlank {
          nodes[idx].endsWithBlank = true
          let parentIdx = nodes[idx].parent
          if parentIdx >= 0 {
            nodes[parentIdx].endsWithBlank = true
          }
        }
      case .table(_, _, _, let usedCells, let bufferedBytes):
        remainingTableCells = remainingTableCells > usedCells ? (remainingTableCells - usedCells) : 0
        remainingTableParseBytes =
          remainingTableParseBytes > bufferedBytes ? (remainingTableParseBytes - bufferedBytes) : 0
      default:
        break
      }
    }

    func closeAfter(_ keepChainPos: Int) {
      while openChain.count - 1 > keepChainPos {
        let idx = openChain.removeLast()
        finalizeBlock(idx)
      }
    }

    func clearEndsWithBlankOnOpenChain() {
      var k = 0
      while k < openChain.count {
        nodes[openChain[k]].endsWithBlank = false
        k += 1
      }
    }

    func appendChild(kind: ClientBlockKind, lines: [String] = [], keepOpen: Bool) -> Int {
      let parentIdx = openChain[openChain.count - 1]
      clearEndsWithBlankOnOpenChain()
      let newIdx = nodes.count
      nodes.append(
        ClientBlock(
          kind: kind,
          parent: parentIdx,
          children: [],
          lines: lines,
          open: keepOpen,
          endsWithBlank: false
        )
      )
      nodes[parentIdx].children.append(newIdx)
      if keepOpen {
        openChain.append(newIdx)
      }
      return newIdx
    }

    func closeOpenListsAtTip() {
      while openChain.count > 1 {
        let tip = openChain[openChain.count - 1]
        if case .list = nodes[tip].kind {
          let idx = openChain.removeLast()
          finalizeBlock(idx)
        } else {
          break
        }
      }
    }

    func isParagraph(_ idx: Int) -> Bool {
      if case .paragraph = nodes[idx].kind { return true }
      return false
    }

    func isTable(_ idx: Int) -> Bool {
      if case .table = nodes[idx].kind { return true }
      return false
    }

    var lineIdx = 0
    while lineIdx < lines.count {
      let line = lines[lineIdx]
      lineIdx += 1
      var cursor = ClientLineCursor(bytes: Array(line.utf8))

      // Phase 1: match currently-open block containers along `openChain`.
      var matchedPos = 0
      var lineConsumed = false
      var chainPos = 1
      while chainPos < openChain.count {
        let nodeIdx = openChain[chainPos]
        switch nodes[nodeIdx].kind {
        case .document, .heading, .thematicBreak:
          break
        case .blockquote:
          let peek = cursor.peekIndent()
          if peek.indent <= 3 && peek.nextPos < cursor.bytes.count && cursor.bytes[peek.nextPos] == 0x3E {
            cursor.pos = peek.nextPos + 1
            cursor.col = peek.nextCol + 1
            cursor.partialTab = 0
            if cursor.pos < cursor.bytes.count
              && (cursor.bytes[cursor.pos] == 0x20 || cursor.bytes[cursor.pos] == 0x09)
            {
              _ = cursor.consumeColumns(1)
            }
            matchedPos = chainPos
            chainPos += 1
            continue
          }
        case .list:
          matchedPos = chainPos
          chainPos += 1
          continue
        case .listItem(let contentIndent, _, let startsBlank):
          if cursor.isRestBlank() {
            if nodes[nodeIdx].children.isEmpty && startsBlank {
              break
            }
            cursor.pos = cursor.bytes.count
            cursor.partialTab = 0
            matchedPos = chainPos
            chainPos += 1
            continue
          } else if cursor.consumeColumns(contentIndent) {
            matchedPos = chainPos
            chainPos += 1
            continue
          }
        case .fencedCode(let fenceByte, let fenceLength, let fenceIndent, _):
          let peek = cursor.peekIndent()
          if peek.indent <= 3
            && isClosingFenceBytes(cursor.bytes, from: peek.nextPos, byte: fenceByte, minLength: fenceLength)
          {
            closeAfter(chainPos - 1)
          } else {
            cursor.consumeUpToColumns(fenceIndent)
            nodes[nodeIdx].lines.append(cursor.remainingString())
          }
          lineConsumed = true
        case .indentedCode:
          if cursor.isRestBlank() {
            cursor.consumeUpToColumns(4)
            nodes[nodeIdx].lines.append(cursor.remainingString())
            lineConsumed = true
          } else if cursor.consumeColumns(4) {
            nodes[nodeIdx].lines.append(cursor.remainingString())
            lineConsumed = true
          }
        case .htmlBlock(let htmlKind):
          switch htmlKind {
          case .type6, .type7:
            if !cursor.isRestBlank() {
              nodes[nodeIdx].lines.append(cursor.remainingString())
              nodes[nodeIdx].endsWithBlank = false
              lineConsumed = true
            }
          case .type1, .type2, .type3, .type4, .type5:
            let isBlankLine = cursor.isRestBlank()
            nodes[nodeIdx].lines.append(cursor.remainingString())
            nodes[nodeIdx].endsWithBlank = isBlankLine
            let peek = cursor.peekIndent()
            if !isBlankLine
              && htmlBlockClosesOnLine(
                htmlKind, in: cursor.bytes, from: peek.nextPos, to: cursor.bytes.count)
            {
              closeAfter(chainPos - 1)
            }
            lineConsumed = true
          }
        case .table, .paragraph:
          break
        }
        break
      }
      if lineConsumed { continue }

      let tipIdx = openChain[openChain.count - 1]
      let tipIsPara = isParagraph(tipIdx)
      let tipIsTbl = isTable(tipIdx)
      let allContainersMatched =
        (matchedPos == openChain.count - 1)
        || (matchedPos == openChain.count - 2 && (tipIsPara || tipIsTbl))

      // Blank line closes open leaf blocks and marks `endsWithBlank` for CommonMark §5.3 tightness.
      if cursor.isRestBlank() {
        closeAfter(matchedPos)
        let deepest = openChain[openChain.count - 1]
        if let lastChild = nodes[deepest].children.last {
          nodes[lastChild].endsWithBlank = true
        }
        var k = 1
        while k < openChain.count {
          nodes[openChain[k]].endsWithBlank = true
          k += 1
        }
        continue
      }

      // Active table body-row continuation check.
      if allContainersMatched && tipIsTbl {
        let peek = cursor.peekIndent()
        let remaining = cursor.remainingString()
        var isInterrupt = false
        if peek.indent < 4 && peek.nextPos < cursor.bytes.count {
          let leadByte = cursor.bytes[peek.nextPos]
          if leadByte == 0x3E || isThematicBreakBytes(cursor.bytes, from: peek.nextPos) {
            isInterrupt = true
          } else if let _ = parseOpeningFenceBytes(cursor.bytes, indent: peek.indent, from: peek.nextPos) {
            isInterrupt = true
          } else if leadByte == 0x3C,
            let _ = detectHTMLBlockStart(
              in: cursor.bytes, from: peek.nextPos, to: cursor.bytes.count, inParagraph: false)
          {
            isInterrupt = true
          } else if let _ = parseATXHeadingBytes(cursor.bytes, from: peek.nextPos) {
            isInterrupt = true
          } else if let _ = parseClientListMarker(cursor: cursor, peek: peek, interruptingParagraph: true) {
            isInterrupt = true
          }
        }
        if !isInterrupt,
          let rowCells = splitClientTableRowWithRaw(remaining, requirePipe: false),
          case .table(let alignments, let headerCells, var bodyRows, let usedCells, let bufferedBytes) =
            nodes[tipIdx].kind
        {
          let colCount = alignments.count
          var normalizedRow: [ClientTableCellData] = []
          normalizedRow.reserveCapacity(colCount)
          var c = 0
          while c < colCount {
            if c < rowCells.count {
              normalizedRow.append(rowCells[c])
            } else {
              normalizedRow.append(ClientTableCellData(text: "", rawEmpty: false, colspan: 1, rowspan: 1))
            }
            c += 1
          }
          let nextCells = usedCells + colCount
          let rowByteEst = remaining.utf8.count + colCount * 16
          let nextBytes = bufferedBytes + rowByteEst
          if nextCells > remainingTableCells {
            remainingTableCells = 0
            nodes[tipIdx].kind = .paragraph
            nodes[tipIdx].lines.append(stripLeadingSpacesAndTabs(remaining))
            clearEndsWithBlankOnOpenChain()
            continue
          }
          if nextBytes > remainingTableParseBytes {
            remainingTableParseBytes = 0
            nodes[tipIdx].kind = .paragraph
            nodes[tipIdx].lines.append(stripLeadingSpacesAndTabs(remaining))
            clearEndsWithBlankOnOpenChain()
            continue
          }
          bodyRows.append(normalizedRow)
          nodes[tipIdx].kind = .table(
            alignments: alignments,
            headerCells: headerCells,
            bodyRows: bodyRows,
            usedCells: nextCells,
            bufferedBytes: nextBytes
          )
          nodes[tipIdx].lines.append(remaining)
          clearEndsWithBlankOnOpenChain()
          continue
        } else {
          closeAfter(matchedPos)
        }
      }

      // Setext heading underline (CommonMark §4.3: resolves before thematic breaks,
      // never on lazy continuation lines, never when indented >= 4 columns).
      if allContainersMatched && tipIsPara {
        let peek = cursor.peekIndent()
        if peek.indent < 4, let setextLevel = parseSetextUnderlineBytes(cursor.bytes, from: peek.nextPos) {
          nodes[tipIdx].kind = .heading(level: setextLevel, isSetext: true)
          closeAfter(matchedPos)
          continue
        }
      }

      // GFM table header + separator upgrade (when single-line open paragraph is followed by delimiter row).
      if allContainersMatched && tipIsPara && nodes[tipIdx].lines.count == 1
        && remainingTableCells > 0 && remainingTableParseBytes > 0
      {
        let peek = cursor.peekIndent()
        if peek.indent < 4 {
          let headerLine = nodes[tipIdx].lines[0]
          let sepLine = cursor.remainingString()
          if stringContains(headerLine, "|") && stringContains(sepLine, "|"),
            let headerCells = splitClientTableRowWithRaw(headerLine),
            let alignments = parseClientTableAlignments(sepLine),
            headerCells.count == alignments.count,
            !headerCells.isEmpty
          {
            let colCount = headerCells.count
            let headerBytes = headerLine.utf8.count + colCount * 16 + 64
            if colCount > remainingTableCells {
              remainingTableCells = 0
            } else if headerBytes > remainingTableParseBytes {
              remainingTableParseBytes = 0
            } else {
              nodes[tipIdx].kind = .table(
                alignments: alignments,
                headerCells: headerCells,
                bodyRows: [],
                usedCells: colCount,
                bufferedBytes: headerBytes
              )
              nodes[tipIdx].lines.append(sepLine)
              clearEndsWithBlankOnOpenChain()
              continue
            }
          }
        }
      }

      // Phase 2: peel new block containers and leaf openers.
      var closedUnmatched = false
      var currentTipIsPara = tipIsPara
      var handledLine = false

      func ensureUnmatchedClosed() {
        if !closedUnmatched {
          closeAfter(matchedPos)
          closedUnmatched = true
          currentTipIsPara = false
        }
      }

      while !cursor.isRestBlank() {
        let peek = cursor.peekIndent()
        let indented = peek.indent >= 4
        if indented { break }

        let b = cursor.bytes[peek.nextPos]

        // 1. Blockquote (`>`)
        if b == 0x3E && currentContainerDepth() < maxClientDepth {
          ensureUnmatchedClosed()
          closeOpenListsAtTip()
          cursor.pos = peek.nextPos + 1
          cursor.col = peek.nextCol + 1
          cursor.partialTab = 0
          if cursor.pos < cursor.bytes.count
            && (cursor.bytes[cursor.pos] == 0x20 || cursor.bytes[cursor.pos] == 0x09)
          {
            _ = cursor.consumeColumns(1)
          }
          _ = appendChild(kind: .blockquote, keepOpen: true)
          continue
        }

        // 2. ATX heading (`#`..`######` + space/tab/EOL, optional closing `#`s)
        if b == 0x23, let atx = parseATXHeadingBytes(cursor.bytes, from: peek.nextPos) {
          ensureUnmatchedClosed()
          closeOpenListsAtTip()
          _ = appendChild(kind: .heading(level: atx.level, isSetext: false), lines: [atx.rawText], keepOpen: false)
          handledLine = true
          break
        }

        // 3. Fenced code block (```` ``` ```` or `~~~`)
        if (b == 0x60 || b == 0x7E),
          let fence = parseOpeningFenceBytes(cursor.bytes, indent: peek.indent, from: peek.nextPos)
        {
          ensureUnmatchedClosed()
          closeOpenListsAtTip()
          _ = appendChild(
            kind: .fencedCode(
              fenceByte: fence.byte,
              fenceLength: fence.length,
              fenceIndent: fence.indent,
              info: fence.language
            ),
            keepOpen: true
          )
          handledLine = true
          break
        }

        // 4. CommonMark §4.6 HTML block (types 1–6 interrupt paragraphs; type 7 does not).
        if b == 0x3C,
          let htmlKind = detectHTMLBlockStart(
            in: cursor.bytes,
            from: peek.nextPos,
            to: cursor.bytes.count,
            inParagraph: !closedUnmatched && allContainersMatched && tipIsPara
          )
        {
          ensureUnmatchedClosed()
          closeOpenListsAtTip()
          let closesOnOpeningLine = htmlBlockClosesOnLine(
            htmlKind, in: cursor.bytes, from: peek.nextPos, to: cursor.bytes.count)
          _ = appendChild(
            kind: .htmlBlock(kind: htmlKind),
            lines: [cursor.remainingString()],
            keepOpen: !closesOnOpeningLine
          )
          handledLine = true
          break
        }

        // 5. Thematic break (`---`, `***`, `___`) takes precedence over list items.
        if (b == 0x2D || b == 0x2A || b == 0x5F) && isThematicBreakBytes(cursor.bytes, from: peek.nextPos) {
          ensureUnmatchedClosed()
          closeOpenListsAtTip()
          _ = appendChild(kind: .thematicBreak, keepOpen: false)
          handledLine = true
          break
        }

        // 6. List item (`-`, `*`, `+`, or `1-9 digits + '.' / ')'`)
        if currentContainerDepth() < maxClientDepth,
          let listMarker = parseClientListMarker(
            cursor: cursor,
            peek: peek,
            interruptingParagraph: !closedUnmatched && allContainersMatched && tipIsPara
          )
        {
          ensureUnmatchedClosed()
          // Reuse open `.list` at tip iff marker family/delimiter matches; close mismatched lists.
          var reuseList = false
          while openChain.count > 1 {
            let curTip = openChain[openChain.count - 1]
            if case .list(let existingKind, _) = nodes[curTip].kind {
              if existingKind.matches(listMarker.kind) {
                reuseList = true
                break
              } else {
                let popped = openChain.removeLast()
                finalizeBlock(popped)
              }
            } else {
              break
            }
          }
          if !reuseList {
            _ = appendChild(kind: .list(kind: listMarker.kind, tight: true), keepOpen: true)
          }
          cursor = listMarker.afterCursor
          let startsBlank = cursor.isRestBlank()
          var checkbox: ClientCheckbox = .none
          if !startsBlank, let parsedCB = consumeTaskListCheckbox(&cursor) {
            checkbox = parsedCB
          }
          _ = appendChild(
            kind: .listItem(
              contentIndent: listMarker.contentIndent,
              checkbox: checkbox,
              startsBlank: startsBlank
            ),
            keepOpen: true
          )
          continue
        }

        break
      }

      if handledLine { continue }

      // Remaining content on this line after peeling any containers.
      if cursor.isRestBlank() {
        continue
      }

      let finalPeek = cursor.peekIndent()
      if finalPeek.indent >= 4 && !currentTipIsPara {
        // CommonMark §4.4 indented code block (cannot interrupt an open paragraph).
        ensureUnmatchedClosed()
        closeOpenListsAtTip()
        _ = cursor.consumeColumns(4)
        _ = appendChild(kind: .indentedCode, lines: [cursor.remainingString()], keepOpen: true)
        continue
      }

      if currentTipIsPara {
        // Paragraph continuation (including eligible lazy blockquote/list continuations).
        nodes[tipIdx].lines.append(stripLeadingSpacesAndTabs(cursor.remainingString()))
        clearEndsWithBlankOnOpenChain()
        continue
      }

      ensureUnmatchedClosed()
      closeOpenListsAtTip()
      _ = appendChild(
        kind: .paragraph,
        lines: [stripLeadingSpacesAndTabs(cursor.remainingString())],
        keepOpen: true
      )
    }

    // Finalize all remaining open blocks (including streaming unclosed fences and list tightness).
    closeAfter(0)
    finalizeBlock(0)

    // Phase 3: render block tree to HTML (100% WASI-safe).
    var chunks: [String] = []

    func emitCheckboxHTML(_ checkbox: ClientCheckbox, trailingSpace: Bool) {
      switch checkbox {
      case .none:
        return
      case .checked:
        chunks.append("<input type=\"checkbox\" disabled checked>")
      case .unchecked:
        chunks.append("<input type=\"checkbox\" disabled>")
      }
      if trailingSpace {
        chunks.append(" ")
      }
    }

    func renderNode(_ idx: Int, inTightList: Bool, pendingCheckbox: ClientCheckbox) {
      let node = nodes[idx]
      switch node.kind {
      case .document:
        for childIdx in node.children {
          renderNode(childIdx, inTightList: false, pendingCheckbox: .none)
        }
      case .blockquote:
        if let firstChildIdx = node.children.first,
          isParagraph(firstChildIdx),
          let firstLine = nodes[firstChildIdx].lines.first
        {
          let firstLineBytes = Array(firstLine.utf8)
          let paraLines = nodes[firstChildIdx].lines
          if let alert = matchClientGFMAlert(
            in: firstLineBytes, hasFollowingLines: paraLines.count > 1)
          {
            chunks.append("<blockquote class=\"markdown-alert ")
            chunks.append(alert.kind.className)
            chunks.append("\">\n<span class=\"markdown-alert-icon\">")
            chunks.append(alert.kind.icon)
            chunks.append("</span>\n")

            var remainderStart = alert.markerLength
            while remainderStart < firstLineBytes.count
              && (firstLineBytes[remainderStart] == 0x20 || firstLineBytes[remainderStart] == 0x09)
            {
              remainderStart += 1
            }
            if remainderStart == firstLineBytes.count - 1
              && firstLineBytes[remainderStart] == 0x5C
              && paraLines.count > 1
            {
              remainderStart = firstLineBytes.count
            }

            var alertParaLines: [String] = []
            if remainderStart < firstLineBytes.count {
              alertParaLines.append(
                String(decoding: firstLineBytes[remainderStart..<firstLineBytes.count], as: UTF8.self)
              )
            }
            if paraLines.count > 1 {
              var lp = 1
              while lp < paraLines.count {
                alertParaLines.append(paraLines[lp])
                lp += 1
              }
            }
            if !alertParaLines.isEmpty {
              let joined = joinParagraphLines(alertParaLines)
              chunks.append(
                renderClientInlines(
                  joined,
                  imagePolicy: imagePolicy,
                  allowStandaloneFigure: false,
                  checkboxPrefix: .none,
                  wrapInParagraph: true
                )
              )
            }

            var childPos = 1
            while childPos < node.children.count {
              renderNode(node.children[childPos], inTightList: false, pendingCheckbox: .none)
              childPos += 1
            }
            chunks.append("</blockquote>\n")
            return
          }
        }
        chunks.append("<blockquote>\n")
        for childIdx in node.children {
          renderNode(childIdx, inTightList: false, pendingCheckbox: .none)
        }
        chunks.append("</blockquote>\n")
      case .list(let kind, let tight):
        switch kind {
        case .unordered:
          chunks.append("<ul>\n")
        case .ordered(_, let start):
          if start != 1 {
            chunks.append("<ol start=\"")
            chunks.append(intToString(start))
            chunks.append("\">\n")
          } else {
            chunks.append("<ol>\n")
          }
        }
        for itemIdx in node.children {
          renderNode(itemIdx, inTightList: tight, pendingCheckbox: .none)
        }
        switch kind {
        case .unordered:
          chunks.append("</ul>\n")
        case .ordered:
          chunks.append("</ol>\n")
        }
      case .listItem(_, let checkbox, _):
        chunks.append("<li>")
        var cbForFirstPara: ClientCheckbox = .none
        if case .none = checkbox {
          // no checkbox
        } else if let firstChild = node.children.first, isParagraph(firstChild) {
          cbForFirstPara = checkbox
        } else {
          emitCheckboxHTML(checkbox, trailingSpace: !node.children.isEmpty)
        }
        var childPos = 0
        while childPos < node.children.count {
          let childIdx = node.children[childPos]
          let cb = childPos == 0 ? cbForFirstPara : .none
          let hasNextSibling = (childPos + 1 < node.children.count)
          if isParagraph(childIdx) && inTightList {
            let joined = joinParagraphLines(nodes[childIdx].lines)
            let rendered = renderClientInlines(
              joined,
              imagePolicy: imagePolicy,
              allowStandaloneFigure: true,
              checkboxPrefix: cb,
              wrapInParagraph: false
            )
            chunks.append(rendered)
            if hasNextSibling {
              let renderedBytes = Array(rendered.utf8)
              if renderedBytes.isEmpty || renderedBytes[renderedBytes.count - 1] != 0x0A {
                chunks.append("\n")
              }
            }
          } else {
            renderNode(childIdx, inTightList: false, pendingCheckbox: cb)
          }
          childPos += 1
        }
        chunks.append("</li>\n")
      case .paragraph:
        let joined = joinParagraphLines(node.lines)
        chunks.append(
          renderClientInlines(
            joined,
            imagePolicy: imagePolicy,
            allowStandaloneFigure: true,
            checkboxPrefix: pendingCheckbox,
            wrapInParagraph: true
          )
        )
      case .heading(let rawLevel, let isSetext):
        let level = min(rawLevel + 1, 6)
        let lvlStr = intToString(level)
        let rawContent = isSetext ? joinParagraphLines(node.lines) : (node.lines.first ?? "")
        let extracted = extractHeadingID(rawContent)
        chunks.append("<h")
        chunks.append(lvlStr)
        if let id = extracted.id {
          chunks.append(" id=\"")
          chunks.append(escapeClientAttr(id))
          chunks.append("\"")
        }
        chunks.append(">")
        chunks.append(
          renderClientInlines(
            extracted.text,
            imagePolicy: imagePolicy,
            allowStandaloneFigure: false
          )
        )
        chunks.append("</h")
        chunks.append(lvlStr)
        chunks.append(">\n")
      case .fencedCode(_, _, _, let info):
        let code = stringJoin(node.lines, separator: "\n")
        let lang = stringIsEmpty(info) ? "plaintext" : info
        if stringEquals(lang, "mermaid") {
          chunks.append("<pre class=\"mermaid\">")
          chunks.append(escapeClientHTML(code))
          chunks.append("</pre>\n")
        } else {
          chunks.append("<pre><code class=\"language-")
          chunks.append(escapeClientAttr(lang))
          chunks.append("\">")
          chunks.append(escapeClientHTML(code))
          chunks.append("</code></pre>\n")
        }
      case .indentedCode:
        var startLine = 0
        var endLine = node.lines.count
        while startLine < endLine && isBlankLineString(node.lines[startLine]) { startLine += 1 }
        while endLine > startLine && isBlankLineString(node.lines[endLine - 1]) { endLine -= 1 }
        let sliceLines = startLine < endLine ? Array(node.lines[startLine..<endLine]) : []
        let code = stringJoin(sliceLines, separator: "\n")
        chunks.append("<pre><code class=\"language-plaintext\">")
        chunks.append(escapeClientHTML(code))
        chunks.append("</code></pre>\n")
      case .htmlBlock:
        let raw = stringJoin(node.lines, separator: "\n")
        let trimmed = stringTrim(raw)
        chunks.append("<p>")
        chunks.append(escapeClientHTML(trimmed))
        chunks.append("</p>\n")
      case .thematicBreak:
        chunks.append("<hr>\n")
      case .table(let alignments, let rawHeaderCells, let rawBodyRows, _, _):
        if let tableHTML = renderClientTableHTML(
          alignments: alignments,
          headerCells: rawHeaderCells,
          bodyRows: rawBodyRows,
          imagePolicy: imagePolicy,
          remainingTableBytes: &remainingTableBytes
        ) {
          chunks.append(tableHTML)
        } else {
          // Byte budget exceeded during HTML emission: fall back cleanly to paragraph text.
          let joined = joinParagraphLines(node.lines)
          chunks.append(
            renderClientInlines(
              joined,
              imagePolicy: imagePolicy,
              allowStandaloneFigure: false,
              wrapInParagraph: true
            )
          )
        }
      }
    }

    renderNode(0, inTightList: false, pendingCheckbox: .none)
    return stringTrim(stringJoin(chunks, separator: ""))
  }

  private static func matchesExactASCIIPrefix(
    in bytes: [UInt8],
    expected: StaticString
  ) -> Int? {
    return expected.withUTF8Buffer { (buf) -> Int? in
      let len = buf.count
      guard bytes.count >= len else { return nil }
      var k = 0
      while k < len {
        if bytes[k] != buf[k] { return nil }
        k += 1
      }
      return len
    }
  }

  /// Detects a GFM alert marker (`[!TIP]`, `[!NOTE]`, `[!IMPORTANT]`, `[!WARNING]`,
  /// `[!CAUTION]`) at the start of a blockquote's first paragraph line using raw
  /// UTF-8 byte comparison (rejecting escaped/entity markers and requiring EOL or
  /// ASCII horizontal whitespace immediately after `]`).
  private static func matchClientGFMAlert(
    in lineBytes: [UInt8],
    hasFollowingLines: Bool
  ) -> (kind: ClientAlertKind, markerLength: Int)? {
    guard lineBytes.count >= 6, lineBytes[0] == 0x5B /* '[' */, lineBytes[1] == 0x21 /* '!' */ else {
      return nil
    }
    let matchedKind: ClientAlertKind
    let mLen: Int
    if let len = matchesExactASCIIPrefix(in: lineBytes, expected: "[!TIP]") {
      matchedKind = .tip
      mLen = len
    } else if let len = matchesExactASCIIPrefix(in: lineBytes, expected: "[!NOTE]") {
      matchedKind = .note
      mLen = len
    } else if let len = matchesExactASCIIPrefix(in: lineBytes, expected: "[!IMPORTANT]") {
      matchedKind = .important
      mLen = len
    } else if let len = matchesExactASCIIPrefix(in: lineBytes, expected: "[!WARNING]") {
      matchedKind = .warning
      mLen = len
    } else if let len = matchesExactASCIIPrefix(in: lineBytes, expected: "[!CAUTION]") {
      matchedKind = .caution
      mLen = len
    } else {
      return nil
    }

    let validBoundary: Bool
    if mLen == lineBytes.count {
      validBoundary = true
    } else {
      let nextByte = lineBytes[mLen]
      if nextByte == 0x20 || nextByte == 0x09 {
        validBoundary = true
      } else if nextByte == 0x5C && mLen + 1 == lineBytes.count && hasFollowingLines {
        validBoundary = true
      } else {
        validBoundary = false
      }
    }
    guard validBoundary else { return nil }
    return (matchedKind, mLen)
  }

  private static func isBlankLineString(_ s: String) -> Bool {
    for b in s.utf8 {
      if b != 0x20 && b != 0x09 { return false }
    }
    return true
  }

  private static func stripLeadingSpacesAndTabs(_ s: String) -> String {
    let bytes = Array(s.utf8)
    var start = 0
    while start < bytes.count && (bytes[start] == 0x20 || bytes[start] == 0x09) {
      start += 1
    }
    if start == 0 { return s }
    return String(decoding: bytes[start..<bytes.count], as: UTF8.self)
  }

  private static func stripTrailingSpacesAndTabs(_ s: String) -> String {
    let bytes = Array(s.utf8)
    var end = bytes.count
    while end > 0 && (bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09) {
      end -= 1
    }
    if end == bytes.count { return s }
    return String(decoding: bytes[0..<end], as: UTF8.self)
  }

  private static func joinParagraphLines(_ lines: [String]) -> String {
    if lines.isEmpty { return "" }
    var adjusted = lines
    adjusted[adjusted.count - 1] = stripTrailingSpacesAndTabs(adjusted[adjusted.count - 1])
    return stringJoin(adjusted, separator: "\n")
  }

  private static func isThematicBreakBytes(_ bytes: [UInt8], from start: Int) -> Bool {
    guard start < bytes.count else { return false }
    let marker = bytes[start]
    guard marker == 45 /* '-' */ || marker == 42 /* '*' */ || marker == 95 /* '_' */ else {
      return false
    }
    var count = 0
    var idx = start
    while idx < bytes.count {
      let b = bytes[idx]
      if b == marker {
        count += 1
      } else if b != 32 && b != 9 {
        return false
      }
      idx += 1
    }
    return count >= 3
  }

  private static func parseSetextUnderlineBytes(_ bytes: [UInt8], from start: Int) -> Int? {
    guard start < bytes.count else { return nil }
    let ch = bytes[start]
    guard ch == 61 /* '=' */ || ch == 45 /* '-' */ else { return nil }
    var p = start
    while p < bytes.count && bytes[p] == ch { p += 1 }
    while p < bytes.count {
      if bytes[p] != 32 && bytes[p] != 9 { return nil }
      p += 1
    }
    return ch == 61 ? 1 : 2
  }

  private static func parseATXHeadingBytes(_ bytes: [UInt8], from start: Int) -> (level: Int, rawText: String)? {
    var level = 0
    while start + level < bytes.count && bytes[start + level] == 35 /* '#' */ && level < 6 {
      level += 1
    }
    guard level > 0 else { return nil }
    var pos = start + level
    if pos < bytes.count && bytes[pos] != 32 && bytes[pos] != 9 {
      return nil
    }
    while pos < bytes.count && (bytes[pos] == 32 || bytes[pos] == 9) { pos += 1 }
    var end = bytes.count
    while end > pos && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
    // CommonMark §4.2 optional closing `#` sequence preceded by space/tab or start of content.
    if end > pos && bytes[end - 1] == 35 /* '#' */ {
      var hashStart = end
      while hashStart > pos && bytes[hashStart - 1] == 35 { hashStart -= 1 }
      if hashStart == pos || bytes[hashStart - 1] == 32 || bytes[hashStart - 1] == 9 {
        end = hashStart
        while end > pos && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
      }
    }
    let rawText = pos < end ? String(decoding: bytes[pos..<end], as: UTF8.self) : ""
    return (level, rawText)
  }

  private static func parseOpeningFenceBytes(
    _ bytes: [UInt8],
    indent: Int,
    from start: Int
  ) -> (byte: UInt8, length: Int, indent: Int, language: String)? {
    guard start < bytes.count, bytes[start] == 96 || bytes[start] == 126 else { return nil }
    let marker = bytes[start]
    var run = 0
    while start + run < bytes.count && bytes[start + run] == marker { run += 1 }
    guard run >= 3 else { return nil }
    let infoStart = start + run
    if marker == 96 {
      var j = infoStart
      while j < bytes.count {
        if bytes[j] == 96 { return nil }
        j += 1
      }
    }
    let rawLang = stringTrim(String(decoding: bytes[infoStart..<bytes.count], as: UTF8.self))
    let lang = unescapeMarkdownText(Array(rawLang.utf8))
    return (marker, run, indent, lang)
  }

  private static func isClosingFenceBytes(
    _ bytes: [UInt8],
    from start: Int,
    byte: UInt8,
    minLength: Int
  ) -> Bool {
    var run = 0
    while start + run < bytes.count && bytes[start + run] == byte { run += 1 }
    guard run >= minLength else { return false }
    var j = start + run
    while j < bytes.count {
      if bytes[j] != 32 && bytes[j] != 9 { return false }
      j += 1
    }
    return true
  }

  private static func parseClientListMarker(
    cursor: ClientLineCursor,
    peek: (indent: Int, nextPos: Int, nextCol: Int, nextPartial: Int),
    interruptingParagraph: Bool
  ) -> (kind: ClientListKind, contentIndent: Int, afterCursor: ClientLineCursor)? {
    let bytes = cursor.bytes
    let p = peek.nextPos
    guard p < bytes.count else { return nil }
    let b = bytes[p]

    let kind: ClientListKind
    let markerEnd: Int
    if b == 45 /* '-' */ || b == 42 /* '*' */ || b == 43 /* '+' */ {
      markerEnd = p + 1
      guard markerEnd == bytes.count || bytes[markerEnd] == 32 || bytes[markerEnd] == 9 else {
        return nil
      }
      kind = .unordered(marker: b)
    } else if b >= 48 && b <= 57 {
      var dEnd = p
      var number = 0
      while dEnd < bytes.count && bytes[dEnd] >= 48 && bytes[dEnd] <= 57 {
        if dEnd - p >= 9 { return nil }
        number = number * 10 + Int(bytes[dEnd] - 48)
        dEnd += 1
      }
      guard dEnd < bytes.count, bytes[dEnd] == 46 /* '.' */ || bytes[dEnd] == 41 /* ')' */ else {
        return nil
      }
      markerEnd = dEnd + 1
      guard markerEnd == bytes.count || bytes[markerEnd] == 32 || bytes[markerEnd] == 9 else {
        return nil
      }
      if interruptingParagraph && number != 1 {
        // CommonMark §5.2: only an ordered list starting with 1 may interrupt a paragraph.
        return nil
      }
      kind = .ordered(delimiter: bytes[dEnd], start: number)
    } else {
      return nil
    }

    let markerWidth = markerEnd - p
    var after = cursor
    after.pos = markerEnd
    after.col = peek.nextCol + markerWidth
    after.partialTab = 0

    let restBlank = after.isRestBlank()
    if interruptingParagraph && restBlank {
      // CommonMark §5.2: an empty list item cannot interrupt a paragraph.
      return nil
    }

    let savedAfter = after
    var postSpaces = 0
    while postSpaces < 5 {
      if after.partialTab > 0 {
        after.partialTab -= 1
        after.col += 1
        postSpaces += 1
      } else if after.pos < bytes.count && bytes[after.pos] == 32 {
        after.pos += 1
        after.col += 1
        postSpaces += 1
      } else if after.pos < bytes.count && bytes[after.pos] == 9 {
        let tw = 4 - (after.col % 4)
        after.pos += 1
        after.col += 1
        postSpaces += 1
        after.partialTab = tw - 1
      } else {
        break
      }
    }

    let effectivePostSpaces: Int
    if restBlank || postSpaces == 0 || postSpaces >= 5 {
      // CommonMark §5.2: blank item or >= 5 post-marker spaces advances 1 column.
      after = savedAfter
      if !restBlank {
        _ = after.consumeColumns(1)
      }
      effectivePostSpaces = 1
    } else {
      effectivePostSpaces = postSpaces
    }

    let contentIndent = peek.indent + markerWidth + effectivePostSpaces
    return (kind, contentIndent, after)
  }

  /// Consumes a GFM task-list marker (`[ ] `, `[x] `, `[X] `) at the start of a
  /// list item's opening line.
  private static func consumeTaskListCheckbox(_ cursor: inout ClientLineCursor) -> ClientCheckbox? {
    let peek = cursor.peekIndent()
    guard peek.indent < 4 else { return nil }
    let bytes = cursor.bytes
    let p = peek.nextPos
    guard p + 3 < bytes.count,
      bytes[p] == 91 /* '[' */,
      bytes[p + 2] == 93 /* ']' */
    else { return nil }
    let mid = bytes[p + 1]
    let checkbox: ClientCheckbox
    if mid == 32 {
      checkbox = .unchecked
    } else if mid == 120 /* 'x' */ || mid == 88 /* 'X' */ {
      checkbox = .checked
    } else {
      return nil
    }
    let afterBracket = bytes[p + 3]
    guard afterBracket == 32 || afterBracket == 9 || afterBracket == 11 || afterBracket == 12 else {
      return nil
    }
    var nextPos = p + 3
    while nextPos < bytes.count
      && (bytes[nextPos] == 32 || bytes[nextPos] == 9 || bytes[nextPos] == 11 || bytes[nextPos] == 12)
    {
      nextPos += 1
    }
    cursor.pos = nextPos
    cursor.col = peek.nextCol + (nextPos - p)
    cursor.partialTab = 0
    return checkbox
  }

  /// Pre-indexed map of maximal backtick runs in a UTF-8 byte slice so code-span
  /// closing lookups execute in O(log K) (O(1) for unique lengths) after one O(n) scan.
  private struct BacktickIndex {
    private let positionsByLen: [Int: [Int]]

    init(bytes: [UInt8], start: Int, end: Int) {
      var table: [Int: [Int]] = [:]
      var i = start
      while i < end {
        if bytes[i] == 96 {
          var run = 1
          while i + run < end, bytes[i + run] == 96 { run += 1 }
          table[run, default: []].append(i)
          i += run
        } else {
          i += 1
        }
      }
      self.positionsByLen = table
    }

    func closingRun(after minPos: Int, length: Int) -> Int? {
      guard let positions = positionsByLen[length], !positions.isEmpty else { return nil }
      if positions[positions.count - 1] < minPos { return nil }
      var lo = 0
      var hi = positions.count - 1
      while lo < hi {
        let mid = lo + ((hi - lo) >> 1)
        if positions[mid] < minPos {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      return positions[lo]
    }
  }

  private enum ClientInlinePiece {
    case text(Int, Int)
    case code(Int, Int)
    case literalBytes([UInt8])
    case lineBreak
    case link(html: String, plainText: String)
    case image(src: String, alt: String, title: String?)
    case video(src: String, caption: String, title: String?)
    case delim(Int)
  }

  private enum ClientBracketKind {
    case link
    case image
    case video
  }

  private struct ClientBracketEntry {
    let kind: ClientBracketKind
    let pieceIndex: Int
    let delimIndex: Int
    var active: Bool
  }

  private struct ClientDelimNode {
    let byte: UInt8
    var count: Int
    let origCount: Int
    let canOpen: Bool
    let canClose: Bool
    var openAfter: [UInt8]
    var closeBefore: [UInt8]
    var prev: Int
    var next: Int
  }

  /// Splits `"Description | Attribution"` on the first `|` using pure UTF-8 byte
  /// scanning (WASI-safe, shared across SERVER and CLIENT image/video figures).
  static func splitMediaCaption(_ rawText: String) -> (description: String, attribution: String?) {
    let bytes = Array(rawText.utf8)
    var pipeIdx = -1
    var i = 0
    while i < bytes.count {
      if bytes[i] == 124 /* '|' */ {
        pipeIdx = i
        break
      }
      i += 1
    }
    if pipeIdx < 0 {
      return (stringTrim(rawText), nil)
    }
    let desc = stringTrim(String(decoding: bytes[0..<pipeIdx], as: UTF8.self))
    let attr = stringTrim(String(decoding: bytes[(pipeIdx + 1)..<bytes.count], as: UTF8.self))
    return (desc, stringIsEmpty(attr) ? nil : attr)
  }

  private static func extractHeadingID(_ text: String) -> (text: String, id: String?) {
    let bytes = Array(text.utf8)
    var end = bytes.count
    while end > 0 && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
    guard end >= 4, bytes[end - 1] == 125 /* '}' */ else { return (text, nil) }
    // Escaped closing brace (`\}`) is literal text, not a heading identifier.
    var closeBackslashes = 0
    var cb = end - 2
    while cb >= 0 && bytes[cb] == 92 {
      closeBackslashes += 1
      cb -= 1
    }
    if closeBackslashes % 2 == 1 { return (text, nil) }

    var backticks: BacktickIndex? = nil
    func closingBacktick(after minPos: Int, length: Int) -> Int? {
      if let existing = backticks {
        return existing.closingRun(after: minPos, length: length)
      }
      let built = BacktickIndex(bytes: bytes, start: 0, end: end)
      backticks = built
      return built.closingRun(after: minPos, length: length)
    }
    var i = 0
    var lastSafeOffset = 0
    while i < end {
      if bytes[i] == 92, i + 1 < end {
        i += 2
        continue
      }
      if bytes[i] == 96 {
        var run = 1
        while i + run < end, bytes[i + run] == 96 { run += 1 }
        if let closing = closingBacktick(after: i + run, length: run) {
          i = closing + run
          lastSafeOffset = i
        } else {
          i += run
        }
        continue
      }
      i += 1
    }
    var open = end - 2
    while open >= lastSafeOffset {
      if bytes[open] == 125 /* '}' */ { return (text, nil) }
      if bytes[open] == 123 /* '{' */ && open + 1 < end - 1 && bytes[open + 1] == 35 /* '#' */ {
        var backslashes = 0
        var b = open - 1
        while b >= lastSafeOffset && bytes[b] == 92 {
          backslashes += 1
          b -= 1
        }
        if backslashes % 2 == 1 { return (text, nil) }
        let id = stringTrim(String(decoding: bytes[(open + 2)..<(end - 1)], as: UTF8.self))
        guard !stringIsEmpty(id) else { return (text, nil) }
        var textEnd = open
        while textEnd > 0
          && (bytes[textEnd - 1] == 32 || bytes[textEnd - 1] == 9 || bytes[textEnd - 1] == 10)
        {
          textEnd -= 1
        }
        let stripped = String(decoding: bytes[0..<textEnd], as: UTF8.self)
        return (stripped, id)
      }
      open -= 1
    }
    return (text, nil)
  }

  /// Unescapes table-level `\|` sequences once before inline parsing, matching
  /// cmark's `unescape_pipes` so code spans like `` `a\|b` `` render `<code>a|b</code>`.
  private static func unescapeClientTablePipes(_ slice: ArraySlice<UInt8>) -> String {
    var out: [UInt8] = []
    out.reserveCapacity(slice.count)
    var i = slice.startIndex
    let end = slice.endIndex
    while i < end {
      if slice[i] == 92 && i + 1 < end && slice[i + 1] == 124 {
        i += 1
      }
      out.append(slice[i])
      i += 1
    }
    return String(decoding: out, as: UTF8.self)
  }

  private static func splitClientTableRowWithRaw(
    _ line: String,
    requirePipe: Bool = true
  ) -> [ClientTableCellData]? {
    let bytes = Array(stringTrim(line).utf8)
    guard !bytes.isEmpty else { return nil }
    var start = 0
    var end = bytes.count
    var sawPipe = false
    if bytes[0] == 124 {
      sawPipe = true
      start = 1
    }
    if end > start, bytes[end - 1] == 124 {
      var backslashes = 0
      var k = end - 2
      while k >= start, bytes[k] == 92 {
        backslashes += 1
        k -= 1
      }
      if backslashes % 2 == 0 {
        sawPipe = true
        end -= 1
      }
    }
    var backticks: BacktickIndex? = nil
    func closingBacktick(after minPos: Int, length: Int) -> Int? {
      if let existing = backticks {
        return existing.closingRun(after: minPos, length: length)
      }
      let built = BacktickIndex(bytes: bytes, start: start, end: end)
      backticks = built
      return built.closingRun(after: minPos, length: length)
    }
    var cells: [ClientTableCellData] = []
    var cellStart = start
    var i = start
    while i < end {
      let b = bytes[i]
      if b == 92, i + 1 < end {
        i += 2
        continue
      }
      if b == 96 {
        var run = 1
        while i + run < end, bytes[i + run] == 96 { run += 1 }
        if let closing = closingBacktick(after: i + run, length: run) {
          i = closing + run
        } else {
          i += run
        }
        continue
      }
      if b == 124 {
        sawPipe = true
        let rawEmpty = (cellStart == i)
        let text = rawEmpty ? "" : stringTrim(unescapeClientTablePipes(bytes[cellStart..<i]))
        cells.append(ClientTableCellData(text: text, rawEmpty: rawEmpty, colspan: 1, rowspan: 1))
        cellStart = i + 1
      }
      i += 1
    }
    if requirePipe && !sawPipe { return nil }
    let rawEmpty = (cellStart == end)
    let text = rawEmpty ? "" : stringTrim(unescapeClientTablePipes(bytes[cellStart..<end]))
    cells.append(ClientTableCellData(text: text, rawEmpty: rawEmpty, colspan: 1, rowspan: 1))
    return cells
  }

  private static func parseClientTableAlignments(_ line: String) -> [ClientTableAlignment]? {
    guard let rawCells = splitClientTableRowWithRaw(line), !rawCells.isEmpty else { return nil }
    var alignments: [ClientTableAlignment] = []
    alignments.reserveCapacity(rawCells.count)
    for cell in rawCells {
      let bytes = Array(cell.text.utf8)
      guard !bytes.isEmpty else { return nil }
      var start = 0
      var end = bytes.count
      var leftColon = false
      var rightColon = false
      if bytes[start] == 58 {
        leftColon = true
        start += 1
      }
      if end > start, bytes[end - 1] == 58 {
        rightColon = true
        end -= 1
      }
      guard end > start else { return nil }
      var p = start
      while p < end {
        if bytes[p] != 45 { return nil }
        p += 1
      }
      if leftColon && rightColon {
        alignments.append(.center)
      } else if rightColon {
        alignments.append(.right)
      } else if leftColon {
        alignments.append(.left)
      } else {
        alignments.append(.none)
      }
    }
    return alignments
  }

  private static func renderClientTableHTML(
    alignments: [ClientTableAlignment],
    headerCells rawHeaderCells: [ClientTableCellData],
    bodyRows rawBodyRows: [[ClientTableCellData]],
    imagePolicy: ImagePolicy,
    remainingTableBytes: inout Int
  ) -> String? {
    let columnCount = alignments.count
    guard columnCount > 0, remainingTableBytes > 0 else { return nil }

    // Resolve horizontal `||` colspans in header and body rows, plus vertical `^` rowspans.
    var headerCells = rawHeaderCells
    var hc = 1
    while hc < headerCells.count {
      if headerCells[hc].rawEmpty {
        headerCells[hc].colspan = 0
        var prev = hc - 1
        while prev >= 0 {
          if headerCells[prev].colspan > 0 {
            headerCells[prev].colspan += 1
            break
          }
          prev -= 1
        }
      }
      hc += 1
    }

    var bodyRows = rawBodyRows
    var r = 0
    while r < bodyRows.count {
      // Pass 1: resolve all horizontal `||` (`rawEmpty`) merges across the row first
      // so every cell's final `colspan` is known before vertical `^` matching.
      var c = 0
      while c < columnCount {
        if c > 0 && bodyRows[r][c].rawEmpty {
          var prev = c - 1
          var ownerCol = -1
          while prev >= 0 {
            if bodyRows[r][prev].colspan > 0 {
              ownerCol = prev
              break
            }
            prev -= 1
          }
          if ownerCol >= 0 {
            bodyRows[r][c].colspan = 0
            bodyRows[r][ownerCol].colspan += 1
          }
        }
        c += 1
      }

      // Pass 2: resolve vertical `^` rowspans only when the owning cell above has the
      // same `colspan` and none of the spanned continuation columns is already occupied
      // by a `rowspan == 0` cell from above.
      if r > 0 {
        c = 0
        while c < columnCount {
          let span = bodyRows[r][c].colspan
          if span > 0 && stringEquals(bodyRows[r][c].text, "^") {
            var up = r - 1
            var ownerRow = -1
            while up >= 0 {
              if bodyRows[up][c].colspan == 0 {
                break
              }
              if bodyRows[up][c].rowspan > 0 {
                ownerRow = up
                break
              }
              up -= 1
            }
            if ownerRow >= 0 && bodyRows[ownerRow][c].colspan == span {
              var continuationClear = true
              var k = c + 1
              while k < c + span && k < columnCount {
                var checkRow = ownerRow
                while checkRow <= r {
                  if bodyRows[checkRow][k].rowspan == 0 {
                    continuationClear = false
                    break
                  }
                  checkRow += 1
                }
                if !continuationClear { break }
                k += 1
              }
              if continuationClear {
                bodyRows[ownerRow][c].rowspan += 1
                bodyRows[r][c].rowspan = 0
                bodyRows[r][c].text = ""
              }
            }
          }
          c += 1
        }
      }
      r += 1
    }

    let byteBudget = remainingTableBytes
    var out: [UInt8] = []
    out.reserveCapacity(min(byteBudget, min(65_536, columnCount * 32 + 96)))

    func appendChecked(_ s: String) -> Bool {
      let n = s.utf8.count
      guard n <= byteBudget - out.count else { return false }
      out.append(contentsOf: s.utf8)
      return true
    }

    func appendAlignmentAttr(_ alignment: ClientTableAlignment) -> Bool {
      switch alignment {
      case .none: return true
      case .left: return appendChecked(" style=\"text-align: left;\"")
      case .center: return appendChecked(" style=\"text-align: center;\"")
      case .right: return appendChecked(" style=\"text-align: right;\"")
      }
    }

    func appendSpanAttrs(colspan: Int, rowspan: Int) -> Bool {
      if colspan > 1 {
        guard appendChecked(" colspan=\""), appendChecked(intToString(colspan)), appendChecked("\"") else {
          return false
        }
      }
      if rowspan > 1 {
        guard appendChecked(" rowspan=\""), appendChecked(intToString(rowspan)), appendChecked("\"") else {
          return false
        }
      }
      return true
    }

    guard appendChecked("<div class=\"markdown-table-scroll\"><table><thead><tr>") else {
      remainingTableBytes = 0
      return nil
    }
    var col = 0
    while col < columnCount {
      let cell = headerCells[col]
      if cell.colspan > 0 && cell.rowspan > 0 {
        guard appendChecked("<th"),
          appendAlignmentAttr(alignments[col]),
          appendSpanAttrs(colspan: cell.colspan, rowspan: cell.rowspan),
          appendChecked(">"),
          appendChecked(
            stringIsEmpty(cell.text)
              ? ""
              : renderClientInlines(cell.text, imagePolicy: imagePolicy, allowStandaloneFigure: false)
          ),
          appendChecked("</th>")
        else {
          remainingTableBytes = 0
          return nil
        }
      }
      col += 1
    }
    guard appendChecked("</tr></thead>") else {
      remainingTableBytes = 0
      return nil
    }
    if !bodyRows.isEmpty {
      guard appendChecked("<tbody>") else {
        remainingTableBytes = 0
        return nil
      }
      var rowIdx = 0
      while rowIdx < bodyRows.count {
        guard appendChecked("<tr>") else {
          remainingTableBytes = 0
          return nil
        }
        var c = 0
        while c < columnCount {
          let cell = bodyRows[rowIdx][c]
          if cell.colspan > 0 && cell.rowspan > 0 {
            guard appendChecked("<td"),
              appendAlignmentAttr(alignments[c]),
              appendSpanAttrs(colspan: cell.colspan, rowspan: cell.rowspan),
              appendChecked(">"),
              appendChecked(
                stringIsEmpty(cell.text)
                  ? ""
                  : renderClientInlines(cell.text, imagePolicy: imagePolicy, allowStandaloneFigure: false)
              ),
              appendChecked("</td>")
            else {
              remainingTableBytes = 0
              return nil
            }
          }
          c += 1
        }
        guard appendChecked("</tr>") else {
          remainingTableBytes = 0
          return nil
        }
        rowIdx += 1
      }
      guard appendChecked("</tbody>") else {
        remainingTableBytes = 0
        return nil
      }
    }
    guard appendChecked("</table></div>\n") else {
      remainingTableBytes = 0
      return nil
    }
    remainingTableBytes -= out.count
    return String(decoding: out, as: UTF8.self)
  }

    private static func isASCIIPunctuation(_ byte: UInt8) -> Bool {
      (byte >= 33 && byte <= 47) || (byte >= 58 && byte <= 64)
        || (byte >= 91 && byte <= 96) || (byte >= 123 && byte <= 126)
    }

    // swiftformat:disable all
    /// Coalesced Unicode 17.0 General Category P (Pc/Pd/Pe/Pf/Pi/Po/Ps) and
    /// S (Sc/Sk/Sm/So) ranges for U+0080...U+10FFFF (CommonMark §2.1).
    /// Pure integer table: zero stdlib normalization tables (Embedded Swift / WASM safe).
    private static let unicodePunctuationAndSymbolRanges: [(UInt32, UInt32)] = [
      (0xA1,0xA9),(0xAB,0xAC),(0xAE,0xB1),(0xB4,0xB4),(0xB6,0xB8),(0xBB,0xBB),(0xBF,0xBF),(0xD7,0xD7),
      (0xF7,0xF7),(0x2C2,0x2C5),(0x2D2,0x2DF),(0x2E5,0x2EB),(0x2ED,0x2ED),(0x2EF,0x2FF),(0x375,0x375),
      (0x37E,0x37E),(0x384,0x385),(0x387,0x387),(0x3F6,0x3F6),(0x482,0x482),(0x55A,0x55F),
      (0x589,0x58A),(0x58D,0x58F),(0x5BE,0x5BE),(0x5C0,0x5C0),(0x5C3,0x5C3),(0x5C6,0x5C6),
      (0x5F3,0x5F4),(0x606,0x60F),(0x61B,0x61B),(0x61D,0x61F),(0x66A,0x66D),(0x6D4,0x6D4),
      (0x6DE,0x6DE),(0x6E9,0x6E9),(0x6FD,0x6FE),(0x700,0x70D),(0x7F6,0x7F9),(0x7FE,0x7FF),
      (0x830,0x83E),(0x85E,0x85E),(0x888,0x888),(0x964,0x965),(0x970,0x970),(0x9F2,0x9F3),
      (0x9FA,0x9FB),(0x9FD,0x9FD),(0xA76,0xA76),(0xAF0,0xAF1),(0xB70,0xB70),(0xBF3,0xBFA),
      (0xC77,0xC77),(0xC7F,0xC7F),(0xC84,0xC84),(0xD4F,0xD4F),(0xD79,0xD79),(0xDF4,0xDF4),
      (0xE3F,0xE3F),(0xE4F,0xE4F),(0xE5A,0xE5B),(0xF01,0xF17),(0xF1A,0xF1F),(0xF34,0xF34),
      (0xF36,0xF36),(0xF38,0xF38),(0xF3A,0xF3D),(0xF85,0xF85),(0xFBE,0xFC5),(0xFC7,0xFCC),
      (0xFCE,0xFDA),(0x104A,0x104F),(0x109E,0x109F),(0x10FB,0x10FB),(0x1360,0x1368),(0x1390,0x1399),
      (0x1400,0x1400),(0x166D,0x166E),(0x169B,0x169C),(0x16EB,0x16ED),(0x1735,0x1736),(0x17D4,0x17D6),
      (0x17D8,0x17DB),(0x1800,0x180A),(0x1940,0x1940),(0x1944,0x1945),(0x19DE,0x19FF),(0x1A1E,0x1A1F),
      (0x1AA0,0x1AA6),(0x1AA8,0x1AAD),(0x1B4E,0x1B4F),(0x1B5A,0x1B6A),(0x1B74,0x1B7F),(0x1BFC,0x1BFF),
      (0x1C3B,0x1C3F),(0x1C7E,0x1C7F),(0x1CC0,0x1CC7),(0x1CD3,0x1CD3),(0x1FBD,0x1FBD),(0x1FBF,0x1FC1),
      (0x1FCD,0x1FCF),(0x1FDD,0x1FDF),(0x1FED,0x1FEF),(0x1FFD,0x1FFE),(0x2010,0x2027),(0x2030,0x205E),
      (0x207A,0x207E),(0x208A,0x208E),(0x20A0,0x20C1),(0x2100,0x2101),(0x2103,0x2106),(0x2108,0x2109),
      (0x2114,0x2114),(0x2116,0x2118),(0x211E,0x2123),(0x2125,0x2125),(0x2127,0x2127),(0x2129,0x2129),
      (0x212E,0x212E),(0x213A,0x213B),(0x2140,0x2144),(0x214A,0x214D),(0x214F,0x214F),(0x218A,0x218B),
      (0x2190,0x2429),(0x2440,0x244A),(0x249C,0x24E9),(0x2500,0x2775),(0x2794,0x2B73),(0x2B76,0x2BFF),
      (0x2CE5,0x2CEA),(0x2CF9,0x2CFC),(0x2CFE,0x2CFF),(0x2D70,0x2D70),(0x2E00,0x2E2E),(0x2E30,0x2E5D),
      (0x2E80,0x2E99),(0x2E9B,0x2EF3),(0x2F00,0x2FD5),(0x2FF0,0x2FFF),(0x3001,0x3004),(0x3008,0x3020),
      (0x3030,0x3030),(0x3036,0x3037),(0x303D,0x303F),(0x309B,0x309C),(0x30A0,0x30A0),(0x30FB,0x30FB),
      (0x3190,0x3191),(0x3196,0x319F),(0x31C0,0x31E5),(0x31EF,0x31EF),(0x3200,0x321E),(0x322A,0x3247),
      (0x3250,0x3250),(0x3260,0x327F),(0x328A,0x32B0),(0x32C0,0x33FF),(0x4DC0,0x4DFF),(0xA490,0xA4C6),
      (0xA4FE,0xA4FF),(0xA60D,0xA60F),(0xA673,0xA673),(0xA67E,0xA67E),(0xA6F2,0xA6F7),(0xA700,0xA716),
      (0xA720,0xA721),(0xA789,0xA78A),(0xA828,0xA82B),(0xA836,0xA839),(0xA874,0xA877),(0xA8CE,0xA8CF),
      (0xA8F8,0xA8FA),(0xA8FC,0xA8FC),(0xA92E,0xA92F),(0xA95F,0xA95F),(0xA9C1,0xA9CD),(0xA9DE,0xA9DF),
      (0xAA5C,0xAA5F),(0xAA77,0xAA79),(0xAADE,0xAADF),(0xAAF0,0xAAF1),(0xAB5B,0xAB5B),(0xAB6A,0xAB6B),
      (0xABEB,0xABEB),(0xFB29,0xFB29),(0xFBB2,0xFBD2),(0xFD3E,0xFD4F),(0xFD90,0xFD91),(0xFDC8,0xFDCF),
      (0xFDFC,0xFDFF),(0xFE10,0xFE19),(0xFE30,0xFE52),(0xFE54,0xFE66),(0xFE68,0xFE6B),(0xFF01,0xFF0F),
      (0xFF1A,0xFF20),(0xFF3B,0xFF40),(0xFF5B,0xFF65),(0xFFE0,0xFFE6),(0xFFE8,0xFFEE),(0xFFFC,0xFFFD),
      (0x10100,0x10102),(0x10137,0x1013F),(0x10179,0x10189),(0x1018C,0x1018E),(0x10190,0x1019C),
      (0x101A0,0x101A0),(0x101D0,0x101FC),(0x1039F,0x1039F),(0x103D0,0x103D0),(0x1056F,0x1056F),
      (0x10857,0x10857),(0x10877,0x10878),(0x1091F,0x1091F),(0x1093F,0x1093F),(0x10A50,0x10A58),
      (0x10A7F,0x10A7F),(0x10AC8,0x10AC8),(0x10AF0,0x10AF6),(0x10B39,0x10B3F),(0x10B99,0x10B9C),
      (0x10D6E,0x10D6E),(0x10D8E,0x10D8F),(0x10EAD,0x10EAD),(0x10ED0,0x10ED8),(0x10F55,0x10F59),
      (0x10F86,0x10F89),(0x11047,0x1104D),(0x110BB,0x110BC),(0x110BE,0x110C1),(0x11140,0x11143),
      (0x11174,0x11175),(0x111C5,0x111C8),(0x111CD,0x111CD),(0x111DB,0x111DB),(0x111DD,0x111DF),
      (0x11238,0x1123D),(0x112A9,0x112A9),(0x113D4,0x113D5),(0x113D7,0x113D8),(0x1144B,0x1144F),
      (0x1145A,0x1145B),(0x1145D,0x1145D),(0x114C6,0x114C6),(0x115C1,0x115D7),(0x11641,0x11643),
      (0x11660,0x1166C),(0x116B9,0x116B9),(0x1173C,0x1173F),(0x1183B,0x1183B),(0x11944,0x11946),
      (0x119E2,0x119E2),(0x11A3F,0x11A46),(0x11A9A,0x11A9C),(0x11A9E,0x11AA2),(0x11B00,0x11B09),
      (0x11BE1,0x11BE1),(0x11C41,0x11C45),(0x11C70,0x11C71),(0x11EF7,0x11EF8),(0x11F43,0x11F4F),
      (0x11FD5,0x11FF1),(0x11FFF,0x11FFF),(0x12470,0x12474),(0x12FF1,0x12FF2),(0x16A6E,0x16A6F),
      (0x16AF5,0x16AF5),(0x16B37,0x16B3F),(0x16B44,0x16B45),(0x16D6D,0x16D6F),(0x16E97,0x16E9A),
      (0x16FE2,0x16FE2),(0x1BC9C,0x1BC9C),(0x1BC9F,0x1BC9F),(0x1CC00,0x1CCEF),(0x1CCFA,0x1CCFC),
      (0x1CD00,0x1CEB3),(0x1CEBA,0x1CED0),(0x1CEE0,0x1CEF0),(0x1CF50,0x1CFC3),(0x1D000,0x1D0F5),
      (0x1D100,0x1D126),(0x1D129,0x1D164),(0x1D16A,0x1D16C),(0x1D183,0x1D184),(0x1D18C,0x1D1A9),
      (0x1D1AE,0x1D1EA),(0x1D200,0x1D241),(0x1D245,0x1D245),(0x1D300,0x1D356),(0x1D6C1,0x1D6C1),
      (0x1D6DB,0x1D6DB),(0x1D6FB,0x1D6FB),(0x1D715,0x1D715),(0x1D735,0x1D735),(0x1D74F,0x1D74F),
      (0x1D76F,0x1D76F),(0x1D789,0x1D789),(0x1D7A9,0x1D7A9),(0x1D7C3,0x1D7C3),(0x1D800,0x1D9FF),
      (0x1DA37,0x1DA3A),(0x1DA6D,0x1DA74),(0x1DA76,0x1DA83),(0x1DA85,0x1DA8B),(0x1E14F,0x1E14F),
      (0x1E2FF,0x1E2FF),(0x1E5FF,0x1E5FF),(0x1E95E,0x1E95F),(0x1ECAC,0x1ECAC),(0x1ECB0,0x1ECB0),
      (0x1ED2E,0x1ED2E),(0x1EEF0,0x1EEF1),(0x1F000,0x1F02B),(0x1F030,0x1F093),(0x1F0A0,0x1F0AE),
      (0x1F0B1,0x1F0BF),(0x1F0C1,0x1F0CF),(0x1F0D1,0x1F0F5),(0x1F10D,0x1F1AD),(0x1F1E6,0x1F202),
      (0x1F210,0x1F23B),(0x1F240,0x1F248),(0x1F250,0x1F251),(0x1F260,0x1F265),(0x1F300,0x1F6D8),
      (0x1F6DC,0x1F6EC),(0x1F6F0,0x1F6FC),(0x1F700,0x1F7D9),(0x1F7E0,0x1F7EB),(0x1F7F0,0x1F7F0),
      (0x1F800,0x1F80B),(0x1F810,0x1F847),(0x1F850,0x1F859),(0x1F860,0x1F887),(0x1F890,0x1F8AD),
      (0x1F8B0,0x1F8BB),(0x1F8C0,0x1F8C1),(0x1F8D0,0x1F8D8),(0x1F900,0x1FA57),(0x1FA60,0x1FA6D),
      (0x1FA70,0x1FA7C),(0x1FA80,0x1FA8A),(0x1FA8E,0x1FAC6),(0x1FAC8,0x1FAC8),(0x1FACD,0x1FADC),
      (0x1FADF,0x1FAEA),(0x1FAEF,0x1FAF8),(0x1FB00,0x1FB92),(0x1FB94,0x1FBEF),(0x1FBFA,0x1FBFA),
    ]
    // swiftformat:enable all

    /// CommonMark §2.1 Unicode punctuation check (General Categories P* + S*).
    /// Pure integer binary search (Embedded Swift / WASM safe).
    static func isUnicodePunctuationOrSymbol(_ cp: UInt32) -> Bool {
      if cp < 0x80 { return isASCIIPunctuation(UInt8(cp)) }
      var lo = 0
      var hi = unicodePunctuationAndSymbolRanges.count - 1
      while lo <= hi {
        let mid = (lo + hi) >> 1
        let range = unicodePunctuationAndSymbolRanges[mid]
        if cp < range.0 {
          hi = mid - 1
        } else if cp > range.1 {
          lo = mid + 1
        } else {
          return true
        }
      }
      return false
    }

    /// Percent-encodes literal ASCII spaces (`0x20` -> `%20`) in parsed link
    /// destinations (e.g. `<...>` angle-bracket destinations) while keeping
    /// control bytes (`< 0x20`, `0x7F`) untouched for `isSafeDestination`.
    static func normalizeDestination(_ destination: String) -> String {
      let bytes = Array(destination.utf8)
      var hasSpace = false
      for b in bytes where b == 32 {
        hasSpace = true
        break
      }
      if !hasSpace { return destination }
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count + 8)
      for b in bytes {
        if b == 32 {
          out.append(37) // '%'
          out.append(50) // '2'
          out.append(48) // '0'
        } else {
          out.append(b)
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    private enum ClientInlineLinkScan {
      case matched(destination: String, title: String?, closeParenIndex: Int)
      case invalid(exhaustedOrNoCloseParen: Bool)
    }

    /// Bounded CommonMark §6.3 inline link destination + optional title scanner
    /// supporting angle-bracket `<...>` destinations, balanced bare `(...)`
    /// destinations (up to 32 levels), backslash-escaped ASCII punctuation, and
    /// `"..."` / `'...'` / `(...)` titles. Pure UTF-8 byte arithmetic.
    private static func parseClientInlineLink(
      in bytes: [UInt8],
      afterOpenParen start: Int,
      parenScanBudget: inout Int
    ) -> ClientInlineLinkScan {
      let count = bytes.count
      var pos = start
      var sawCloseParen = false

      @inline(__always)
      func consumeBudget() -> Bool {
        parenScanBudget -= 1
        return parenScanBudget > 0
      }

      func skipOptionalSpaces() -> Bool {
        var sawNewline = false
        while pos < count {
          let b = bytes[pos]
          if b == 32 || b == 9 {
            if !consumeBudget() { return false }
            pos += 1
          } else if b == 10 && !sawNewline {
            if !consumeBudget() { return false }
            sawNewline = true
            pos += 1
          } else {
            break
          }
        }
        return true
      }

      guard skipOptionalSpaces() else {
        return .invalid(exhaustedOrNoCloseParen: true)
      }
      guard pos < count else {
        return .invalid(exhaustedOrNoCloseParen: true)
      }

      let decodedDestination: String
      if bytes[pos] == 41 /* ')' */ {
        return .matched(destination: "", title: nil, closeParenIndex: pos)
      } else if bytes[pos] == 60 /* '<' */ {
        pos += 1
        let destStart = pos
        var closedAngle = false
        while pos < count {
          if !consumeBudget() { return .invalid(exhaustedOrNoCloseParen: true) }
          let b = bytes[pos]
          if b == 41 /* ')' */ { sawCloseParen = true }
          if b == 92 /* '\' */, pos + 1 < count, isASCIIPunctuation(bytes[pos + 1]) {
            if bytes[pos + 1] == 41 { sawCloseParen = true }
            pos += 2
            continue
          }
          if b == 62 /* '>' */ {
            closedAngle = true
            break
          }
          if b == 60 /* '<' */ || b == 10 || b == 13 {
            return .invalid(exhaustedOrNoCloseParen: false)
          }
          pos += 1
        }
        guard closedAngle else {
          return .invalid(exhaustedOrNoCloseParen: !sawCloseParen)
        }
        decodedDestination = normalizeDestination(
          unescapeMarkdownDestination(bytes[destStart..<pos]))
        pos += 1 // consume '>'
      } else {
        let destStart = pos
        var openParens = 0
        while pos < count {
          if !consumeBudget() { return .invalid(exhaustedOrNoCloseParen: true) }
          let b = bytes[pos]
          if b == 92 /* '\' */, pos + 1 < count, isASCIIPunctuation(bytes[pos + 1]) {
            if bytes[pos + 1] == 41 { sawCloseParen = true }
            pos += 2
            continue
          }
          if b == 40 /* '(' */ {
            openParens += 1
            if openParens > 32 {
              return .invalid(exhaustedOrNoCloseParen: false)
            }
            pos += 1
            continue
          }
          if b == 41 /* ')' */ {
            sawCloseParen = true
            if openParens == 0 { break }
            openParens -= 1
            pos += 1
            continue
          }
          if b <= 32 || b == 127 {
            break
          }
          pos += 1
        }
        if pos >= count {
          return .invalid(exhaustedOrNoCloseParen: !sawCloseParen)
        }
        if openParens != 0 || pos == destStart {
          return .invalid(exhaustedOrNoCloseParen: false)
        }
        decodedDestination = normalizeDestination(unescapeMarkdownDestination(bytes[destStart..<pos]))
      }

      let afterDest = pos
      guard skipOptionalSpaces() else {
        return .invalid(exhaustedOrNoCloseParen: true)
      }
      guard pos < count else {
        return .invalid(exhaustedOrNoCloseParen: !sawCloseParen)
      }

      if bytes[pos] == 41 /* ')' */ {
        return .matched(destination: decodedDestination, title: nil, closeParenIndex: pos)
      }

      // Optional title requires separating whitespace after destination.
      guard pos > afterDest else {
        return .invalid(exhaustedOrNoCloseParen: false)
      }
      let opener = bytes[pos]
      let closer: UInt8
      let forbidUnescapedOpenParen: Bool
      if opener == 34 /* '"' */ {
        closer = 34
        forbidUnescapedOpenParen = false
      } else if opener == 39 /* '\'' */ {
        closer = 39
        forbidUnescapedOpenParen = false
      } else if opener == 40 /* '(' */ {
        closer = 41
        forbidUnescapedOpenParen = true
      } else {
        return .invalid(exhaustedOrNoCloseParen: false)
      }

      pos += 1
      let titleStart = pos
      var closedTitle = false
      var sawLineBreak = false
      var lineHasNonSpace = true
      while pos < count {
        if !consumeBudget() { return .invalid(exhaustedOrNoCloseParen: true) }
        let b = bytes[pos]
        if b == 41 /* ')' */ { sawCloseParen = true }
        if b == 92 /* '\' */, pos + 1 < count, isASCIIPunctuation(bytes[pos + 1]) {
          if bytes[pos + 1] == 41 { sawCloseParen = true }
          lineHasNonSpace = true
          pos += 2
          continue
        }
        if b == closer {
          closedTitle = true
          break
        }
        if forbidUnescapedOpenParen && b == 40 /* '(' */ {
          return .invalid(exhaustedOrNoCloseParen: false)
        }
        if b == 10 /* '\n' */ {
          if sawLineBreak && !lineHasNonSpace {
            return .invalid(exhaustedOrNoCloseParen: false)
          }
          sawLineBreak = true
          lineHasNonSpace = false
        } else if b != 32 && b != 9 {
          lineHasNonSpace = true
        }
        pos += 1
      }
      guard closedTitle else {
        return .invalid(exhaustedOrNoCloseParen: !sawCloseParen)
      }
      let decodedTitle = unescapeMarkdownDestination(bytes[titleStart..<pos])
      pos += 1 // consume title closer

      guard skipOptionalSpaces() else {
        return .invalid(exhaustedOrNoCloseParen: true)
      }
      guard pos < count else {
        return .invalid(exhaustedOrNoCloseParen: !sawCloseParen)
      }
      guard bytes[pos] == 41 /* ')' */ else {
        return .invalid(exhaustedOrNoCloseParen: false)
      }

      return .matched(destination: decodedDestination, title: decodedTitle, closeParenIndex: pos)
    }

    // Packed sorted HTML5 named character reference table (2,125 CommonMark 0.31.2
    // / HTML5 entities matching swift-cmark `entities.inc`).
    // Format: `~<name> <utf8-value>~...~` (neither `~` nor ` ` occurs in names or values).
    // Pure StaticString binary search: zero heap allocations, zero stdlib normalization (WASI-safe).
    // swiftformat:disable all
    private static let html5EntitiesTable: StaticString = """
    ~AElig \u{C6}~AMP &~Aacute \u{C1}~Abreve \u{102}~Acirc \u{C2}~Acy \u{410}~Afr \u{1D504}\
    ~Agrave \u{C0}~Alpha \u{391}~Amacr \u{100}~And \u{2A53}~Aogon \u{104}~Aopf \u{1D538}\
    ~ApplyFunction \u{2061}~Aring \u{C5}~Ascr \u{1D49C}~Assign \u{2254}~Atilde \u{C3}~Auml \u{C4}\
    ~Backslash \u{2216}~Barv \u{2AE7}~Barwed \u{2306}~Bcy \u{411}~Because \u{2235}~Bernoullis \u{212C}\
    ~Beta \u{392}~Bfr \u{1D505}~Bopf \u{1D539}~Breve \u{2D8}~Bscr \u{212C}~Bumpeq \u{224E}~CHcy \u{427}\
    ~COPY \u{A9}~Cacute \u{106}~Cap \u{22D2}~CapitalDifferentialD \u{2145}~Cayleys \u{212D}\
    ~Ccaron \u{10C}~Ccedil \u{C7}~Ccirc \u{108}~Cconint \u{2230}~Cdot \u{10A}~Cedilla \u{B8}\
    ~CenterDot \u{B7}~Cfr \u{212D}~Chi \u{3A7}~CircleDot \u{2299}~CircleMinus \u{2296}\
    ~CirclePlus \u{2295}~CircleTimes \u{2297}~ClockwiseContourIntegral \u{2232}\
    ~CloseCurlyDoubleQuote \u{201D}~CloseCurlyQuote \u{2019}~Colon \u{2237}~Colone \u{2A74}\
    ~Congruent \u{2261}~Conint \u{222F}~ContourIntegral \u{222E}~Copf \u{2102}~Coproduct \u{2210}\
    ~CounterClockwiseContourIntegral \u{2233}~Cross \u{2A2F}~Cscr \u{1D49E}~Cup \u{22D3}~CupCap \u{224D}\
    ~DD \u{2145}~DDotrahd \u{2911}~DJcy \u{402}~DScy \u{405}~DZcy \u{40F}~Dagger \u{2021}~Darr \u{21A1}\
    ~Dashv \u{2AE4}~Dcaron \u{10E}~Dcy \u{414}~Del \u{2207}~Delta \u{394}~Dfr \u{1D507}\
    ~DiacriticalAcute \u{B4}~DiacriticalDot \u{2D9}~DiacriticalDoubleAcute \u{2DD}~DiacriticalGrave `\
    ~DiacriticalTilde \u{2DC}~Diamond \u{22C4}~DifferentialD \u{2146}~Dopf \u{1D53B}~Dot \u{A8}\
    ~DotDot \u{20DC}~DotEqual \u{2250}~DoubleContourIntegral \u{222F}~DoubleDot \u{A8}\
    ~DoubleDownArrow \u{21D3}~DoubleLeftArrow \u{21D0}~DoubleLeftRightArrow \u{21D4}\
    ~DoubleLeftTee \u{2AE4}~DoubleLongLeftArrow \u{27F8}~DoubleLongLeftRightArrow \u{27FA}\
    ~DoubleLongRightArrow \u{27F9}~DoubleRightArrow \u{21D2}~DoubleRightTee \u{22A8}\
    ~DoubleUpArrow \u{21D1}~DoubleUpDownArrow \u{21D5}~DoubleVerticalBar \u{2225}~DownArrow \u{2193}\
    ~DownArrowBar \u{2913}~DownArrowUpArrow \u{21F5}~DownBreve \u{311}~DownLeftRightVector \u{2950}\
    ~DownLeftTeeVector \u{295E}~DownLeftVector \u{21BD}~DownLeftVectorBar \u{2956}\
    ~DownRightTeeVector \u{295F}~DownRightVector \u{21C1}~DownRightVectorBar \u{2957}~DownTee \u{22A4}\
    ~DownTeeArrow \u{21A7}~Downarrow \u{21D3}~Dscr \u{1D49F}~Dstrok \u{110}~ENG \u{14A}~ETH \u{D0}\
    ~Eacute \u{C9}~Ecaron \u{11A}~Ecirc \u{CA}~Ecy \u{42D}~Edot \u{116}~Efr \u{1D508}~Egrave \u{C8}\
    ~Element \u{2208}~Emacr \u{112}~EmptySmallSquare \u{25FB}~EmptyVerySmallSquare \u{25AB}\
    ~Eogon \u{118}~Eopf \u{1D53C}~Epsilon \u{395}~Equal \u{2A75}~EqualTilde \u{2242}\
    ~Equilibrium \u{21CC}~Escr \u{2130}~Esim \u{2A73}~Eta \u{397}~Euml \u{CB}~Exists \u{2203}\
    ~ExponentialE \u{2147}~Fcy \u{424}~Ffr \u{1D509}~FilledSmallSquare \u{25FC}\
    ~FilledVerySmallSquare \u{25AA}~Fopf \u{1D53D}~ForAll \u{2200}~Fouriertrf \u{2131}~Fscr \u{2131}\
    ~GJcy \u{403}~GT >~Gamma \u{393}~Gammad \u{3DC}~Gbreve \u{11E}~Gcedil \u{122}~Gcirc \u{11C}\
    ~Gcy \u{413}~Gdot \u{120}~Gfr \u{1D50A}~Gg \u{22D9}~Gopf \u{1D53E}~GreaterEqual \u{2265}\
    ~GreaterEqualLess \u{22DB}~GreaterFullEqual \u{2267}~GreaterGreater \u{2AA2}~GreaterLess \u{2277}\
    ~GreaterSlantEqual \u{2A7E}~GreaterTilde \u{2273}~Gscr \u{1D4A2}~Gt \u{226B}~HARDcy \u{42A}\
    ~Hacek \u{2C7}~Hat ^~Hcirc \u{124}~Hfr \u{210C}~HilbertSpace \u{210B}~Hopf \u{210D}\
    ~HorizontalLine \u{2500}~Hscr \u{210B}~Hstrok \u{126}~HumpDownHump \u{224E}~HumpEqual \u{224F}\
    ~IEcy \u{415}~IJlig \u{132}~IOcy \u{401}~Iacute \u{CD}~Icirc \u{CE}~Icy \u{418}~Idot \u{130}\
    ~Ifr \u{2111}~Igrave \u{CC}~Im \u{2111}~Imacr \u{12A}~ImaginaryI \u{2148}~Implies \u{21D2}\
    ~Int \u{222C}~Integral \u{222B}~Intersection \u{22C2}~InvisibleComma \u{2063}\
    ~InvisibleTimes \u{2062}~Iogon \u{12E}~Iopf \u{1D540}~Iota \u{399}~Iscr \u{2110}~Itilde \u{128}\
    ~Iukcy \u{406}~Iuml \u{CF}~Jcirc \u{134}~Jcy \u{419}~Jfr \u{1D50D}~Jopf \u{1D541}~Jscr \u{1D4A5}\
    ~Jsercy \u{408}~Jukcy \u{404}~KHcy \u{425}~KJcy \u{40C}~Kappa \u{39A}~Kcedil \u{136}~Kcy \u{41A}\
    ~Kfr \u{1D50E}~Kopf \u{1D542}~Kscr \u{1D4A6}~LJcy \u{409}~LT <~Lacute \u{139}~Lambda \u{39B}\
    ~Lang \u{27EA}~Laplacetrf \u{2112}~Larr \u{219E}~Lcaron \u{13D}~Lcedil \u{13B}~Lcy \u{41B}\
    ~LeftAngleBracket \u{27E8}~LeftArrow \u{2190}~LeftArrowBar \u{21E4}~LeftArrowRightArrow \u{21C6}\
    ~LeftCeiling \u{2308}~LeftDoubleBracket \u{27E6}~LeftDownTeeVector \u{2961}~LeftDownVector \u{21C3}\
    ~LeftDownVectorBar \u{2959}~LeftFloor \u{230A}~LeftRightArrow \u{2194}~LeftRightVector \u{294E}\
    ~LeftTee \u{22A3}~LeftTeeArrow \u{21A4}~LeftTeeVector \u{295A}~LeftTriangle \u{22B2}\
    ~LeftTriangleBar \u{29CF}~LeftTriangleEqual \u{22B4}~LeftUpDownVector \u{2951}\
    ~LeftUpTeeVector \u{2960}~LeftUpVector \u{21BF}~LeftUpVectorBar \u{2958}~LeftVector \u{21BC}\
    ~LeftVectorBar \u{2952}~Leftarrow \u{21D0}~Leftrightarrow \u{21D4}~LessEqualGreater \u{22DA}\
    ~LessFullEqual \u{2266}~LessGreater \u{2276}~LessLess \u{2AA1}~LessSlantEqual \u{2A7D}\
    ~LessTilde \u{2272}~Lfr \u{1D50F}~Ll \u{22D8}~Lleftarrow \u{21DA}~Lmidot \u{13F}\
    ~LongLeftArrow \u{27F5}~LongLeftRightArrow \u{27F7}~LongRightArrow \u{27F6}~Longleftarrow \u{27F8}\
    ~Longleftrightarrow \u{27FA}~Longrightarrow \u{27F9}~Lopf \u{1D543}~LowerLeftArrow \u{2199}\
    ~LowerRightArrow \u{2198}~Lscr \u{2112}~Lsh \u{21B0}~Lstrok \u{141}~Lt \u{226A}~Map \u{2905}\
    ~Mcy \u{41C}~MediumSpace \u{205F}~Mellintrf \u{2133}~Mfr \u{1D510}~MinusPlus \u{2213}~Mopf \u{1D544}\
    ~Mscr \u{2133}~Mu \u{39C}~NJcy \u{40A}~Nacute \u{143}~Ncaron \u{147}~Ncedil \u{145}~Ncy \u{41D}\
    ~NegativeMediumSpace \u{200B}~NegativeThickSpace \u{200B}~NegativeThinSpace \u{200B}\
    ~NegativeVeryThinSpace \u{200B}~NestedGreaterGreater \u{226B}~NestedLessLess \u{226A}~NewLine \u{A}\
    ~Nfr \u{1D511}~NoBreak \u{2060}~NonBreakingSpace \u{A0}~Nopf \u{2115}~Not \u{2AEC}\
    ~NotCongruent \u{2262}~NotCupCap \u{226D}~NotDoubleVerticalBar \u{2226}~NotElement \u{2209}\
    ~NotEqual \u{2260}~NotEqualTilde \u{2242}\u{338}~NotExists \u{2204}~NotGreater \u{226F}\
    ~NotGreaterEqual \u{2271}~NotGreaterFullEqual \u{2267}\u{338}~NotGreaterGreater \u{226B}\u{338}\
    ~NotGreaterLess \u{2279}~NotGreaterSlantEqual \u{2A7E}\u{338}~NotGreaterTilde \u{2275}\
    ~NotHumpDownHump \u{224E}\u{338}~NotHumpEqual \u{224F}\u{338}~NotLeftTriangle \u{22EA}\
    ~NotLeftTriangleBar \u{29CF}\u{338}~NotLeftTriangleEqual \u{22EC}~NotLess \u{226E}\
    ~NotLessEqual \u{2270}~NotLessGreater \u{2278}~NotLessLess \u{226A}\u{338}\
    ~NotLessSlantEqual \u{2A7D}\u{338}~NotLessTilde \u{2274}~NotNestedGreaterGreater \u{2AA2}\u{338}\
    ~NotNestedLessLess \u{2AA1}\u{338}~NotPrecedes \u{2280}~NotPrecedesEqual \u{2AAF}\u{338}\
    ~NotPrecedesSlantEqual \u{22E0}~NotReverseElement \u{220C}~NotRightTriangle \u{22EB}\
    ~NotRightTriangleBar \u{29D0}\u{338}~NotRightTriangleEqual \u{22ED}~NotSquareSubset \u{228F}\u{338}\
    ~NotSquareSubsetEqual \u{22E2}~NotSquareSuperset \u{2290}\u{338}~NotSquareSupersetEqual \u{22E3}\
    ~NotSubset \u{2282}\u{20D2}~NotSubsetEqual \u{2288}~NotSucceeds \u{2281}\
    ~NotSucceedsEqual \u{2AB0}\u{338}~NotSucceedsSlantEqual \u{22E1}~NotSucceedsTilde \u{227F}\u{338}\
    ~NotSuperset \u{2283}\u{20D2}~NotSupersetEqual \u{2289}~NotTilde \u{2241}~NotTildeEqual \u{2244}\
    ~NotTildeFullEqual \u{2247}~NotTildeTilde \u{2249}~NotVerticalBar \u{2224}~Nscr \u{1D4A9}\
    ~Ntilde \u{D1}~Nu \u{39D}~OElig \u{152}~Oacute \u{D3}~Ocirc \u{D4}~Ocy \u{41E}~Odblac \u{150}\
    ~Ofr \u{1D512}~Ograve \u{D2}~Omacr \u{14C}~Omega \u{3A9}~Omicron \u{39F}~Oopf \u{1D546}\
    ~OpenCurlyDoubleQuote \u{201C}~OpenCurlyQuote \u{2018}~Or \u{2A54}~Oscr \u{1D4AA}~Oslash \u{D8}\
    ~Otilde \u{D5}~Otimes \u{2A37}~Ouml \u{D6}~OverBar \u{203E}~OverBrace \u{23DE}~OverBracket \u{23B4}\
    ~OverParenthesis \u{23DC}~PartialD \u{2202}~Pcy \u{41F}~Pfr \u{1D513}~Phi \u{3A6}~Pi \u{3A0}\
    ~PlusMinus \u{B1}~Poincareplane \u{210C}~Popf \u{2119}~Pr \u{2ABB}~Precedes \u{227A}\
    ~PrecedesEqual \u{2AAF}~PrecedesSlantEqual \u{227C}~PrecedesTilde \u{227E}~Prime \u{2033}\
    ~Product \u{220F}~Proportion \u{2237}~Proportional \u{221D}~Pscr \u{1D4AB}~Psi \u{3A8}~QUOT \u{22}\
    ~Qfr \u{1D514}~Qopf \u{211A}~Qscr \u{1D4AC}~RBarr \u{2910}~REG \u{AE}~Racute \u{154}~Rang \u{27EB}\
    ~Rarr \u{21A0}~Rarrtl \u{2916}~Rcaron \u{158}~Rcedil \u{156}~Rcy \u{420}~Re \u{211C}\
    ~ReverseElement \u{220B}~ReverseEquilibrium \u{21CB}~ReverseUpEquilibrium \u{296F}~Rfr \u{211C}\
    ~Rho \u{3A1}~RightAngleBracket \u{27E9}~RightArrow \u{2192}~RightArrowBar \u{21E5}\
    ~RightArrowLeftArrow \u{21C4}~RightCeiling \u{2309}~RightDoubleBracket \u{27E7}\
    ~RightDownTeeVector \u{295D}~RightDownVector \u{21C2}~RightDownVectorBar \u{2955}\
    ~RightFloor \u{230B}~RightTee \u{22A2}~RightTeeArrow \u{21A6}~RightTeeVector \u{295B}\
    ~RightTriangle \u{22B3}~RightTriangleBar \u{29D0}~RightTriangleEqual \u{22B5}\
    ~RightUpDownVector \u{294F}~RightUpTeeVector \u{295C}~RightUpVector \u{21BE}\
    ~RightUpVectorBar \u{2954}~RightVector \u{21C0}~RightVectorBar \u{2953}~Rightarrow \u{21D2}\
    ~Ropf \u{211D}~RoundImplies \u{2970}~Rrightarrow \u{21DB}~Rscr \u{211B}~Rsh \u{21B1}\
    ~RuleDelayed \u{29F4}~SHCHcy \u{429}~SHcy \u{428}~SOFTcy \u{42C}~Sacute \u{15A}~Sc \u{2ABC}\
    ~Scaron \u{160}~Scedil \u{15E}~Scirc \u{15C}~Scy \u{421}~Sfr \u{1D516}~ShortDownArrow \u{2193}\
    ~ShortLeftArrow \u{2190}~ShortRightArrow \u{2192}~ShortUpArrow \u{2191}~Sigma \u{3A3}\
    ~SmallCircle \u{2218}~Sopf \u{1D54A}~Sqrt \u{221A}~Square \u{25A1}~SquareIntersection \u{2293}\
    ~SquareSubset \u{228F}~SquareSubsetEqual \u{2291}~SquareSuperset \u{2290}\
    ~SquareSupersetEqual \u{2292}~SquareUnion \u{2294}~Sscr \u{1D4AE}~Star \u{22C6}~Sub \u{22D0}\
    ~Subset \u{22D0}~SubsetEqual \u{2286}~Succeeds \u{227B}~SucceedsEqual \u{2AB0}\
    ~SucceedsSlantEqual \u{227D}~SucceedsTilde \u{227F}~SuchThat \u{220B}~Sum \u{2211}~Sup \u{22D1}\
    ~Superset \u{2283}~SupersetEqual \u{2287}~Supset \u{22D1}~THORN \u{DE}~TRADE \u{2122}~TSHcy \u{40B}\
    ~TScy \u{426}~Tab \u{9}~Tau \u{3A4}~Tcaron \u{164}~Tcedil \u{162}~Tcy \u{422}~Tfr \u{1D517}\
    ~Therefore \u{2234}~Theta \u{398}~ThickSpace \u{205F}\u{200A}~ThinSpace \u{2009}~Tilde \u{223C}\
    ~TildeEqual \u{2243}~TildeFullEqual \u{2245}~TildeTilde \u{2248}~Topf \u{1D54B}~TripleDot \u{20DB}\
    ~Tscr \u{1D4AF}~Tstrok \u{166}~Uacute \u{DA}~Uarr \u{219F}~Uarrocir \u{2949}~Ubrcy \u{40E}\
    ~Ubreve \u{16C}~Ucirc \u{DB}~Ucy \u{423}~Udblac \u{170}~Ufr \u{1D518}~Ugrave \u{D9}~Umacr \u{16A}\
    ~UnderBar _~UnderBrace \u{23DF}~UnderBracket \u{23B5}~UnderParenthesis \u{23DD}~Union \u{22C3}\
    ~UnionPlus \u{228E}~Uogon \u{172}~Uopf \u{1D54C}~UpArrow \u{2191}~UpArrowBar \u{2912}\
    ~UpArrowDownArrow \u{21C5}~UpDownArrow \u{2195}~UpEquilibrium \u{296E}~UpTee \u{22A5}\
    ~UpTeeArrow \u{21A5}~Uparrow \u{21D1}~Updownarrow \u{21D5}~UpperLeftArrow \u{2196}\
    ~UpperRightArrow \u{2197}~Upsi \u{3D2}~Upsilon \u{3A5}~Uring \u{16E}~Uscr \u{1D4B0}~Utilde \u{168}\
    ~Uuml \u{DC}~VDash \u{22AB}~Vbar \u{2AEB}~Vcy \u{412}~Vdash \u{22A9}~Vdashl \u{2AE6}~Vee \u{22C1}\
    ~Verbar \u{2016}~Vert \u{2016}~VerticalBar \u{2223}~VerticalLine |~VerticalSeparator \u{2758}\
    ~VerticalTilde \u{2240}~VeryThinSpace \u{200A}~Vfr \u{1D519}~Vopf \u{1D54D}~Vscr \u{1D4B1}\
    ~Vvdash \u{22AA}~Wcirc \u{174}~Wedge \u{22C0}~Wfr \u{1D51A}~Wopf \u{1D54E}~Wscr \u{1D4B2}\
    ~Xfr \u{1D51B}~Xi \u{39E}~Xopf \u{1D54F}~Xscr \u{1D4B3}~YAcy \u{42F}~YIcy \u{407}~YUcy \u{42E}\
    ~Yacute \u{DD}~Ycirc \u{176}~Ycy \u{42B}~Yfr \u{1D51C}~Yopf \u{1D550}~Yscr \u{1D4B4}~Yuml \u{178}\
    ~ZHcy \u{416}~Zacute \u{179}~Zcaron \u{17D}~Zcy \u{417}~Zdot \u{17B}~ZeroWidthSpace \u{200B}\
    ~Zeta \u{396}~Zfr \u{2128}~Zopf \u{2124}~Zscr \u{1D4B5}~aacute \u{E1}~abreve \u{103}~ac \u{223E}\
    ~acE \u{223E}\u{333}~acd \u{223F}~acirc \u{E2}~acute \u{B4}~acy \u{430}~aelig \u{E6}~af \u{2061}\
    ~afr \u{1D51E}~agrave \u{E0}~alefsym \u{2135}~aleph \u{2135}~alpha \u{3B1}~amacr \u{101}\
    ~amalg \u{2A3F}~amp &~and \u{2227}~andand \u{2A55}~andd \u{2A5C}~andslope \u{2A58}~andv \u{2A5A}\
    ~ang \u{2220}~ange \u{29A4}~angle \u{2220}~angmsd \u{2221}~angmsdaa \u{29A8}~angmsdab \u{29A9}\
    ~angmsdac \u{29AA}~angmsdad \u{29AB}~angmsdae \u{29AC}~angmsdaf \u{29AD}~angmsdag \u{29AE}\
    ~angmsdah \u{29AF}~angrt \u{221F}~angrtvb \u{22BE}~angrtvbd \u{299D}~angsph \u{2222}~angst \u{C5}\
    ~angzarr \u{237C}~aogon \u{105}~aopf \u{1D552}~ap \u{2248}~apE \u{2A70}~apacir \u{2A6F}~ape \u{224A}\
    ~apid \u{224B}~apos '~approx \u{2248}~approxeq \u{224A}~aring \u{E5}~ascr \u{1D4B6}~ast *\
    ~asymp \u{2248}~asympeq \u{224D}~atilde \u{E3}~auml \u{E4}~awconint \u{2233}~awint \u{2A11}\
    ~bNot \u{2AED}~backcong \u{224C}~backepsilon \u{3F6}~backprime \u{2035}~backsim \u{223D}\
    ~backsimeq \u{22CD}~barvee \u{22BD}~barwed \u{2305}~barwedge \u{2305}~bbrk \u{23B5}\
    ~bbrktbrk \u{23B6}~bcong \u{224C}~bcy \u{431}~bdquo \u{201E}~becaus \u{2235}~because \u{2235}\
    ~bemptyv \u{29B0}~bepsi \u{3F6}~bernou \u{212C}~beta \u{3B2}~beth \u{2136}~between \u{226C}\
    ~bfr \u{1D51F}~bigcap \u{22C2}~bigcirc \u{25EF}~bigcup \u{22C3}~bigodot \u{2A00}~bigoplus \u{2A01}\
    ~bigotimes \u{2A02}~bigsqcup \u{2A06}~bigstar \u{2605}~bigtriangledown \u{25BD}\
    ~bigtriangleup \u{25B3}~biguplus \u{2A04}~bigvee \u{22C1}~bigwedge \u{22C0}~bkarow \u{290D}\
    ~blacklozenge \u{29EB}~blacksquare \u{25AA}~blacktriangle \u{25B4}~blacktriangledown \u{25BE}\
    ~blacktriangleleft \u{25C2}~blacktriangleright \u{25B8}~blank \u{2423}~blk12 \u{2592}~blk14 \u{2591}\
    ~blk34 \u{2593}~block \u{2588}~bne =\u{20E5}~bnequiv \u{2261}\u{20E5}~bnot \u{2310}~bopf \u{1D553}\
    ~bot \u{22A5}~bottom \u{22A5}~bowtie \u{22C8}~boxDL \u{2557}~boxDR \u{2554}~boxDl \u{2556}\
    ~boxDr \u{2553}~boxH \u{2550}~boxHD \u{2566}~boxHU \u{2569}~boxHd \u{2564}~boxHu \u{2567}\
    ~boxUL \u{255D}~boxUR \u{255A}~boxUl \u{255C}~boxUr \u{2559}~boxV \u{2551}~boxVH \u{256C}\
    ~boxVL \u{2563}~boxVR \u{2560}~boxVh \u{256B}~boxVl \u{2562}~boxVr \u{255F}~boxbox \u{29C9}\
    ~boxdL \u{2555}~boxdR \u{2552}~boxdl \u{2510}~boxdr \u{250C}~boxh \u{2500}~boxhD \u{2565}\
    ~boxhU \u{2568}~boxhd \u{252C}~boxhu \u{2534}~boxminus \u{229F}~boxplus \u{229E}~boxtimes \u{22A0}\
    ~boxuL \u{255B}~boxuR \u{2558}~boxul \u{2518}~boxur \u{2514}~boxv \u{2502}~boxvH \u{256A}\
    ~boxvL \u{2561}~boxvR \u{255E}~boxvh \u{253C}~boxvl \u{2524}~boxvr \u{251C}~bprime \u{2035}\
    ~breve \u{2D8}~brvbar \u{A6}~bscr \u{1D4B7}~bsemi \u{204F}~bsim \u{223D}~bsime \u{22CD}~bsol \u{5C}\
    ~bsolb \u{29C5}~bsolhsub \u{27C8}~bull \u{2022}~bullet \u{2022}~bump \u{224E}~bumpE \u{2AAE}\
    ~bumpe \u{224F}~bumpeq \u{224F}~cacute \u{107}~cap \u{2229}~capand \u{2A44}~capbrcup \u{2A49}\
    ~capcap \u{2A4B}~capcup \u{2A47}~capdot \u{2A40}~caps \u{2229}\u{FE00}~caret \u{2041}~caron \u{2C7}\
    ~ccaps \u{2A4D}~ccaron \u{10D}~ccedil \u{E7}~ccirc \u{109}~ccups \u{2A4C}~ccupssm \u{2A50}\
    ~cdot \u{10B}~cedil \u{B8}~cemptyv \u{29B2}~cent \u{A2}~centerdot \u{B7}~cfr \u{1D520}~chcy \u{447}\
    ~check \u{2713}~checkmark \u{2713}~chi \u{3C7}~cir \u{25CB}~cirE \u{29C3}~circ \u{2C6}\
    ~circeq \u{2257}~circlearrowleft \u{21BA}~circlearrowright \u{21BB}~circledR \u{AE}\
    ~circledS \u{24C8}~circledast \u{229B}~circledcirc \u{229A}~circleddash \u{229D}~cire \u{2257}\
    ~cirfnint \u{2A10}~cirmid \u{2AEF}~cirscir \u{29C2}~clubs \u{2663}~clubsuit \u{2663}~colon :\
    ~colone \u{2254}~coloneq \u{2254}~comma ,~commat @~comp \u{2201}~compfn \u{2218}~complement \u{2201}\
    ~complexes \u{2102}~cong \u{2245}~congdot \u{2A6D}~conint \u{222E}~copf \u{1D554}~coprod \u{2210}\
    ~copy \u{A9}~copysr \u{2117}~crarr \u{21B5}~cross \u{2717}~cscr \u{1D4B8}~csub \u{2ACF}\
    ~csube \u{2AD1}~csup \u{2AD0}~csupe \u{2AD2}~ctdot \u{22EF}~cudarrl \u{2938}~cudarrr \u{2935}\
    ~cuepr \u{22DE}~cuesc \u{22DF}~cularr \u{21B6}~cularrp \u{293D}~cup \u{222A}~cupbrcap \u{2A48}\
    ~cupcap \u{2A46}~cupcup \u{2A4A}~cupdot \u{228D}~cupor \u{2A45}~cups \u{222A}\u{FE00}\
    ~curarr \u{21B7}~curarrm \u{293C}~curlyeqprec \u{22DE}~curlyeqsucc \u{22DF}~curlyvee \u{22CE}\
    ~curlywedge \u{22CF}~curren \u{A4}~curvearrowleft \u{21B6}~curvearrowright \u{21B7}~cuvee \u{22CE}\
    ~cuwed \u{22CF}~cwconint \u{2232}~cwint \u{2231}~cylcty \u{232D}~dArr \u{21D3}~dHar \u{2965}\
    ~dagger \u{2020}~daleth \u{2138}~darr \u{2193}~dash \u{2010}~dashv \u{22A3}~dbkarow \u{290F}\
    ~dblac \u{2DD}~dcaron \u{10F}~dcy \u{434}~dd \u{2146}~ddagger \u{2021}~ddarr \u{21CA}\
    ~ddotseq \u{2A77}~deg \u{B0}~delta \u{3B4}~demptyv \u{29B1}~dfisht \u{297F}~dfr \u{1D521}\
    ~dharl \u{21C3}~dharr \u{21C2}~diam \u{22C4}~diamond \u{22C4}~diamondsuit \u{2666}~diams \u{2666}\
    ~die \u{A8}~digamma \u{3DD}~disin \u{22F2}~div \u{F7}~divide \u{F7}~divideontimes \u{22C7}\
    ~divonx \u{22C7}~djcy \u{452}~dlcorn \u{231E}~dlcrop \u{230D}~dollar $~dopf \u{1D555}~dot \u{2D9}\
    ~doteq \u{2250}~doteqdot \u{2251}~dotminus \u{2238}~dotplus \u{2214}~dotsquare \u{22A1}\
    ~doublebarwedge \u{2306}~downarrow \u{2193}~downdownarrows \u{21CA}~downharpoonleft \u{21C3}\
    ~downharpoonright \u{21C2}~drbkarow \u{2910}~drcorn \u{231F}~drcrop \u{230C}~dscr \u{1D4B9}\
    ~dscy \u{455}~dsol \u{29F6}~dstrok \u{111}~dtdot \u{22F1}~dtri \u{25BF}~dtrif \u{25BE}\
    ~duarr \u{21F5}~duhar \u{296F}~dwangle \u{29A6}~dzcy \u{45F}~dzigrarr \u{27FF}~eDDot \u{2A77}\
    ~eDot \u{2251}~eacute \u{E9}~easter \u{2A6E}~ecaron \u{11B}~ecir \u{2256}~ecirc \u{EA}\
    ~ecolon \u{2255}~ecy \u{44D}~edot \u{117}~ee \u{2147}~efDot \u{2252}~efr \u{1D522}~eg \u{2A9A}\
    ~egrave \u{E8}~egs \u{2A96}~egsdot \u{2A98}~el \u{2A99}~elinters \u{23E7}~ell \u{2113}~els \u{2A95}\
    ~elsdot \u{2A97}~emacr \u{113}~empty \u{2205}~emptyset \u{2205}~emptyv \u{2205}~emsp \u{2003}\
    ~emsp13 \u{2004}~emsp14 \u{2005}~eng \u{14B}~ensp \u{2002}~eogon \u{119}~eopf \u{1D556}\
    ~epar \u{22D5}~eparsl \u{29E3}~eplus \u{2A71}~epsi \u{3B5}~epsilon \u{3B5}~epsiv \u{3F5}\
    ~eqcirc \u{2256}~eqcolon \u{2255}~eqsim \u{2242}~eqslantgtr \u{2A96}~eqslantless \u{2A95}~equals =\
    ~equest \u{225F}~equiv \u{2261}~equivDD \u{2A78}~eqvparsl \u{29E5}~erDot \u{2253}~erarr \u{2971}\
    ~escr \u{212F}~esdot \u{2250}~esim \u{2242}~eta \u{3B7}~eth \u{F0}~euml \u{EB}~euro \u{20AC}~excl !\
    ~exist \u{2203}~expectation \u{2130}~exponentiale \u{2147}~fallingdotseq \u{2252}~fcy \u{444}\
    ~female \u{2640}~ffilig \u{FB03}~fflig \u{FB00}~ffllig \u{FB04}~ffr \u{1D523}~filig \u{FB01}\
    ~fjlig fj~flat \u{266D}~fllig \u{FB02}~fltns \u{25B1}~fnof \u{192}~fopf \u{1D557}~forall \u{2200}\
    ~fork \u{22D4}~forkv \u{2AD9}~fpartint \u{2A0D}~frac12 \u{BD}~frac13 \u{2153}~frac14 \u{BC}\
    ~frac15 \u{2155}~frac16 \u{2159}~frac18 \u{215B}~frac23 \u{2154}~frac25 \u{2156}~frac34 \u{BE}\
    ~frac35 \u{2157}~frac38 \u{215C}~frac45 \u{2158}~frac56 \u{215A}~frac58 \u{215D}~frac78 \u{215E}\
    ~frasl \u{2044}~frown \u{2322}~fscr \u{1D4BB}~gE \u{2267}~gEl \u{2A8C}~gacute \u{1F5}~gamma \u{3B3}\
    ~gammad \u{3DD}~gap \u{2A86}~gbreve \u{11F}~gcirc \u{11D}~gcy \u{433}~gdot \u{121}~ge \u{2265}\
    ~gel \u{22DB}~geq \u{2265}~geqq \u{2267}~geqslant \u{2A7E}~ges \u{2A7E}~gescc \u{2AA9}\
    ~gesdot \u{2A80}~gesdoto \u{2A82}~gesdotol \u{2A84}~gesl \u{22DB}\u{FE00}~gesles \u{2A94}\
    ~gfr \u{1D524}~gg \u{226B}~ggg \u{22D9}~gimel \u{2137}~gjcy \u{453}~gl \u{2277}~glE \u{2A92}\
    ~gla \u{2AA5}~glj \u{2AA4}~gnE \u{2269}~gnap \u{2A8A}~gnapprox \u{2A8A}~gne \u{2A88}~gneq \u{2A88}\
    ~gneqq \u{2269}~gnsim \u{22E7}~gopf \u{1D558}~grave `~gscr \u{210A}~gsim \u{2273}~gsime \u{2A8E}\
    ~gsiml \u{2A90}~gt >~gtcc \u{2AA7}~gtcir \u{2A7A}~gtdot \u{22D7}~gtlPar \u{2995}~gtquest \u{2A7C}\
    ~gtrapprox \u{2A86}~gtrarr \u{2978}~gtrdot \u{22D7}~gtreqless \u{22DB}~gtreqqless \u{2A8C}\
    ~gtrless \u{2277}~gtrsim \u{2273}~gvertneqq \u{2269}\u{FE00}~gvnE \u{2269}\u{FE00}~hArr \u{21D4}\
    ~hairsp \u{200A}~half \u{BD}~hamilt \u{210B}~hardcy \u{44A}~harr \u{2194}~harrcir \u{2948}\
    ~harrw \u{21AD}~hbar \u{210F}~hcirc \u{125}~hearts \u{2665}~heartsuit \u{2665}~hellip \u{2026}\
    ~hercon \u{22B9}~hfr \u{1D525}~hksearow \u{2925}~hkswarow \u{2926}~hoarr \u{21FF}~homtht \u{223B}\
    ~hookleftarrow \u{21A9}~hookrightarrow \u{21AA}~hopf \u{1D559}~horbar \u{2015}~hscr \u{1D4BD}\
    ~hslash \u{210F}~hstrok \u{127}~hybull \u{2043}~hyphen \u{2010}~iacute \u{ED}~ic \u{2063}\
    ~icirc \u{EE}~icy \u{438}~iecy \u{435}~iexcl \u{A1}~iff \u{21D4}~ifr \u{1D526}~igrave \u{EC}\
    ~ii \u{2148}~iiiint \u{2A0C}~iiint \u{222D}~iinfin \u{29DC}~iiota \u{2129}~ijlig \u{133}\
    ~imacr \u{12B}~image \u{2111}~imagline \u{2110}~imagpart \u{2111}~imath \u{131}~imof \u{22B7}\
    ~imped \u{1B5}~in \u{2208}~incare \u{2105}~infin \u{221E}~infintie \u{29DD}~inodot \u{131}\
    ~int \u{222B}~intcal \u{22BA}~integers \u{2124}~intercal \u{22BA}~intlarhk \u{2A17}~intprod \u{2A3C}\
    ~iocy \u{451}~iogon \u{12F}~iopf \u{1D55A}~iota \u{3B9}~iprod \u{2A3C}~iquest \u{BF}~iscr \u{1D4BE}\
    ~isin \u{2208}~isinE \u{22F9}~isindot \u{22F5}~isins \u{22F4}~isinsv \u{22F3}~isinv \u{2208}\
    ~it \u{2062}~itilde \u{129}~iukcy \u{456}~iuml \u{EF}~jcirc \u{135}~jcy \u{439}~jfr \u{1D527}\
    ~jmath \u{237}~jopf \u{1D55B}~jscr \u{1D4BF}~jsercy \u{458}~jukcy \u{454}~kappa \u{3BA}\
    ~kappav \u{3F0}~kcedil \u{137}~kcy \u{43A}~kfr \u{1D528}~kgreen \u{138}~khcy \u{445}~kjcy \u{45C}\
    ~kopf \u{1D55C}~kscr \u{1D4C0}~lAarr \u{21DA}~lArr \u{21D0}~lAtail \u{291B}~lBarr \u{290E}\
    ~lE \u{2266}~lEg \u{2A8B}~lHar \u{2962}~lacute \u{13A}~laemptyv \u{29B4}~lagran \u{2112}\
    ~lambda \u{3BB}~lang \u{27E8}~langd \u{2991}~langle \u{27E8}~lap \u{2A85}~laquo \u{AB}~larr \u{2190}\
    ~larrb \u{21E4}~larrbfs \u{291F}~larrfs \u{291D}~larrhk \u{21A9}~larrlp \u{21AB}~larrpl \u{2939}\
    ~larrsim \u{2973}~larrtl \u{21A2}~lat \u{2AAB}~latail \u{2919}~late \u{2AAD}~lates \u{2AAD}\u{FE00}\
    ~lbarr \u{290C}~lbbrk \u{2772}~lbrace {~lbrack [~lbrke \u{298B}~lbrksld \u{298F}~lbrkslu \u{298D}\
    ~lcaron \u{13E}~lcedil \u{13C}~lceil \u{2308}~lcub {~lcy \u{43B}~ldca \u{2936}~ldquo \u{201C}\
    ~ldquor \u{201E}~ldrdhar \u{2967}~ldrushar \u{294B}~ldsh \u{21B2}~le \u{2264}~leftarrow \u{2190}\
    ~leftarrowtail \u{21A2}~leftharpoondown \u{21BD}~leftharpoonup \u{21BC}~leftleftarrows \u{21C7}\
    ~leftrightarrow \u{2194}~leftrightarrows \u{21C6}~leftrightharpoons \u{21CB}\
    ~leftrightsquigarrow \u{21AD}~leftthreetimes \u{22CB}~leg \u{22DA}~leq \u{2264}~leqq \u{2266}\
    ~leqslant \u{2A7D}~les \u{2A7D}~lescc \u{2AA8}~lesdot \u{2A7F}~lesdoto \u{2A81}~lesdotor \u{2A83}\
    ~lesg \u{22DA}\u{FE00}~lesges \u{2A93}~lessapprox \u{2A85}~lessdot \u{22D6}~lesseqgtr \u{22DA}\
    ~lesseqqgtr \u{2A8B}~lessgtr \u{2276}~lesssim \u{2272}~lfisht \u{297C}~lfloor \u{230A}~lfr \u{1D529}\
    ~lg \u{2276}~lgE \u{2A91}~lhard \u{21BD}~lharu \u{21BC}~lharul \u{296A}~lhblk \u{2584}~ljcy \u{459}\
    ~ll \u{226A}~llarr \u{21C7}~llcorner \u{231E}~llhard \u{296B}~lltri \u{25FA}~lmidot \u{140}\
    ~lmoust \u{23B0}~lmoustache \u{23B0}~lnE \u{2268}~lnap \u{2A89}~lnapprox \u{2A89}~lne \u{2A87}\
    ~lneq \u{2A87}~lneqq \u{2268}~lnsim \u{22E6}~loang \u{27EC}~loarr \u{21FD}~lobrk \u{27E6}\
    ~longleftarrow \u{27F5}~longleftrightarrow \u{27F7}~longmapsto \u{27FC}~longrightarrow \u{27F6}\
    ~looparrowleft \u{21AB}~looparrowright \u{21AC}~lopar \u{2985}~lopf \u{1D55D}~loplus \u{2A2D}\
    ~lotimes \u{2A34}~lowast \u{2217}~lowbar _~loz \u{25CA}~lozenge \u{25CA}~lozf \u{29EB}~lpar (\
    ~lparlt \u{2993}~lrarr \u{21C6}~lrcorner \u{231F}~lrhar \u{21CB}~lrhard \u{296D}~lrm \u{200E}\
    ~lrtri \u{22BF}~lsaquo \u{2039}~lscr \u{1D4C1}~lsh \u{21B0}~lsim \u{2272}~lsime \u{2A8D}\
    ~lsimg \u{2A8F}~lsqb [~lsquo \u{2018}~lsquor \u{201A}~lstrok \u{142}~lt <~ltcc \u{2AA6}\
    ~ltcir \u{2A79}~ltdot \u{22D6}~lthree \u{22CB}~ltimes \u{22C9}~ltlarr \u{2976}~ltquest \u{2A7B}\
    ~ltrPar \u{2996}~ltri \u{25C3}~ltrie \u{22B4}~ltrif \u{25C2}~lurdshar \u{294A}~luruhar \u{2966}\
    ~lvertneqq \u{2268}\u{FE00}~lvnE \u{2268}\u{FE00}~mDDot \u{223A}~macr \u{AF}~male \u{2642}\
    ~malt \u{2720}~maltese \u{2720}~map \u{21A6}~mapsto \u{21A6}~mapstodown \u{21A7}~mapstoleft \u{21A4}\
    ~mapstoup \u{21A5}~marker \u{25AE}~mcomma \u{2A29}~mcy \u{43C}~mdash \u{2014}~measuredangle \u{2221}\
    ~mfr \u{1D52A}~mho \u{2127}~micro \u{B5}~mid \u{2223}~midast *~midcir \u{2AF0}~middot \u{B7}\
    ~minus \u{2212}~minusb \u{229F}~minusd \u{2238}~minusdu \u{2A2A}~mlcp \u{2ADB}~mldr \u{2026}\
    ~mnplus \u{2213}~models \u{22A7}~mopf \u{1D55E}~mp \u{2213}~mscr \u{1D4C2}~mstpos \u{223E}\
    ~mu \u{3BC}~multimap \u{22B8}~mumap \u{22B8}~nGg \u{22D9}\u{338}~nGt \u{226B}\u{20D2}\
    ~nGtv \u{226B}\u{338}~nLeftarrow \u{21CD}~nLeftrightarrow \u{21CE}~nLl \u{22D8}\u{338}\
    ~nLt \u{226A}\u{20D2}~nLtv \u{226A}\u{338}~nRightarrow \u{21CF}~nVDash \u{22AF}~nVdash \u{22AE}\
    ~nabla \u{2207}~nacute \u{144}~nang \u{2220}\u{20D2}~nap \u{2249}~napE \u{2A70}\u{338}\
    ~napid \u{224B}\u{338}~napos \u{149}~napprox \u{2249}~natur \u{266E}~natural \u{266E}\
    ~naturals \u{2115}~nbsp \u{A0}~nbump \u{224E}\u{338}~nbumpe \u{224F}\u{338}~ncap \u{2A43}\
    ~ncaron \u{148}~ncedil \u{146}~ncong \u{2247}~ncongdot \u{2A6D}\u{338}~ncup \u{2A42}~ncy \u{43D}\
    ~ndash \u{2013}~ne \u{2260}~neArr \u{21D7}~nearhk \u{2924}~nearr \u{2197}~nearrow \u{2197}\
    ~nedot \u{2250}\u{338}~nequiv \u{2262}~nesear \u{2928}~nesim \u{2242}\u{338}~nexist \u{2204}\
    ~nexists \u{2204}~nfr \u{1D52B}~ngE \u{2267}\u{338}~nge \u{2271}~ngeq \u{2271}~ngeqq \u{2267}\u{338}\
    ~ngeqslant \u{2A7E}\u{338}~nges \u{2A7E}\u{338}~ngsim \u{2275}~ngt \u{226F}~ngtr \u{226F}\
    ~nhArr \u{21CE}~nharr \u{21AE}~nhpar \u{2AF2}~ni \u{220B}~nis \u{22FC}~nisd \u{22FA}~niv \u{220B}\
    ~njcy \u{45A}~nlArr \u{21CD}~nlE \u{2266}\u{338}~nlarr \u{219A}~nldr \u{2025}~nle \u{2270}\
    ~nleftarrow \u{219A}~nleftrightarrow \u{21AE}~nleq \u{2270}~nleqq \u{2266}\u{338}\
    ~nleqslant \u{2A7D}\u{338}~nles \u{2A7D}\u{338}~nless \u{226E}~nlsim \u{2274}~nlt \u{226E}\
    ~nltri \u{22EA}~nltrie \u{22EC}~nmid \u{2224}~nopf \u{1D55F}~not \u{AC}~notin \u{2209}\
    ~notinE \u{22F9}\u{338}~notindot \u{22F5}\u{338}~notinva \u{2209}~notinvb \u{22F7}~notinvc \u{22F6}\
    ~notni \u{220C}~notniva \u{220C}~notnivb \u{22FE}~notnivc \u{22FD}~npar \u{2226}~nparallel \u{2226}\
    ~nparsl \u{2AFD}\u{20E5}~npart \u{2202}\u{338}~npolint \u{2A14}~npr \u{2280}~nprcue \u{22E0}\
    ~npre \u{2AAF}\u{338}~nprec \u{2280}~npreceq \u{2AAF}\u{338}~nrArr \u{21CF}~nrarr \u{219B}\
    ~nrarrc \u{2933}\u{338}~nrarrw \u{219D}\u{338}~nrightarrow \u{219B}~nrtri \u{22EB}~nrtrie \u{22ED}\
    ~nsc \u{2281}~nsccue \u{22E1}~nsce \u{2AB0}\u{338}~nscr \u{1D4C3}~nshortmid \u{2224}\
    ~nshortparallel \u{2226}~nsim \u{2241}~nsime \u{2244}~nsimeq \u{2244}~nsmid \u{2224}~nspar \u{2226}\
    ~nsqsube \u{22E2}~nsqsupe \u{22E3}~nsub \u{2284}~nsubE \u{2AC5}\u{338}~nsube \u{2288}\
    ~nsubset \u{2282}\u{20D2}~nsubseteq \u{2288}~nsubseteqq \u{2AC5}\u{338}~nsucc \u{2281}\
    ~nsucceq \u{2AB0}\u{338}~nsup \u{2285}~nsupE \u{2AC6}\u{338}~nsupe \u{2289}~nsupset \u{2283}\u{20D2}\
    ~nsupseteq \u{2289}~nsupseteqq \u{2AC6}\u{338}~ntgl \u{2279}~ntilde \u{F1}~ntlg \u{2278}\
    ~ntriangleleft \u{22EA}~ntrianglelefteq \u{22EC}~ntriangleright \u{22EB}~ntrianglerighteq \u{22ED}\
    ~nu \u{3BD}~num #~numero \u{2116}~numsp \u{2007}~nvDash \u{22AD}~nvHarr \u{2904}\
    ~nvap \u{224D}\u{20D2}~nvdash \u{22AC}~nvge \u{2265}\u{20D2}~nvgt >\u{20D2}~nvinfin \u{29DE}\
    ~nvlArr \u{2902}~nvle \u{2264}\u{20D2}~nvlt <\u{20D2}~nvltrie \u{22B4}\u{20D2}~nvrArr \u{2903}\
    ~nvrtrie \u{22B5}\u{20D2}~nvsim \u{223C}\u{20D2}~nwArr \u{21D6}~nwarhk \u{2923}~nwarr \u{2196}\
    ~nwarrow \u{2196}~nwnear \u{2927}~oS \u{24C8}~oacute \u{F3}~oast \u{229B}~ocir \u{229A}~ocirc \u{F4}\
    ~ocy \u{43E}~odash \u{229D}~odblac \u{151}~odiv \u{2A38}~odot \u{2299}~odsold \u{29BC}~oelig \u{153}\
    ~ofcir \u{29BF}~ofr \u{1D52C}~ogon \u{2DB}~ograve \u{F2}~ogt \u{29C1}~ohbar \u{29B5}~ohm \u{3A9}\
    ~oint \u{222E}~olarr \u{21BA}~olcir \u{29BE}~olcross \u{29BB}~oline \u{203E}~olt \u{29C0}\
    ~omacr \u{14D}~omega \u{3C9}~omicron \u{3BF}~omid \u{29B6}~ominus \u{2296}~oopf \u{1D560}\
    ~opar \u{29B7}~operp \u{29B9}~oplus \u{2295}~or \u{2228}~orarr \u{21BB}~ord \u{2A5D}~order \u{2134}\
    ~orderof \u{2134}~ordf \u{AA}~ordm \u{BA}~origof \u{22B6}~oror \u{2A56}~orslope \u{2A57}\
    ~orv \u{2A5B}~oscr \u{2134}~oslash \u{F8}~osol \u{2298}~otilde \u{F5}~otimes \u{2297}\
    ~otimesas \u{2A36}~ouml \u{F6}~ovbar \u{233D}~par \u{2225}~para \u{B6}~parallel \u{2225}\
    ~parsim \u{2AF3}~parsl \u{2AFD}~part \u{2202}~pcy \u{43F}~percnt %~period .~permil \u{2030}\
    ~perp \u{22A5}~pertenk \u{2031}~pfr \u{1D52D}~phi \u{3C6}~phiv \u{3D5}~phmmat \u{2133}\
    ~phone \u{260E}~pi \u{3C0}~pitchfork \u{22D4}~piv \u{3D6}~planck \u{210F}~planckh \u{210E}\
    ~plankv \u{210F}~plus +~plusacir \u{2A23}~plusb \u{229E}~pluscir \u{2A22}~plusdo \u{2214}\
    ~plusdu \u{2A25}~pluse \u{2A72}~plusmn \u{B1}~plussim \u{2A26}~plustwo \u{2A27}~pm \u{B1}\
    ~pointint \u{2A15}~popf \u{1D561}~pound \u{A3}~pr \u{227A}~prE \u{2AB3}~prap \u{2AB7}~prcue \u{227C}\
    ~pre \u{2AAF}~prec \u{227A}~precapprox \u{2AB7}~preccurlyeq \u{227C}~preceq \u{2AAF}\
    ~precnapprox \u{2AB9}~precneqq \u{2AB5}~precnsim \u{22E8}~precsim \u{227E}~prime \u{2032}\
    ~primes \u{2119}~prnE \u{2AB5}~prnap \u{2AB9}~prnsim \u{22E8}~prod \u{220F}~profalar \u{232E}\
    ~profline \u{2312}~profsurf \u{2313}~prop \u{221D}~propto \u{221D}~prsim \u{227E}~prurel \u{22B0}\
    ~pscr \u{1D4C5}~psi \u{3C8}~puncsp \u{2008}~qfr \u{1D52E}~qint \u{2A0C}~qopf \u{1D562}\
    ~qprime \u{2057}~qscr \u{1D4C6}~quaternions \u{210D}~quatint \u{2A16}~quest ?~questeq \u{225F}\
    ~quot \u{22}~rAarr \u{21DB}~rArr \u{21D2}~rAtail \u{291C}~rBarr \u{290F}~rHar \u{2964}\
    ~race \u{223D}\u{331}~racute \u{155}~radic \u{221A}~raemptyv \u{29B3}~rang \u{27E9}~rangd \u{2992}\
    ~range \u{29A5}~rangle \u{27E9}~raquo \u{BB}~rarr \u{2192}~rarrap \u{2975}~rarrb \u{21E5}\
    ~rarrbfs \u{2920}~rarrc \u{2933}~rarrfs \u{291E}~rarrhk \u{21AA}~rarrlp \u{21AC}~rarrpl \u{2945}\
    ~rarrsim \u{2974}~rarrtl \u{21A3}~rarrw \u{219D}~ratail \u{291A}~ratio \u{2236}~rationals \u{211A}\
    ~rbarr \u{290D}~rbbrk \u{2773}~rbrace }~rbrack ]~rbrke \u{298C}~rbrksld \u{298E}~rbrkslu \u{2990}\
    ~rcaron \u{159}~rcedil \u{157}~rceil \u{2309}~rcub }~rcy \u{440}~rdca \u{2937}~rdldhar \u{2969}\
    ~rdquo \u{201D}~rdquor \u{201D}~rdsh \u{21B3}~real \u{211C}~realine \u{211B}~realpart \u{211C}\
    ~reals \u{211D}~rect \u{25AD}~reg \u{AE}~rfisht \u{297D}~rfloor \u{230B}~rfr \u{1D52F}\
    ~rhard \u{21C1}~rharu \u{21C0}~rharul \u{296C}~rho \u{3C1}~rhov \u{3F1}~rightarrow \u{2192}\
    ~rightarrowtail \u{21A3}~rightharpoondown \u{21C1}~rightharpoonup \u{21C0}~rightleftarrows \u{21C4}\
    ~rightleftharpoons \u{21CC}~rightrightarrows \u{21C9}~rightsquigarrow \u{219D}\
    ~rightthreetimes \u{22CC}~ring \u{2DA}~risingdotseq \u{2253}~rlarr \u{21C4}~rlhar \u{21CC}\
    ~rlm \u{200F}~rmoust \u{23B1}~rmoustache \u{23B1}~rnmid \u{2AEE}~roang \u{27ED}~roarr \u{21FE}\
    ~robrk \u{27E7}~ropar \u{2986}~ropf \u{1D563}~roplus \u{2A2E}~rotimes \u{2A35}~rpar )\
    ~rpargt \u{2994}~rppolint \u{2A12}~rrarr \u{21C9}~rsaquo \u{203A}~rscr \u{1D4C7}~rsh \u{21B1}~rsqb ]\
    ~rsquo \u{2019}~rsquor \u{2019}~rthree \u{22CC}~rtimes \u{22CA}~rtri \u{25B9}~rtrie \u{22B5}\
    ~rtrif \u{25B8}~rtriltri \u{29CE}~ruluhar \u{2968}~rx \u{211E}~sacute \u{15B}~sbquo \u{201A}\
    ~sc \u{227B}~scE \u{2AB4}~scap \u{2AB8}~scaron \u{161}~sccue \u{227D}~sce \u{2AB0}~scedil \u{15F}\
    ~scirc \u{15D}~scnE \u{2AB6}~scnap \u{2ABA}~scnsim \u{22E9}~scpolint \u{2A13}~scsim \u{227F}\
    ~scy \u{441}~sdot \u{22C5}~sdotb \u{22A1}~sdote \u{2A66}~seArr \u{21D8}~searhk \u{2925}\
    ~searr \u{2198}~searrow \u{2198}~sect \u{A7}~semi ;~seswar \u{2929}~setminus \u{2216}~setmn \u{2216}\
    ~sext \u{2736}~sfr \u{1D530}~sfrown \u{2322}~sharp \u{266F}~shchcy \u{449}~shcy \u{448}\
    ~shortmid \u{2223}~shortparallel \u{2225}~shy \u{AD}~sigma \u{3C3}~sigmaf \u{3C2}~sigmav \u{3C2}\
    ~sim \u{223C}~simdot \u{2A6A}~sime \u{2243}~simeq \u{2243}~simg \u{2A9E}~simgE \u{2AA0}\
    ~siml \u{2A9D}~simlE \u{2A9F}~simne \u{2246}~simplus \u{2A24}~simrarr \u{2972}~slarr \u{2190}\
    ~smallsetminus \u{2216}~smashp \u{2A33}~smeparsl \u{29E4}~smid \u{2223}~smile \u{2323}~smt \u{2AAA}\
    ~smte \u{2AAC}~smtes \u{2AAC}\u{FE00}~softcy \u{44C}~sol /~solb \u{29C4}~solbar \u{233F}\
    ~sopf \u{1D564}~spades \u{2660}~spadesuit \u{2660}~spar \u{2225}~sqcap \u{2293}\
    ~sqcaps \u{2293}\u{FE00}~sqcup \u{2294}~sqcups \u{2294}\u{FE00}~sqsub \u{228F}~sqsube \u{2291}\
    ~sqsubset \u{228F}~sqsubseteq \u{2291}~sqsup \u{2290}~sqsupe \u{2292}~sqsupset \u{2290}\
    ~sqsupseteq \u{2292}~squ \u{25A1}~square \u{25A1}~squarf \u{25AA}~squf \u{25AA}~srarr \u{2192}\
    ~sscr \u{1D4C8}~ssetmn \u{2216}~ssmile \u{2323}~sstarf \u{22C6}~star \u{2606}~starf \u{2605}\
    ~straightepsilon \u{3F5}~straightphi \u{3D5}~strns \u{AF}~sub \u{2282}~subE \u{2AC5}~subdot \u{2ABD}\
    ~sube \u{2286}~subedot \u{2AC3}~submult \u{2AC1}~subnE \u{2ACB}~subne \u{228A}~subplus \u{2ABF}\
    ~subrarr \u{2979}~subset \u{2282}~subseteq \u{2286}~subseteqq \u{2AC5}~subsetneq \u{228A}\
    ~subsetneqq \u{2ACB}~subsim \u{2AC7}~subsub \u{2AD5}~subsup \u{2AD3}~succ \u{227B}\
    ~succapprox \u{2AB8}~succcurlyeq \u{227D}~succeq \u{2AB0}~succnapprox \u{2ABA}~succneqq \u{2AB6}\
    ~succnsim \u{22E9}~succsim \u{227F}~sum \u{2211}~sung \u{266A}~sup \u{2283}~sup1 \u{B9}~sup2 \u{B2}\
    ~sup3 \u{B3}~supE \u{2AC6}~supdot \u{2ABE}~supdsub \u{2AD8}~supe \u{2287}~supedot \u{2AC4}\
    ~suphsol \u{27C9}~suphsub \u{2AD7}~suplarr \u{297B}~supmult \u{2AC2}~supnE \u{2ACC}~supne \u{228B}\
    ~supplus \u{2AC0}~supset \u{2283}~supseteq \u{2287}~supseteqq \u{2AC6}~supsetneq \u{228B}\
    ~supsetneqq \u{2ACC}~supsim \u{2AC8}~supsub \u{2AD4}~supsup \u{2AD6}~swArr \u{21D9}~swarhk \u{2926}\
    ~swarr \u{2199}~swarrow \u{2199}~swnwar \u{292A}~szlig \u{DF}~target \u{2316}~tau \u{3C4}\
    ~tbrk \u{23B4}~tcaron \u{165}~tcedil \u{163}~tcy \u{442}~tdot \u{20DB}~telrec \u{2315}~tfr \u{1D531}\
    ~there4 \u{2234}~therefore \u{2234}~theta \u{3B8}~thetasym \u{3D1}~thetav \u{3D1}\
    ~thickapprox \u{2248}~thicksim \u{223C}~thinsp \u{2009}~thkap \u{2248}~thksim \u{223C}~thorn \u{FE}\
    ~tilde \u{2DC}~times \u{D7}~timesb \u{22A0}~timesbar \u{2A31}~timesd \u{2A30}~tint \u{222D}\
    ~toea \u{2928}~top \u{22A4}~topbot \u{2336}~topcir \u{2AF1}~topf \u{1D565}~topfork \u{2ADA}\
    ~tosa \u{2929}~tprime \u{2034}~trade \u{2122}~triangle \u{25B5}~triangledown \u{25BF}\
    ~triangleleft \u{25C3}~trianglelefteq \u{22B4}~triangleq \u{225C}~triangleright \u{25B9}\
    ~trianglerighteq \u{22B5}~tridot \u{25EC}~trie \u{225C}~triminus \u{2A3A}~triplus \u{2A39}\
    ~trisb \u{29CD}~tritime \u{2A3B}~trpezium \u{23E2}~tscr \u{1D4C9}~tscy \u{446}~tshcy \u{45B}\
    ~tstrok \u{167}~twixt \u{226C}~twoheadleftarrow \u{219E}~twoheadrightarrow \u{21A0}~uArr \u{21D1}\
    ~uHar \u{2963}~uacute \u{FA}~uarr \u{2191}~ubrcy \u{45E}~ubreve \u{16D}~ucirc \u{FB}~ucy \u{443}\
    ~udarr \u{21C5}~udblac \u{171}~udhar \u{296E}~ufisht \u{297E}~ufr \u{1D532}~ugrave \u{F9}\
    ~uharl \u{21BF}~uharr \u{21BE}~uhblk \u{2580}~ulcorn \u{231C}~ulcorner \u{231C}~ulcrop \u{230F}\
    ~ultri \u{25F8}~umacr \u{16B}~uml \u{A8}~uogon \u{173}~uopf \u{1D566}~uparrow \u{2191}\
    ~updownarrow \u{2195}~upharpoonleft \u{21BF}~upharpoonright \u{21BE}~uplus \u{228E}~upsi \u{3C5}\
    ~upsih \u{3D2}~upsilon \u{3C5}~upuparrows \u{21C8}~urcorn \u{231D}~urcorner \u{231D}~urcrop \u{230E}\
    ~uring \u{16F}~urtri \u{25F9}~uscr \u{1D4CA}~utdot \u{22F0}~utilde \u{169}~utri \u{25B5}\
    ~utrif \u{25B4}~uuarr \u{21C8}~uuml \u{FC}~uwangle \u{29A7}~vArr \u{21D5}~vBar \u{2AE8}\
    ~vBarv \u{2AE9}~vDash \u{22A8}~vangrt \u{299C}~varepsilon \u{3F5}~varkappa \u{3F0}\
    ~varnothing \u{2205}~varphi \u{3D5}~varpi \u{3D6}~varpropto \u{221D}~varr \u{2195}~varrho \u{3F1}\
    ~varsigma \u{3C2}~varsubsetneq \u{228A}\u{FE00}~varsubsetneqq \u{2ACB}\u{FE00}\
    ~varsupsetneq \u{228B}\u{FE00}~varsupsetneqq \u{2ACC}\u{FE00}~vartheta \u{3D1}\
    ~vartriangleleft \u{22B2}~vartriangleright \u{22B3}~vcy \u{432}~vdash \u{22A2}~vee \u{2228}\
    ~veebar \u{22BB}~veeeq \u{225A}~vellip \u{22EE}~verbar |~vert |~vfr \u{1D533}~vltri \u{22B2}\
    ~vnsub \u{2282}\u{20D2}~vnsup \u{2283}\u{20D2}~vopf \u{1D567}~vprop \u{221D}~vrtri \u{22B3}\
    ~vscr \u{1D4CB}~vsubnE \u{2ACB}\u{FE00}~vsubne \u{228A}\u{FE00}~vsupnE \u{2ACC}\u{FE00}\
    ~vsupne \u{228B}\u{FE00}~vzigzag \u{299A}~wcirc \u{175}~wedbar \u{2A5F}~wedge \u{2227}\
    ~wedgeq \u{2259}~weierp \u{2118}~wfr \u{1D534}~wopf \u{1D568}~wp \u{2118}~wr \u{2240}\
    ~wreath \u{2240}~wscr \u{1D4CC}~xcap \u{22C2}~xcirc \u{25EF}~xcup \u{22C3}~xdtri \u{25BD}\
    ~xfr \u{1D535}~xhArr \u{27FA}~xharr \u{27F7}~xi \u{3BE}~xlArr \u{27F8}~xlarr \u{27F5}~xmap \u{27FC}\
    ~xnis \u{22FB}~xodot \u{2A00}~xopf \u{1D569}~xoplus \u{2A01}~xotime \u{2A02}~xrArr \u{27F9}\
    ~xrarr \u{27F6}~xscr \u{1D4CD}~xsqcup \u{2A06}~xuplus \u{2A04}~xutri \u{25B3}~xvee \u{22C1}\
    ~xwedge \u{22C0}~yacute \u{FD}~yacy \u{44F}~ycirc \u{177}~ycy \u{44B}~yen \u{A5}~yfr \u{1D536}\
    ~yicy \u{457}~yopf \u{1D56A}~yscr \u{1D4CE}~yucy \u{44E}~yuml \u{FF}~zacute \u{17A}~zcaron \u{17E}\
    ~zcy \u{437}~zdot \u{17C}~zeetrf \u{2128}~zeta \u{3B6}~zfr \u{1D537}~zhcy \u{436}~zigrarr \u{21DD}\
    ~zopf \u{1D56B}~zscr \u{1D4CF}~zwj \u{200D}~zwnj \u{200C}~
    """
    // swiftformat:enable all

    private static func lookupHTML5Entity(
      in bytes: [UInt8],
      nameStart: Int,
      nameEnd: Int,
      into out: inout [UInt8]
    ) -> Bool {
      let targetLen = nameEnd - nameStart
      guard targetLen >= 2 && targetLen <= 31 else { return false }
      return html5EntitiesTable.withUTF8Buffer { buf in
        let n = buf.count
        var lo = 0
        var hi = n - 1
        while lo < hi {
          let mid = lo + ((hi - lo) >> 1)
          var recStart = mid
          while recStart < hi && buf[recStart] != 126 { recStart += 1 }
          if recStart >= hi {
            recStart = mid
            while recStart > lo && buf[recStart] != 126 { recStart -= 1 }
            if buf[recStart] != 126 || recStart >= hi { return false }
          }
          let candStart = recStart + 1
          if candStart >= hi { return false }
          var sp = candStart
          while sp < hi && buf[sp] != 32 { sp += 1 }
          var recEnd = sp + 1
          while recEnd < n && buf[recEnd] != 126 { recEnd += 1 }

          let candLen = sp - candStart
          let minLen = targetLen < candLen ? targetLen : candLen
          var cmp = 0
          var k = 0
          while k < minLen {
            let a = bytes[nameStart + k]
            let b = buf[candStart + k]
            if a != b {
              cmp = a < b ? -1 : 1
              break
            }
            k += 1
          }
          if cmp == 0 {
            if targetLen < candLen {
              cmp = -1
            } else if targetLen > candLen {
              cmp = 1
            }
          }
          if cmp == 0 {
            var v = sp + 1
            while v < recEnd {
              out.append(buf[v])
              v += 1
            }
            return true
          } else if cmp < 0 {
            if recStart == lo { return false }
            hi = recStart
          } else {
            if recEnd <= lo { return false }
            lo = recEnd
          }
        }
        return false
      }
    }

    private static func appendUTF8Scalar(_ codepoint: UInt32, into out: inout [UInt8]) {
      let cp: UInt32
      if codepoint == 0 || codepoint > 0x10FFFF || (codepoint >= 0xD800 && codepoint <= 0xDFFF) {
        cp = 0xFFFD
      } else {
        cp = codepoint
      }
      if cp <= 0x7F {
        out.append(UInt8(cp))
      } else if cp <= 0x7FF {
        out.append(UInt8(0xC0 | (cp >> 6)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
      } else if cp <= 0xFFFF {
        out.append(UInt8(0xE0 | (cp >> 12)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
      } else {
        out.append(UInt8(0xF0 | (cp >> 18)))
        out.append(UInt8(0x80 | ((cp >> 12) & 0x3F)))
        out.append(UInt8(0x80 | ((cp >> 6) & 0x3F)))
        out.append(UInt8(0x80 | (cp & 0x3F)))
      }
    }

    /// Decodes a CommonMark §2.5 numeric or HTML5 named character reference
    /// beginning at `bytes[start] == '&'`. Returns the index past `;` on match.
    private static func decodeCharacterReference(
      in bytes: [UInt8],
      at start: Int,
      end: Int,
      into out: inout [UInt8]
    ) -> Int? {
      guard start + 2 < end, bytes[start] == 38 /* '&' */ else { return nil }
      if bytes[start + 1] == 35 /* '#' */ {
        if start + 3 < end && (bytes[start + 2] == 120 /* 'x' */ || bytes[start + 2] == 88 /* 'X' */) {
          var p = start + 3
          var val: UInt32 = 0
          var digits = 0
          while p < end && digits < 6 {
            let b = bytes[p]
            let hv = hexVal(b)
            if hv < 0 { break }
            val = (val << 4) | UInt32(hv)
            digits += 1
            p += 1
          }
          guard digits >= 1 && p < end && bytes[p] == 59 /* ';' */ else { return nil }
          appendUTF8Scalar(val, into: &out)
          return p + 1
        } else {
          var p = start + 2
          var val: UInt32 = 0
          var digits = 0
          while p < end && digits < 7 {
            let b = bytes[p]
            guard b >= 48 && b <= 57 else { break }
            if val < 0x110000 {
              val = val * 10 + UInt32(b - 48)
            }
            digits += 1
            p += 1
          }
          guard digits >= 1 && p < end && bytes[p] == 59 /* ';' */ else { return nil }
          appendUTF8Scalar(val, into: &out)
          return p + 1
        }
      } else {
        var p = start + 1
        let limit = min(end, start + 1 + 32)
        while p < limit {
          let b = bytes[p]
          let isAlphaNum =
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || (b >= 48 && b <= 57)
          if !isAlphaNum { break }
          p += 1
        }
        guard p > start + 2 && p < end && bytes[p] == 59 /* ';' */ else { return nil }
        if lookupHTML5Entity(in: bytes, nameStart: start + 1, nameEnd: p, into: &out) {
          return p + 1
        }
        return nil
      }
    }

    /// Single-pass CommonMark §2.4 backslash-escape + §2.5 character-reference
    /// decoder (WASI-safe, shared across destinations, titles, info strings, and server heading checks).
    static func unescapeMarkdownText(_ bytes: [UInt8]) -> String {
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count)
      var idx = 0
      let end = bytes.count
      while idx < end {
        let b = bytes[idx]
        if b == 92 /* '\' */, idx + 1 < end, isASCIIPunctuation(bytes[idx + 1]) {
          out.append(bytes[idx + 1])
          idx += 2
        } else if b == 38 /* '&' */,
          let nextIdx = decodeCharacterReference(in: bytes, at: idx, end: end, into: &out)
        {
          idx = nextIdx
        } else {
          out.append(b)
          idx += 1
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    private static func unescapeMarkdownDestination(_ bytes: ArraySlice<UInt8>) -> String {
      unescapeMarkdownText(Array(bytes))
    }

    private static func renderClientImageFigure(
      src: String,
      alt: String,
      title: String?,
      imagePolicy: ImagePolicy
    ) -> String {
      let source = normalizeDestination(src)
      let caption = splitMediaCaption(alt)
      let description = caption.description
      let attribution = caption.attribution
      let hasTitle: Bool
      let titleText: String
      if let t = title, !stringIsEmpty(t) {
        hasTitle = true
        titleText = t
      } else {
        hasTitle = false
        titleText = ""
      }
      let safe = isSafeDestination(source, allowMailto: false)
      let remote = safe && isRemoteURL(source)

      var out: [UInt8] = []
      func append(_ s: String) { out.append(contentsOf: s.utf8) }

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let label = stringIsEmpty(description) ? "External image" : description
          var linkBuf: [UInt8] = []
          linkBuf.append(contentsOf: "<a href=\"".utf8)
          linkBuf.append(contentsOf: escapeClientAttr(source).utf8)
          linkBuf.append(contentsOf: "\"".utf8)
          if hasTitle {
            linkBuf.append(contentsOf: " title=\"".utf8)
            linkBuf.append(contentsOf: escapeClientAttr(titleText).utf8)
            linkBuf.append(contentsOf: "\"".utf8)
          }
          linkBuf.append(
            contentsOf: " rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">".utf8
          )
          linkBuf.append(contentsOf: escapeClientHTML(label).utf8)
          linkBuf.append(contentsOf: "</a>".utf8)
          let hasAttribution: Bool
          if let _ = attribution { hasAttribution = true } else { hasAttribution = false }
          if stringIsEmpty(description) && !hasAttribution {
            append("<p>")
            out.append(contentsOf: linkBuf)
            append("</p>\n")
          } else {
            append("<figure class=\"article-image\">")
            out.append(contentsOf: linkBuf)
            append("<figcaption>")
            if !stringIsEmpty(description) {
              append(escapeClientHTML(description))
            }
            if let attr = attribution {
              if !stringIsEmpty(description) { append("<br>") }
              append("<i>")
              append(escapeClientHTML(attr))
              append("</i>")
            }
            append("</figcaption></figure>\n")
          }
          return String(decoding: out, as: UTF8.self)
        case .allowRemoteNoReferrer:
          break
        }
      }

      append("<figure class=\"article-image\">")
      if safe {
        append("<img src=\"")
        append(escapeClientAttr(source))
        append("\" alt=\"")
        append(escapeClientAttr(description))
        append("\"")
        if hasTitle {
          append(" title=\"")
          append(escapeClientAttr(titleText))
          append("\"")
        }
        if remote {
          append(" referrerpolicy=\"no-referrer\"")
        }
        append(" />")
      }
      let hasAttr: Bool
      if let _ = attribution { hasAttr = true } else { hasAttr = false }
      if !stringIsEmpty(description) || hasAttr {
        append("<figcaption>")
        if !stringIsEmpty(description) {
          append(escapeClientHTML(description))
        }
        if let attr = attribution {
          if !stringIsEmpty(description) { append("<br>") }
          append("<i>")
          append(escapeClientHTML(attr))
          append("</i>")
        }
        append("</figcaption>")
      }
      append("</figure>\n")
      return String(decoding: out, as: UTF8.self)
    }

    private static func renderClientInlineImage(
      src: String,
      alt: String,
      title: String?,
      imagePolicy: ImagePolicy,
      insideLink: Bool
    ) -> String {
      let source = normalizeDestination(src)
      guard isSafeDestination(source, allowMailto: false) else { return "" }
      let hasTitle: Bool
      let titleText: String
      if let t = title, !stringIsEmpty(t) {
        hasTitle = true
        titleText = t
      } else {
        hasTitle = false
        titleText = ""
      }
      let remote = isRemoteURL(source)
      var out: [UInt8] = []
      func append(_ s: String) { out.append(contentsOf: s.utf8) }

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let trimmedAlt = stringTrim(alt)
          let label = stringIsEmpty(trimmedAlt) ? "External image" : trimmedAlt
          if insideLink {
            append("<span class=\"markdown-external-image\">")
            append(escapeClientHTML(label))
            append("</span>")
          } else {
            append("<a href=\"")
            append(escapeClientAttr(source))
            append("\"")
            if hasTitle {
              append(" title=\"")
              append(escapeClientAttr(titleText))
              append("\"")
            }
            append(" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">")
            append(escapeClientHTML(label))
            append("</a>")
          }
          return String(decoding: out, as: UTF8.self)
        case .allowRemoteNoReferrer:
          append("<img src=\"")
          append(escapeClientAttr(source))
          append("\" alt=\"")
          append(escapeClientAttr(alt))
          append("\"")
          if hasTitle {
            append(" title=\"")
            append(escapeClientAttr(titleText))
            append("\"")
          }
          append(" referrerpolicy=\"no-referrer\" />")
          return String(decoding: out, as: UTF8.self)
        }
      }

      append("<img src=\"")
      append(escapeClientAttr(source))
      append("\" alt=\"")
      append(escapeClientAttr(alt))
      append("\"")
      if hasTitle {
        append(" title=\"")
        append(escapeClientAttr(titleText))
        append("\"")
      }
      append(" />")
      return String(decoding: out, as: UTF8.self)
    }

    private static func renderClientVideoFigure(
      src: String,
      caption rawCaption: String,
      title: String?,
      imagePolicy: ImagePolicy
    ) -> String {
      let source = normalizeDestination(src)
      let caption = splitMediaCaption(rawCaption)
      let description = caption.description
      let attribution = caption.attribution
      let hasTitle: Bool
      let titleText: String
      if let t = title, !stringIsEmpty(t) {
        hasTitle = true
        titleText = t
      } else {
        hasTitle = false
        titleText = ""
      }
      let safe = isSafeDestination(source, allowMailto: false)
      let remote = safe && isRemoteURL(source)

      var out: [UInt8] = []
      func append(_ s: String) { out.append(contentsOf: s.utf8) }

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let label = stringIsEmpty(description) ? "External video" : description
          var linkBuf: [UInt8] = []
          linkBuf.append(contentsOf: "<a href=\"".utf8)
          linkBuf.append(contentsOf: escapeClientAttr(source).utf8)
          linkBuf.append(contentsOf: "\"".utf8)
          if hasTitle {
            linkBuf.append(contentsOf: " title=\"".utf8)
            linkBuf.append(contentsOf: escapeClientAttr(titleText).utf8)
            linkBuf.append(contentsOf: "\"".utf8)
          }
          linkBuf.append(
            contentsOf: " rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">".utf8
          )
          linkBuf.append(contentsOf: escapeClientHTML(label).utf8)
          linkBuf.append(contentsOf: "</a>".utf8)
          let hasAttribution: Bool
          if let _ = attribution { hasAttribution = true } else { hasAttribution = false }
          if stringIsEmpty(description) && !hasAttribution {
            append("<p>")
            out.append(contentsOf: linkBuf)
            append("</p>\n")
          } else {
            append("<figure class=\"article-video\">")
            out.append(contentsOf: linkBuf)
            append("<figcaption>")
            if !stringIsEmpty(description) {
              append(escapeClientHTML(description))
            }
            if let attr = attribution {
              if !stringIsEmpty(description) { append("<br>") }
              append("<i>")
              append(escapeClientHTML(attr))
              append("</i>")
            }
            append("</figcaption></figure>\n")
          }
          return String(decoding: out, as: UTF8.self)
        case .allowRemoteNoReferrer:
          break
        }
      }

      append("<figure class=\"article-video\">")
      if safe {
        append("<video controls src=\"")
        append(escapeClientAttr(source))
        append("\"")
        if hasTitle {
          append(" title=\"")
          append(escapeClientAttr(titleText))
          append("\"")
        }
        append("></video>")
      }
      let hasAttr: Bool
      if let _ = attribution { hasAttr = true } else { hasAttr = false }
      if !stringIsEmpty(description) || hasAttr {
        append("<figcaption>")
        if !stringIsEmpty(description) {
          append(escapeClientHTML(description))
        }
        if let attr = attribution {
          if !stringIsEmpty(description) { append("<br>") }
          append("<i>")
          append(escapeClientHTML(attr))
          append("</i>")
        }
        append("</figcaption>")
      }
      append("</figure>\n")
      return String(decoding: out, as: UTF8.self)
    }

    private static func renderClientInlineVideo(
      src: String,
      caption: String,
      title: String?,
      imagePolicy: ImagePolicy,
      insideLink: Bool
    ) -> String {
      let source = normalizeDestination(src)
      guard isSafeDestination(source, allowMailto: false) else { return "" }
      let hasTitle: Bool
      let titleText: String
      if let t = title, !stringIsEmpty(t) {
        hasTitle = true
        titleText = t
      } else {
        hasTitle = false
        titleText = ""
      }
      let remote = isRemoteURL(source)
      var out: [UInt8] = []
      func append(_ s: String) { out.append(contentsOf: s.utf8) }

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let trimmed = stringTrim(caption)
          let label = stringIsEmpty(trimmed) ? "External video" : trimmed
          if insideLink {
            append("<span class=\"markdown-external-video\">")
            append(escapeClientHTML(label))
            append("</span>")
          } else {
            append("<a href=\"")
            append(escapeClientAttr(source))
            append("\"")
            if hasTitle {
              append(" title=\"")
              append(escapeClientAttr(titleText))
              append("\"")
            }
            append(" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">")
            append(escapeClientHTML(label))
            append("</a>")
          }
          return String(decoding: out, as: UTF8.self)
        case .allowRemoteNoReferrer:
          break
        }
      }

      append("<video controls src=\"")
      append(escapeClientAttr(source))
      append("\"")
      if hasTitle {
        append(" title=\"")
        append(escapeClientAttr(titleText))
        append("\"")
      }
      if !stringIsEmpty(caption) {
        append(" aria-label=\"")
        append(escapeClientAttr(caption))
        append("\"")
      }
      append("></video>")
      return String(decoding: out, as: UTF8.self)
    }

    private static func renderClientInlines(
      _ text: String,
      imagePolicy: ImagePolicy,
      allowStandaloneFigure: Bool,
      checkboxPrefix: ClientCheckbox = .none,
      wrapInParagraph: Bool = false
    ) -> String {
      let bytes = Array(text.utf8)

      func decodeScalarAt(_ pos: Int) -> UInt32? {
        guard pos >= 0, pos < bytes.count else { return nil }
        let b0 = bytes[pos]
        if b0 < 0x80 { return UInt32(b0) }
        if (b0 & 0xE0) == 0xC0, pos + 1 < bytes.count {
          return (UInt32(b0 & 0x1F) << 6) | UInt32(bytes[pos + 1] & 0x3F)
        }
        if (b0 & 0xF0) == 0xE0, pos + 2 < bytes.count {
          return (UInt32(b0 & 0x0F) << 12) | (UInt32(bytes[pos + 1] & 0x3F) << 6) | UInt32(bytes[pos + 2] & 0x3F)
        }
        if (b0 & 0xF8) == 0xF0, pos + 3 < bytes.count {
          return (UInt32(b0 & 0x07) << 18) | (UInt32(bytes[pos + 1] & 0x3F) << 12)
            | (UInt32(bytes[pos + 2] & 0x3F) << 6) | UInt32(bytes[pos + 3] & 0x3F)
        }
        return UInt32(b0)
      }
      func decodeScalarBefore(_ pos: Int) -> UInt32? {
        guard pos > 0 else { return nil }
        var start = pos - 1
        var steps = 0
        while start > 0 && steps < 3 && (bytes[start] & 0xC0) == 0x80 {
          start -= 1
          steps += 1
        }
        return decodeScalarAt(start)
      }
      func isSpace(_ cp: UInt32?) -> Bool {
        guard let cp else { return true }
        return cp == 32 || (cp >= 9 && cp <= 13) || cp == 0x00A0 || cp == 0x1680
          || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x202F || cp == 0x205F || cp == 0x3000
      }
      func isPunctuation(_ cp: UInt32?) -> Bool {
        guard let cp else { return false }
        return isUnicodePunctuationOrSymbol(cp)
      }
      func flanking(_ start: Int, _ length: Int) -> (opens: Bool, closes: Bool) {
        let before = decodeScalarBefore(start)
        let after = decodeScalarAt(start + length)
        let left = !isSpace(after) && (!isPunctuation(after) || isSpace(before) || isPunctuation(before))
        let right = !isSpace(before) && (!isPunctuation(before) || isSpace(after) || isPunctuation(after))
        if bytes[start] == 95 {
          // CommonMark underscores cannot open or close inside identifiers.
          return (left && (!right || isPunctuation(before)), right && (!left || isPunctuation(after)))
        }
        return (left, right)
      }

      var backticks: BacktickIndex? = nil
      func closingBacktick(after minPos: Int, length: Int) -> Int? {
        if let existing = backticks {
          return existing.closingRun(after: minPos, length: length)
        }
        let built = BacktickIndex(bytes: bytes, start: 0, end: bytes.count)
        backticks = built
        return built.closingRun(after: minPos, length: length)
      }

      /// CommonMark §6.1 code-span normalization: convert `\n` to space and strip
      /// a single paired leading/trailing space when content is not all spaces.
      func normalizedCodeSpanBytes(_ start: Int, _ end: Int) -> [UInt8] {
        let len = end - start
        if len <= 0 { return [] }
        var buf: [UInt8] = []
        buf.reserveCapacity(len)
        var hasNonSpace = false
        var p = start
        while p < end {
          let b: UInt8 = bytes[p] == 10 ? 32 : bytes[p]
          if b != 32 { hasNonSpace = true }
          buf.append(b)
          p += 1
        }
        if buf.count >= 2 && hasNonSpace && buf[0] == 32 && buf[buf.count - 1] == 32 {
          return Array(buf[1..<(buf.count - 1)])
        }
        return buf
      }

      var pieces: [ClientInlinePiece] = []
      var delims: [ClientDelimNode] = []
      // Bounded ring stack retaining the most recent `maxClientBracketDepth` openers
      // (retiring the oldest on overflow so every closing `]` matches its true opener).
      var bracketRing: [ClientBracketEntry] = []
      var bracketHead = 0
      var bracketCount = 0

      func pushBracket(_ entry: ClientBracketEntry) {
        if bracketCount < maxClientBracketDepth {
          let slot = (bracketHead + bracketCount) % maxClientBracketDepth
          if slot < bracketRing.count {
            bracketRing[slot] = entry
          } else {
            bracketRing.append(entry)
          }
          bracketCount += 1
        } else {
          bracketRing[bracketHead] = entry
          bracketHead = (bracketHead + 1) % maxClientBracketDepth
        }
      }

      func popBracket() -> ClientBracketEntry? {
        guard bracketCount > 0 else { return nil }
        bracketCount -= 1
        let slot = (bracketHead + bracketCount) % maxClientBracketDepth
        return bracketRing[slot]
      }

      func deactivateOuterLinkBrackets() {
        var offset = bracketCount - 1
        while offset >= 0 {
          let slot = (bracketHead + offset) % maxClientBracketDepth
          switch bracketRing[slot].kind {
          case .link, .video:
            if !bracketRing[slot].active { return }
            bracketRing[slot].active = false
          case .image:
            break
          }
          offset -= 1
        }
      }

      func resolveEmphasis(from startIdx: Int) {
        guard startIdx < delims.count else { return }
        delims[startIdx].prev = -1
        // Indexed by delimGroup * 6 + (closer.origCount % 3) * 2 + (closer.canOpen ? 1 : 0),
        // where delimGroup is 0 for `_`, 1 for `*`, and 2 for `~`.
        var openersBottom = [Int](repeating: startIdx - 1, count: 18)

        func unlink(_ idx: Int) {
          let p = delims[idx].prev
          let n = delims[idx].next
          if p != -1 { delims[p].next = n }
          if n != -1 { delims[n].prev = p }
          delims[idx].prev = -1
          delims[idx].next = -1
        }

        var closer = startIdx
        while closer != -1 {
          guard delims[closer].canClose && delims[closer].count > 0 else {
            closer = delims[closer].next
            continue
          }

          let cByte = delims[closer].byte
          let cOrig = delims[closer].origCount
          let cCanOpen = delims[closer].canOpen
          let cMod3 = cOrig % 3
          let delimGroup: Int
          if cByte == 42 {
            delimGroup = 1
          } else if cByte == 126 {
            delimGroup = 2
          } else {
            delimGroup = 0
          }
          let bottomSlot = delimGroup * 6 + cMod3 * 2 + (cCanOpen ? 1 : 0)

          while delims[closer].count > 0 {
            let bottom = openersBottom[bottomSlot]
            var opener = delims[closer].prev
            var matchedOpener = -1

            while opener != -1 && opener > bottom {
              if delims[opener].byte == cByte && delims[opener].canOpen && delims[opener].count > 0 {
                // CommonMark §6.2 rules 9 & 10: if either run can both open and close,
                // the sum of original lengths cannot be a multiple of 3 unless both are.
                let rule9or10Violated =
                  (delims[opener].canClose || cCanOpen)
                  && cMod3 != 0
                  && (delims[opener].origCount + cOrig) % 3 == 0
                if !rule9or10Violated {
                  matchedOpener = opener
                  break
                }
              }
              opener = delims[opener].prev
            }

            if matchedOpener == -1 {
              openersBottom[bottomSlot] = closer - 1
              let nextCloser = delims[closer].next
              if !cCanOpen {
                unlink(closer)
              }
              closer = nextCloser
              break
            }

            if cByte == 126 /* '~' */ {
              if delims[matchedOpener].count == delims[closer].count {
                delims[matchedOpener].count = 0
                delims[closer].count = 0
                delims[matchedOpener].openAfter.append(3)
                delims[closer].closeBefore.append(3)
              }

              // Deactivate every delimiter strictly between opener and closer to prevent cross-nesting.
              var mid = delims[matchedOpener].next
              while mid != -1 && mid != closer {
                let nextMid = delims[mid].next
                delims[mid].prev = -1
                delims[mid].next = -1
                mid = nextMid
              }
              delims[matchedOpener].next = closer
              delims[closer].prev = matchedOpener

              let nextCloser = delims[closer].next
              unlink(matchedOpener)
              unlink(closer)
              closer = nextCloser
              break
            }

            let oCount = delims[matchedOpener].count
            let cCount = delims[closer].count
            // CommonMark 0.31.2 §6.2: consume 2 (<strong>) whenever both opener and closer
            // have >= 2 delimiters, otherwise 1 (<em>) so `***x***` nests `<em><strong>x</strong></em>`.
            let useDelims = (oCount >= 2 && cCount >= 2) ? 2 : 1
            let tag: UInt8 = useDelims == 2 ? 2 : 1

            delims[matchedOpener].count -= useDelims
            delims[closer].count -= useDelims
            delims[matchedOpener].openAfter.append(tag)
            delims[closer].closeBefore.append(tag)

            // Deactivate every delimiter strictly between opener and closer to prevent cross-nesting.
            var mid = delims[matchedOpener].next
            while mid != -1 && mid != closer {
              let nextMid = delims[mid].next
              delims[mid].prev = -1
              delims[mid].next = -1
              mid = nextMid
            }
            delims[matchedOpener].next = closer
            delims[closer].prev = matchedOpener

            if delims[matchedOpener].count == 0 {
              unlink(matchedOpener)
            }
            if delims[closer].count == 0 {
              let nextCloser = delims[closer].next
              unlink(closer)
              closer = nextCloser
              break
            }
          }
        }
      }

      func appendEscapedBytes(_ sliceBytes: [UInt8], into out: inout [UInt8]) {
        for b in sliceBytes {
          switch b {
          case 38: out.append(contentsOf: [38, 97, 109, 112, 59])       // &amp;
          case 60: out.append(contentsOf: [38, 108, 116, 59])           // &lt;
          case 62: out.append(contentsOf: [38, 103, 116, 59])           // &gt;
          case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59]) // &quot;
          case 39: out.append(contentsOf: [38, 35, 51, 57, 59])         // &#39;
          default: out.append(b)
          }
        }
      }

      func appendEscapedRange(_ start: Int, _ end: Int, into out: inout [UInt8]) {
        var p = start
        while p < end {
          let b = bytes[p]
          switch b {
          case 38: out.append(contentsOf: [38, 97, 109, 112, 59])
          case 60: out.append(contentsOf: [38, 108, 116, 59])
          case 62: out.append(contentsOf: [38, 103, 116, 59])
          case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59])
          case 39: out.append(contentsOf: [38, 35, 51, 57, 59])
          default: out.append(b)
          }
          p += 1
        }
      }

      func emitPiecesHTML(from startIdx: Int, to endIdx: Int, insideLink: Bool) -> String {
        var out: [UInt8] = []
        var pIdx = startIdx
        while pIdx < endIdx {
          switch pieces[pIdx] {
          case .text(let s, let e):
            appendEscapedRange(s, e, into: &out)
          case .code(let s, let e):
            out.append(contentsOf: "<code>".utf8)
            appendEscapedBytes(normalizedCodeSpanBytes(s, e), into: &out)
            out.append(contentsOf: "</code>".utf8)
          case .literalBytes(let raw):
            appendEscapedBytes(raw, into: &out)
          case .lineBreak:
            out.append(contentsOf: "<br>".utf8)
          case .link(let html, _):
            out.append(contentsOf: html.utf8)
          case .image(let src, let alt, let title):
            out.append(
              contentsOf: renderClientInlineImage(
                src: src, alt: alt, title: title, imagePolicy: imagePolicy, insideLink: insideLink
              ).utf8
            )
          case .video(let src, let caption, let title):
            out.append(
              contentsOf: renderClientInlineVideo(
                src: src, caption: caption, title: title, imagePolicy: imagePolicy, insideLink: insideLink
              ).utf8
            )
          case .delim(let delimIdx):
            let d = delims[delimIdx]
            for tag in d.closeBefore {
              if tag == 3 {
                out.append(contentsOf: "</del>".utf8)
              } else {
                out.append(contentsOf: (tag == 2 ? "</strong>" : "</em>").utf8)
              }
            }
            var remaining = d.count
            while remaining > 0 {
              out.append(d.byte)
              remaining -= 1
            }
            var openIdx = d.openAfter.count - 1
            while openIdx >= 0 {
              let openTag = d.openAfter[openIdx]
              if openTag == 3 {
                out.append(contentsOf: "<del>".utf8)
              } else {
                out.append(contentsOf: (openTag == 2 ? "<strong>" : "<em>").utf8)
              }
              openIdx -= 1
            }
          }
          pIdx += 1
        }
        return String(decoding: out, as: UTF8.self)
      }

      func extractPlainText(from startIdx: Int, to endIdx: Int) -> String {
        var out: [UInt8] = []
        var pIdx = startIdx
        while pIdx < endIdx {
          switch pieces[pIdx] {
          case .text(let s, let e):
            out.append(contentsOf: bytes[s..<e])
          case .code(let s, let e):
            out.append(contentsOf: normalizedCodeSpanBytes(s, e))
          case .literalBytes(let raw):
            out.append(contentsOf: raw)
          case .lineBreak:
            out.append(10)
          case .link(_, let plainText):
            out.append(contentsOf: plainText.utf8)
          case .image(_, let alt, _):
            out.append(contentsOf: alt.utf8)
          case .video(_, let caption, _):
            out.append(contentsOf: caption.utf8)
          case .delim(let delimIdx):
            let d = delims[delimIdx]
            for tag in d.closeBefore {
              if tag == 3 {
                out.append(126)
              }
            }
            var remaining = d.count
            while remaining > 0 {
              out.append(d.byte)
              remaining -= 1
            }
            var openIdx = d.openAfter.count - 1
            while openIdx >= 0 {
              if d.openAfter[openIdx] == 3 {
                out.append(126)
              }
              openIdx -= 1
            }
          }
          pIdx += 1
        }
        return String(decoding: out, as: UTF8.self)
      }

      // Phase 1: linear inline tokenization with balanced bracket stack.
      var noCloseParen = false
      let budgetMul = bytes.count.multipliedReportingOverflow(by: 2)
      var parenScanBudget = budgetMul.overflow ? Int.max : budgetMul.partialValue

      var i = 0
      while i < bytes.count {
        let byte = bytes[i]
        if byte == 92 /* '\' */ {
          if i + 1 < bytes.count && isASCIIPunctuation(bytes[i + 1]) {
            pieces.append(.literalBytes([bytes[i + 1]]))
            i += 2
            continue
          }
          if i + 1 < bytes.count && bytes[i + 1] == 10 {
            pieces.append(.lineBreak)
            i += 2
            while i < bytes.count && (bytes[i] == 32 || bytes[i] == 9) { i += 1 }
            continue
          }
          pieces.append(.text(i, i + 1))
          i += 1
          continue
        }
        if byte == 10 /* '\n' */ {
          // Strip trailing ASCII spaces from the immediately preceding plain-text piece before `<br>`.
          if let last = pieces.last, case .text(let s, var e) = last {
            while e > s && bytes[e - 1] == 32 { e -= 1 }
            if e == s {
              pieces.removeLast()
            } else {
              pieces[pieces.count - 1] = .text(s, e)
            }
          }
          pieces.append(.lineBreak)
          i += 1
          while i < bytes.count && (bytes[i] == 32 || bytes[i] == 9) { i += 1 }
          continue
        }
        if byte == 96 /* '`' */ {
          var length = 1
          while i + length < bytes.count, bytes[i + length] == 96 { length += 1 }
          if let closing = closingBacktick(after: i + length, length: length) {
            pieces.append(.code(i + length, closing))
            i = closing + length
            continue
          }
          pieces.append(.text(i, i + length))
          i += length
          continue
        }
        if byte == 38 /* '&' */ {
          var decoded: [UInt8] = []
          if let nextIdx = decodeCharacterReference(in: bytes, at: i, end: bytes.count, into: &decoded) {
            pieces.append(.literalBytes(decoded))
            i = nextIdx
            continue
          }
          pieces.append(.text(i, i + 1))
          i += 1
          continue
        }
        if byte == 33 /* '!' */, i + 1 < bytes.count, bytes[i + 1] == 91 /* '[' */ {
          pushBracket(
            ClientBracketEntry(
              kind: .image,
              pieceIndex: pieces.count,
              delimIndex: delims.count,
              active: true
            )
          )
          pieces.append(.text(i, i + 2))
          i += 2
          continue
        }
        if byte == 64 /* '@' */, i + 1 < bytes.count, bytes[i + 1] == 91 /* '[' */ {
          pushBracket(
            ClientBracketEntry(
              kind: .video,
              pieceIndex: pieces.count,
              delimIndex: delims.count,
              active: true
            )
          )
          pieces.append(.text(i, i + 2))
          i += 2
          continue
        }
        if byte == 91 /* '[' */ {
          pushBracket(
            ClientBracketEntry(
              kind: .link,
              pieceIndex: pieces.count,
              delimIndex: delims.count,
              active: true
            )
          )
          pieces.append(.text(i, i + 1))
          i += 1
          continue
        }
        if byte == 93 /* ']' */ {
          if let opener = popBracket() {
            if opener.active && !noCloseParen && i + 1 < bytes.count && bytes[i + 1] == 40 /* '(' */ {
              switch parseClientInlineLink(
                in: bytes, afterOpenParen: i + 2, parenScanBudget: &parenScanBudget)
              {
              case .matched(let decodedDestination, let parsedTitle, let closeParenIndex):
                resolveEmphasis(from: opener.delimIndex)
                switch opener.kind {
                case .link:
                  let isSafeLink = isSafeDestination(decodedDestination, allowMailto: true)
                  let renderedLabel = emitPiecesHTML(
                    from: opener.pieceIndex + 1, to: pieces.count, insideLink: isSafeLink)
                  let plainLabel = extractPlainText(
                    from: opener.pieceIndex + 1, to: pieces.count)
                  pieces.removeSubrange(opener.pieceIndex...)
                  if opener.delimIndex < delims.count {
                    delims.removeSubrange(opener.delimIndex...)
                    if opener.delimIndex > 0 {
                      delims[opener.delimIndex - 1].next = -1
                    }
                  }
                  let linkHTML: String
                  if isSafeLink {
                    var linkBytes: [UInt8] = []
                    linkBytes.append(contentsOf: "<a href=\"".utf8)
                    linkBytes.append(contentsOf: escapeClientAttr(decodedDestination).utf8)
                    linkBytes.append(contentsOf: "\"".utf8)
                    if let title = parsedTitle, !stringIsEmpty(title) {
                      linkBytes.append(contentsOf: " title=\"".utf8)
                      linkBytes.append(contentsOf: escapeClientAttr(title).utf8)
                      linkBytes.append(contentsOf: "\"".utf8)
                    }
                    linkBytes.append(contentsOf: ">".utf8)
                    linkBytes.append(contentsOf: renderedLabel.utf8)
                    linkBytes.append(contentsOf: "</a>".utf8)
                    linkHTML = String(decoding: linkBytes, as: UTF8.self)
                  } else {
                    linkHTML = renderedLabel
                  }
                  pieces.append(.link(html: linkHTML, plainText: plainLabel))
                  // CommonMark §6.3: links may not contain other links; deactivate outer link/video openers.
                  deactivateOuterLinkBrackets()
                case .image:
                  let plainAlt = extractPlainText(from: opener.pieceIndex + 1, to: pieces.count)
                  pieces.removeSubrange(opener.pieceIndex...)
                  if opener.delimIndex < delims.count {
                    delims.removeSubrange(opener.delimIndex...)
                    if opener.delimIndex > 0 {
                      delims[opener.delimIndex - 1].next = -1
                    }
                  }
                  pieces.append(.image(src: decodedDestination, alt: plainAlt, title: parsedTitle))
                case .video:
                  let plainCaption = extractPlainText(from: opener.pieceIndex + 1, to: pieces.count)
                  pieces.removeSubrange(opener.pieceIndex...)
                  if opener.delimIndex < delims.count {
                    delims.removeSubrange(opener.delimIndex...)
                    if opener.delimIndex > 0 {
                      delims[opener.delimIndex - 1].next = -1
                    }
                  }
                  pieces.append(.video(src: decodedDestination, caption: plainCaption, title: parsedTitle))
                  deactivateOuterLinkBrackets()
                }
                i = closeParenIndex + 1
                continue
              case .invalid(let exhaustedOrNoCloseParen):
                if exhaustedOrNoCloseParen || parenScanBudget <= 0 {
                  noCloseParen = true
                }
              }
            }
          }
          pieces.append(.text(i, i + 1))
          i += 1
          continue
        }
        if byte == 42 || byte == 95 || byte == 126 {
          var runEnd = i + 1
          while runEnd < bytes.count, bytes[runEnd] == byte { runEnd += 1 }
          let runLen = runEnd - i
          let runFlank = flanking(i, runLen)
          let invalidTildeRun = (byte == 126 && runLen > 2)
          if invalidTildeRun || (!runFlank.opens && !runFlank.closes) {
            pieces.append(.text(i, runEnd))
          } else {
            let delimIndex = delims.count
            let prevIndex = delimIndex - 1
            if prevIndex >= 0 {
              delims[prevIndex].next = delimIndex
            }
            delims.append(
              ClientDelimNode(
                byte: byte,
                count: runLen,
                origCount: runLen,
                canOpen: runFlank.opens,
                canClose: runFlank.closes,
                openAfter: [],
                closeBefore: [],
                prev: prevIndex,
                next: -1
              )
            )
            pieces.append(.delim(delimIndex))
          }
          i = runEnd
          continue
        }
        // Copy plain text runs in bulk without per-character String allocations.
        let runStart = i
        i += 1
        while i < bytes.count {
          let b = bytes[i]
          if b == 92 || b == 96 || b == 91 || b == 93 || b == 38 || b == 42 || b == 95 || b == 126 || b == 10 {
            break
          }
          if (b == 33 || b == 64) && i + 1 < bytes.count && bytes[i + 1] == 91 {
            break
          }
          i += 1
        }
        pieces.append(.text(runStart, i))
      }

      // Phase 2: resolve remaining top-level emphasis delimiters.
      resolveEmphasis(from: 0)

      // Phase 3: standalone image/video figure shortcut or normal HTML emission.
      func checkboxBytes(_ cb: ClientCheckbox, trailingSpace: Bool) -> [UInt8] {
        var cbOut: [UInt8] = []
        switch cb {
        case .none:
          return cbOut
        case .checked:
          cbOut.append(contentsOf: "<input type=\"checkbox\" disabled checked>".utf8)
        case .unchecked:
          cbOut.append(contentsOf: "<input type=\"checkbox\" disabled>".utf8)
        }
        if trailingSpace {
          cbOut.append(32)
        }
        return cbOut
      }

      if allowStandaloneFigure && pieces.count == 1 {
        switch pieces[0] {
        case .image(let src, let alt, let title):
          let cb = checkboxBytes(checkboxPrefix, trailingSpace: true)
          let fig = renderClientImageFigure(src: src, alt: alt, title: title, imagePolicy: imagePolicy)
          if cb.isEmpty { return fig }
          var combined = cb
          combined.append(contentsOf: fig.utf8)
          return String(decoding: combined, as: UTF8.self)
        case .video(let src, let caption, let title):
          let cb = checkboxBytes(checkboxPrefix, trailingSpace: true)
          let fig = renderClientVideoFigure(src: src, caption: caption, title: title, imagePolicy: imagePolicy)
          if cb.isEmpty { return fig }
          var combined = cb
          combined.append(contentsOf: fig.utf8)
          return String(decoding: combined, as: UTF8.self)
        default:
          break
        }
      }

      let bodyHTML = emitPiecesHTML(from: 0, to: pieces.count, insideLink: false)
      var finalOut: [UInt8] = []
      if wrapInParagraph {
        finalOut.append(contentsOf: "<p>".utf8)
      }
      let cb = checkboxBytes(checkboxPrefix, trailingSpace: !pieces.isEmpty)
      if !cb.isEmpty {
        finalOut.append(contentsOf: cb)
      }
      finalOut.append(contentsOf: bodyHTML.utf8)
      if wrapInParagraph {
        finalOut.append(contentsOf: "</p>\n".utf8)
      }
      return String(decoding: finalOut, as: UTF8.self)
    }

    fileprivate static func escapeClientHTML(_ string: String) -> String {
      let bytes = Array(string.utf8)
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count)
      for b in bytes {
        switch b {
        case 38: out.append(contentsOf: [38, 97, 109, 112, 59])       // &amp;
        case 60: out.append(contentsOf: [38, 108, 116, 59])           // &lt;
        case 62: out.append(contentsOf: [38, 103, 116, 59])           // &gt;
        case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59]) // &quot;
        case 39: out.append(contentsOf: [38, 35, 51, 57, 59])         // &#39;
        default: out.append(b)
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    fileprivate static func escapeClientAttr(_ string: String) -> String {
      let bytes = Array(string.utf8)
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count)
      for b in bytes {
        switch b {
        case 38: out.append(contentsOf: [38, 97, 109, 112, 59])       // &amp;
        case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59]) // &quot;
        case 39: out.append(contentsOf: [38, 35, 51, 57, 59])         // &#39;
        default: out.append(b)
        }
      }
      return String(decoding: out, as: UTF8.self)
    }
  }

#if SERVER
  /// Visitor that converts Markdown AST to HTMLContent
  private struct HTMLVisitor: MarkupWalker {
    var html = ""
    let imagePolicy: MarkdownRenderer.ImagePolicy
    let sourceIndex: MarkdownRenderer.ServerSourceIndex
    var codeBlock: ((String, String) -> String)?
    private var linkDepth = 0
    private var listTightStack: [Bool] = []
    private var pendingListItemCheckbox: Checkbox?

    init(
      imagePolicy: MarkdownRenderer.ImagePolicy = .sameOriginOnly,
      sourceIndex: MarkdownRenderer.ServerSourceIndex
    ) {
      self.imagePolicy = imagePolicy
      self.sourceIndex = sourceIndex
    }

    private mutating func emitCheckbox(_ checkbox: Checkbox, trailingSpace: Bool) {
      switch checkbox {
      case .checked:
        html += "<input type=\"checkbox\" disabled checked>"
      case .unchecked:
        html += "<input type=\"checkbox\" disabled>"
      }
      if trailingSpace {
        html += " "
      }
    }

    private mutating func visitInlineChildren(_ children: [any Markup]) {
      var idx = 0
      while idx < children.count {
        if let text = children[idx] as? Text,
          idx + 1 < children.count,
          let link = children[idx + 1] as? Link,
          sourceIndex.isUnescapedTrailingAt(text, before: link)
        {
          let prefix = String(decoding: text.string.utf8.dropLast(), as: UTF8.self)
          if !prefix.isEmpty {
            html += escapeHTML(prefix)
          }
          renderInlineVideo(link)
          idx += 2
          continue
        }
        visit(children[idx])
        idx += 1
      }
    }

    mutating func visitHeading(_ heading: Heading) {
      let level = min(heading.level + 1, 6)
      let parts = sourceIndex.extractHeadingParts(heading)
      if let id = parts.id {
        html += "<h\(level) id=\"\(escapeAttribute(id))\">"
      } else {
        html += "<h\(level)>"
      }
      visitInlineChildren(parts.children)
      if let tail = parts.trailingText {
        html += escapeHTML(tail)
      }
      html += "</h\(level)>\n"
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
      let children = Array(paragraph.children)
      let checkbox = pendingListItemCheckbox
      pendingListItemCheckbox = nil

      if children.count == 1, let image = children[0] as? Image {
        if let cb = checkbox {
          emitCheckbox(cb, trailingSpace: true)
        }
        renderFigure(image)
        return
      }
      if children.count == 2,
        let text = children[0] as? Text,
        text.string == "@",
        let link = children[1] as? Link,
        sourceIndex.isUnescapedTrailingAt(text, before: link)
      {
        if let cb = checkbox {
          emitCheckbox(cb, trailingSpace: true)
        }
        renderVideoFigure(link)
        return
      }

      let isTightListParagraph = (paragraph.parent is ListItem) && (listTightStack.last == true)
      if isTightListParagraph {
        if let cb = checkbox {
          emitCheckbox(cb, trailingSpace: !children.isEmpty)
        }
        visitInlineChildren(children)
        if let parentItem = paragraph.parent as? ListItem,
          paragraph.indexInParent + 1 < parentItem.childCount
        {
          html += "\n"
        }
      } else {
        html += "<p>"
        if let cb = checkbox {
          emitCheckbox(cb, trailingSpace: !children.isEmpty)
        }
        visitInlineChildren(children)
        html += "</p>\n"
      }
    }

    mutating func visitText(_ text: Text) {
      html += escapeHTML(text.string)
    }

    mutating func visitStrong(_ strong: Strong) {
      html += "<strong>"
      visitInlineChildren(Array(strong.children))
      html += "</strong>"
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) {
      html += "<em>"
      visitInlineChildren(Array(emphasis.children))
      html += "</em>"
    }

    private func isSafeURL(_ destination: String, allowMailto: Bool) -> Bool {
      MarkdownRenderer.isSafeDestination(destination, allowMailto: allowMailto)
    }

    mutating func visitLink(_ link: Link) {
      let destination = MarkdownRenderer.normalizeDestination(link.destination ?? "")
      let safe = isSafeURL(destination, allowMailto: true)
      if safe {
        html += "<a href=\"\(escapeAttribute(destination))\""
        if let title = link.title, !title.isEmpty {
          html += " title=\"\(escapeAttribute(title))\""
        }
        html += ">"
        linkDepth += 1
      }
      descendInto(link)
      if safe {
        linkDepth -= 1
        html += "</a>"
      }
    }

    private mutating func renderFigure(_ image: Image) {
      let source = MarkdownRenderer.normalizeDestination(image.source ?? "")
      let caption = MarkdownRenderer.splitMediaCaption(image.plainText)
      let description = caption.description
      let attribution = caption.attribution
      let titleAttr: String
      if let title = image.title, !title.isEmpty {
        titleAttr = " title=\"\(escapeAttribute(title))\""
      } else {
        titleAttr = ""
      }
      let safe = isSafeURL(source, allowMailto: false)
      let remote = safe && MarkdownRenderer.isRemoteURL(source)

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let label = description.isEmpty ? "External image" : description
          let linkHTML =
            "<a href=\"\(escapeAttribute(source))\"\(titleAttr) rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">\(escapeHTML(label))</a>"
          if description.isEmpty && attribution == nil {
            html += "<p>\(linkHTML)</p>\n"
          } else {
            html += "<figure class=\"article-image\">\(linkHTML)<figcaption>"
            if !description.isEmpty {
              html += escapeHTML(description)
            }
            if let attr = attribution {
              if !description.isEmpty { html += "<br>" }
              html += "<i>\(escapeHTML(attr))</i>"
            }
            html += "</figcaption></figure>\n"
          }
          return
        case .allowRemoteNoReferrer:
          break
        }
      }

      html += "<figure class=\"article-image\">"
      if safe {
        html += "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(description))\"\(titleAttr)"
        if remote {
          html += " referrerpolicy=\"no-referrer\""
        }
        html += " />"
      }

      // Build figcaption
      if !description.isEmpty || attribution != nil {
        html += "<figcaption>"
        if !description.isEmpty {
          html += escapeHTML(description)
        }
        if let attr = attribution {
          if !description.isEmpty { html += "<br>" }
          html += "<i>\(escapeHTML(attr))</i>"
        }
        html += "</figcaption>"
      }
      html += "</figure>\n"
    }

    mutating func visitImage(_ image: Image) {
      let source = MarkdownRenderer.normalizeDestination(image.source ?? "")
      guard isSafeURL(source, allowMailto: false) else { return }
      let altText = image.plainText
      let titleAttr: String
      if let title = image.title, !title.isEmpty {
        titleAttr = " title=\"\(escapeAttribute(title))\""
      } else {
        titleAttr = ""
      }
      let remote = MarkdownRenderer.isRemoteURL(source)
      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let trimmedAlt = altText.trimmingCharacters(in: .whitespacesAndNewlines)
          let label = trimmedAlt.isEmpty ? "External image" : trimmedAlt
          if linkDepth > 0 {
            html += "<span class=\"markdown-external-image\">\(escapeHTML(label))</span>"
          } else {
            html +=
              "<a href=\"\(escapeAttribute(source))\"\(titleAttr) rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">\(escapeHTML(label))</a>"
          }
          return
        case .allowRemoteNoReferrer:
          html +=
            "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(altText))\"\(titleAttr) referrerpolicy=\"no-referrer\" />"
          return
        }
      }
      html += "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(altText))\"\(titleAttr) />"
    }

    private mutating func renderVideoFigure(_ link: Link) {
      let source = MarkdownRenderer.normalizeDestination(link.destination ?? "")
      let caption = MarkdownRenderer.splitMediaCaption(link.plainText)
      let description = caption.description
      let attribution = caption.attribution
      let titleAttr: String
      if let title = link.title, !title.isEmpty {
        titleAttr = " title=\"\(escapeAttribute(title))\""
      } else {
        titleAttr = ""
      }
      let safe = isSafeURL(source, allowMailto: false)
      let remote = safe && MarkdownRenderer.isRemoteURL(source)

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let label = description.isEmpty ? "External video" : description
          let linkHTML =
            "<a href=\"\(escapeAttribute(source))\"\(titleAttr) rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">\(escapeHTML(label))</a>"
          if description.isEmpty && attribution == nil {
            html += "<p>\(linkHTML)</p>\n"
          } else {
            html += "<figure class=\"article-video\">\(linkHTML)<figcaption>"
            if !description.isEmpty {
              html += escapeHTML(description)
            }
            if let attr = attribution {
              if !description.isEmpty { html += "<br>" }
              html += "<i>\(escapeHTML(attr))</i>"
            }
            html += "</figcaption></figure>\n"
          }
          return
        case .allowRemoteNoReferrer:
          break
        }
      }

      html += "<figure class=\"article-video\">"
      if safe {
        html += "<video controls src=\"\(escapeAttribute(source))\"\(titleAttr)></video>"
      }

      if !description.isEmpty || attribution != nil {
        html += "<figcaption>"
        if !description.isEmpty {
          html += escapeHTML(description)
        }
        if let attr = attribution {
          if !description.isEmpty { html += "<br>" }
          html += "<i>\(escapeHTML(attr))</i>"
        }
        html += "</figcaption>"
      }
      html += "</figure>\n"
    }

    private mutating func renderInlineVideo(_ link: Link) {
      let source = MarkdownRenderer.normalizeDestination(link.destination ?? "")
      guard isSafeURL(source, allowMailto: false) else { return }
      let captionText = link.plainText
      let titleAttr: String
      if let title = link.title, !title.isEmpty {
        titleAttr = " title=\"\(escapeAttribute(title))\""
      } else {
        titleAttr = ""
      }
      let remote = MarkdownRenderer.isRemoteURL(source)
      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let trimmedCaption = captionText.trimmingCharacters(in: .whitespacesAndNewlines)
          let label = trimmedCaption.isEmpty ? "External video" : trimmedCaption
          if linkDepth > 0 {
            html += "<span class=\"markdown-external-video\">\(escapeHTML(label))</span>"
          } else {
            html +=
              "<a href=\"\(escapeAttribute(source))\"\(titleAttr) rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-video\">\(escapeHTML(label))</a>"
          }
          return
        case .allowRemoteNoReferrer:
          break
        }
      }
      let ariaAttr = captionText.isEmpty ? "" : " aria-label=\"\(escapeAttribute(captionText))\""
      html += "<video controls src=\"\(escapeAttribute(source))\"\(titleAttr)\(ariaAttr)></video>"
    }

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
      let rawLanguage = codeBlock.language ?? ""
      let language = rawLanguage.isEmpty ? "plaintext" : rawLanguage
      // Preserve leading indentation and internal/trailing whitespace; only
      // strip the single structural terminal newline appended by CommonMark.
      var code = codeBlock.code
      if code.hasSuffix("\n") {
        code.removeLast()
      }
      if language == "mermaid" {
        html += "<pre class=\"mermaid\">"
        html += escapeHTML(code)
        html += "</pre>\n"
      } else if let codeBlock = self.codeBlock {
        html += codeBlock(language, escapeHTML(code))
      } else {
        html += "<pre><code class=\"language-\(escapeAttribute(language))\">"
        html += escapeHTML(code)
        html += "</code></pre>\n"
      }
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
      html += "<code>"
      html += escapeHTML(inlineCode.code)
      html += "</code>"
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
      listTightStack.append(sourceIndex.isTightList(unorderedList))
      html += "<ul>\n"
      descendInto(unorderedList)
      html += "</ul>\n"
      listTightStack.removeLast()
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) {
      listTightStack.append(sourceIndex.isTightList(orderedList))
      if orderedList.startIndex != 1 {
        html += "<ol start=\"\(orderedList.startIndex)\">\n"
      } else {
        html += "<ol>\n"
      }
      descendInto(orderedList)
      html += "</ol>\n"
      listTightStack.removeLast()
    }

    mutating func visitListItem(_ listItem: ListItem) {
      html += "<li>"
      let savedCheckbox = pendingListItemCheckbox
      if let checkbox = listItem.checkbox {
        if listItem.child(at: 0) is Paragraph {
          pendingListItemCheckbox = checkbox
        } else {
          emitCheckbox(checkbox, trailingSpace: listItem.childCount > 0)
        }
      }
      descendInto(listItem)
      pendingListItemCheckbox = savedCheckbox
      html += "</li>\n"
    }

    private mutating func visitAlertFirstParagraph(_ paragraph: Paragraph, markerByteCount: Int) {
      let children = Array(paragraph.children)
      guard let firstText = children.first as? Text else { return }
      let textBytes = Array(firstText.string.utf8)
      var remainderStart = min(markerByteCount, textBytes.count)
      while remainderStart < textBytes.count
        && (textBytes[remainderStart] == 0x20 || textBytes[remainderStart] == 0x09)
      {
        remainderStart += 1
      }
      if remainderStart < textBytes.count {
        let remainder = String(decoding: textBytes[remainderStart...], as: UTF8.self)
        html += "<p>"
        if children.count >= 2,
          let link = children[1] as? Link,
          sourceIndex.isUnescapedTrailingAt(firstText, before: link)
        {
          let prefix = String(decoding: textBytes[remainderStart..<(textBytes.count - 1)], as: UTF8.self)
          if !prefix.isEmpty {
            html += escapeHTML(prefix)
          }
          renderInlineVideo(link)
          if children.count > 2 {
            visitInlineChildren(Array(children[2...]))
          }
        } else {
          html += escapeHTML(remainder)
          if children.count > 1 {
            visitInlineChildren(Array(children[1...]))
          }
        }
        html += "</p>\n"
        return
      }

      var startIdx = 1
      if startIdx < children.count
        && (children[startIdx] is SoftBreak || children[startIdx] is LineBreak)
      {
        startIdx += 1
      }
      guard startIdx < children.count else { return }
      html += "<p>"
      visitInlineChildren(Array(children[startIdx...]))
      html += "</p>\n"
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
      var alertClass: String?
      var icon: String?
      var markerByteCount = 0

      // Peek into first paragraph and raw source bytes to detect unescaped GFM alert markers
      // occupying their own line or followed by horizontal whitespace.
      if let firstParagraph = blockQuote.child(at: 0) as? Paragraph,
        let firstText = firstParagraph.child(at: 0) as? Text,
        let textRange = firstText.range,
        let rawBytes = sourceIndex.slice(textRange)
      {
        let textBytes = Array(firstText.string.utf8)
        let types: [(marker: String, className: String, icon: String)] = [
          ("[!TIP]", "markdown-alert-tip", "💡"),
          ("[!NOTE]", "markdown-alert-note", "ℹ️"),
          ("[!IMPORTANT]", "markdown-alert-important", "📢"),
          ("[!WARNING]", "markdown-alert-warning", "⚠️"),
          ("[!CAUTION]", "markdown-alert-caution", "🛑"),
        ]
        for t in types {
          let markerBytes = Array(t.marker.utf8)
          let mLen = markerBytes.count
          guard rawBytes.count >= mLen, textBytes.count >= mLen else { continue }
          var matchesRaw = true
          for i in 0..<mLen where rawBytes[i] != markerBytes[i] {
            matchesRaw = false
            break
          }
          guard matchesRaw else { continue }
          var matchesText = true
          for i in 0..<mLen where textBytes[i] != markerBytes[i] {
            matchesText = false
            break
          }
          guard matchesText else { continue }
          let validBoundary: Bool
          if textBytes.count == mLen {
            if firstParagraph.childCount == 1 {
              validBoundary = true
            } else {
              let nextChild = firstParagraph.child(at: 1)
              validBoundary = (nextChild is SoftBreak) || (nextChild is LineBreak)
            }
          } else {
            let nextByte = textBytes[mLen]
            validBoundary = nextByte == 0x20 || nextByte == 0x09
          }
          if validBoundary {
            alertClass = t.className
            icon = t.icon
            markerByteCount = mLen
            break
          }
        }
      }

      if let alertClass = alertClass, let icon = icon, markerByteCount > 0,
        let firstParagraph = blockQuote.child(at: 0) as? Paragraph
      {
        html += "<blockquote class=\"markdown-alert \(alertClass)\">\n"
        html += "<span class=\"markdown-alert-icon\">\(icon)</span>\n"
        visitAlertFirstParagraph(firstParagraph, markerByteCount: markerByteCount)
        let children = Array(blockQuote.children)
        if children.count > 1 {
          for idx in 1..<children.count {
            visit(children[idx])
          }
        }
        html += "</blockquote>\n"
        return
      }

      html += "<blockquote>\n"
      descendInto(blockQuote)
      html += "</blockquote>\n"
    }

    mutating func visitLineBreak(_ lineBreak: LineBreak) {
      html += "<br>"
    }

    mutating func visitSoftBreak(_ softBreak: SoftBreak) {
      html += "<br>"
    }

    mutating func visitThematicBreak(_ thematicBreak: ThematicBreak) {
      html += "<hr>\n"
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
      html += "<del>"
      visitInlineChildren(Array(strikethrough.children))
      html += "</del>"
    }

    mutating func visitTable(_ table: Table) {
      html += "<div class=\"markdown-table-scroll\"><table>"
      descendInto(table)
      html += "</table></div>\n"
    }

    mutating func visitTableHead(_ tableHead: Table.Head) {
      html += "<thead><tr>"
      descendInto(tableHead)
      html += "</tr></thead>"
    }

    mutating func visitTableBody(_ tableBody: Table.Body) {
      guard tableBody.childCount > 0 else { return }
      html += "<tbody>"
      descendInto(tableBody)
      html += "</tbody>"
    }

    mutating func visitTableRow(_ tableRow: Table.Row) {
      html += "<tr>"
      descendInto(tableRow)
      html += "</tr>"
    }

    mutating func visitTableCell(_ tableCell: Table.Cell) {
      // Suppress parser-generated zero-span continuation cells (`^` / `||`).
      guard tableCell.colspan > 0 && tableCell.rowspan > 0 else { return }
      let tagName = tableCell.parent is Table.Head ? "th" : "td"
      var style = ""

      var current: Markup? = tableCell.parent
      while current != nil && !(current is Table) {
        current = current?.parent
      }

      if let table = current as? Table {
        let columnIndex = tableCell.indexInParent
        if columnIndex < table.columnAlignments.count,
          let alignment = table.columnAlignments[columnIndex]
        {
          switch alignment {
          case .left: style = " style=\"text-align: left;\""
          case .center: style = " style=\"text-align: center;\""
          case .right: style = " style=\"text-align: right;\""
          }
        }
      }

      var spanAttrs = ""
      if tableCell.colspan > 1 {
        spanAttrs += " colspan=\"\(tableCell.colspan)\""
      }
      if tableCell.rowspan > 1 {
        spanAttrs += " rowspan=\"\(tableCell.rowspan)\""
      }

      html += "<\(tagName)\(style)\(spanAttrs)>"
      visitInlineChildren(Array(tableCell.children))
      html += "</\(tagName)>"
    }

    mutating func visitHTMLBlock(_ htmlBlock: HTMLBlock) {
      // Same policy as typical chat UIs (ChatGPT / react-markdown default):
      // assistant markdown may *contain* angle-brackets, but they are never
      // injected as live DOM. Fenced code blocks already escape via visitCodeBlock.
      html += "<p>"
      html += escapeHTML(htmlBlock.rawHTML.trimmingCharacters(in: .whitespacesAndNewlines))
      html += "</p>\n"
    }

    mutating func visitInlineHTML(_ inlineHTML: InlineHTML) {
      html += escapeHTML(inlineHTML.rawHTML)
    }

    // MARK: - HTMLContent Escaping

    private func escapeHTML(_ string: String) -> String {
      MarkdownRenderer.escapeClientHTML(string)
    }

    private func escapeAttribute(_ string: String) -> String {
      MarkdownRenderer.escapeClientAttr(string)
    }
  }
#endif
