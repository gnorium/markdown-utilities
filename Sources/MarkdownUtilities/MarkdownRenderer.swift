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
  /// before switching to bounded escaped plain-text rendering on SERVER (`F01`).
  public static let maxServerNestingDepth = 32

  /// Maximum nested inline emphasis/strikethrough/bracket depth allowed on SERVER
  /// before switching to bounded escaped plain-text rendering (`F01`).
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
    imagePolicy: ImagePolicy = .allowRemoteNoReferrer,
    codeBlock: ((String, String) -> String)? = nil
  ) -> String {
    #if CLIENT
      let _ = imagePolicy
      return renderClient(markdown)
    #elseif SERVER
      let normalized = markdown
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      if exceedsServerNestingSafety(normalized) {
        return renderBoundedPlainTextHTML(normalized)
      }
      let document = Document(parsing: normalized)
      var visitor = HTMLVisitor(imagePolicy: imagePolicy)
      visitor.codeBlock = codeBlock
      visitor.visit(document)
      return visitor.html.trimmingCharacters(in: .whitespacesAndNewlines)
    #else
      #error("MarkdownRenderer requires either CLIENT or SERVER to be defined")
    #endif
  }

  /// Iterative O(N), O(1)-stack pre-scan checking whether `markdown` exceeds
  /// `maxDepth` block-quote/container levels (respecting fenced code blocks and
  /// thematic breaks). Pure UTF-8 byte arithmetic (Embedded Swift / WASM safe).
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
            } else {
              break
            }
          }
          if spaces <= 3 && fPos < lineEnd && bytes[fPos] == fenceChar {
            var run = 0
            while fPos + run < lineEnd && bytes[fPos + run] == fenceChar { run += 1 }
            if run >= fenceLen && isRestBlank(from: fPos + run, to: lineEnd) {
              inFence = false
            }
          }
          lineStart = nextLineStart
          continue
        }
      } else {
        while openContainers.count > matched { openContainers.removeLast() }
      }

      if isRestBlank(from: pos, to: lineEnd) {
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
        if indent >= 4 || pos >= lineEnd { break }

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
              break
            }
          }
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
          if isTB && tbCount >= 3 { break }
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
              if openContainers.count > maxDepth { return true }
              continue
            }
          }
        }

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
    /// conversion (`F01`).
    public static func plainText(_ markdown: String, maxCharacters: Int? = nil) -> String {
      if let maxCharacters, maxCharacters <= 0 { return "" }
      let normalized = markdown
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      if exceedsServerNestingSafety(normalized) {
        return iterativePlainText(normalized, maxCharacters: maxCharacters)
      }
      if let maxCharacters,
        let sliced = sliceForPlainTextPreview(normalized, maxCharacters: maxCharacters)
      {
        var reader = PlainTextReader(maxCharacters: maxCharacters)
        reader.visit(Document(parsing: sliced))
        if reader.emittedCount >= maxCharacters {
          return reader.output
        }
      }
      var reader = PlainTextReader(maxCharacters: maxCharacters)
      reader.visit(Document(parsing: normalized))
      return reader.output
    }

    private static func exceedsServerNestingSafety(_ normalized: String) -> Bool {
      exceedsNestingLimit(normalized, maxDepth: maxServerNestingDepth)
        || exceedsInlineNestingLimit(normalized, maxDepth: maxServerInlineNestingDepth)
    }

    /// Iterative O(N) guard against deeply nested inline emphasis, strikethrough,
    /// or image/link brackets (e.g. 5,000 nested `**...**` or `![![...`) that
    /// would otherwise recurse proportionally in `swift-markdown`'s converter.
    private static func exceedsInlineNestingLimit(_ normalized: String, maxDepth: Int) -> Bool {
      let bytes = Array(normalized.utf8)
      let count = bytes.count
      if count < maxDepth * 2 { return false }

      @inline(__always)
      func isASCIIWS(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
      }

      @inline(__always)
      func isASCIIPunct(_ b: UInt8) -> Bool {
        (b >= 33 && b <= 47) || (b >= 58 && b <= 64)
          || (b >= 91 && b <= 96) || (b >= 123 && b <= 126)
      }

      var inFence = false
      var fenceChar: UInt8 = 0
      var fenceLen = 0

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

        // Strip leading blockquote prefixes & spaces to detect fences / blank lines.
        var scan = lineStart
        while scan < lineEnd {
          var sp = 0
          while scan + sp < lineEnd && sp < 4 && bytes[scan + sp] == 0x20 { sp += 1 }
          if sp <= 3 && scan + sp < lineEnd && bytes[scan + sp] == 0x3E {
            scan += sp + 1
            if scan < lineEnd && bytes[scan] == 0x20 { scan += 1 }
          } else {
            break
          }
        }
        var lead = scan
        while lead < lineEnd && (bytes[lead] == 0x20 || bytes[lead] == 0x09) { lead += 1 }

        if inFence {
          let indent = lead - scan
          if indent <= 3 && lead < lineEnd && bytes[lead] == fenceChar {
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
          resetParagraph()
          lineStart = nextLine
          continue
        }

        // Opening code fence?
        if lead - scan <= 3 && (bytes[lead] == 0x60 || bytes[lead] == 0x7E) {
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
              resetParagraph()
              inFence = true
              fenceChar = ch
              fenceLen = run
              lineStart = nextLine
              continue
            }
          }
        }

        // Scan inline tokens on this line (skipping backslash escapes and inline code spans).
        var i = lead
        while i < lineEnd {
          let b = bytes[i]
          if b == 0x5C && i + 1 < lineEnd && isASCIIPunct(bytes[i + 1]) {
            i += 2
            continue
          }
          if b == 0x60 {
            var run = 1
            while i + run < lineEnd && bytes[i + run] == 0x60 { run += 1 }
            // Skip inline code span if closed on this line (bounded lookahead).
            var j = i + run
            var foundClose = -1
            while j < lineEnd {
              if bytes[j] == 0x60 {
                var cRun = 1
                while j + cRun < lineEnd && bytes[j + cRun] == 0x60 { cRun += 1 }
                if cRun == run {
                  foundClose = j + cRun
                  break
                }
                j += cRun
              } else {
                j += 1
              }
            }
            i = foundClose >= 0 ? foundClose : i + run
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
            let beforeWS = (i == lead) || isASCIIWS(bytes[i - 1])
            let afterWS = (runEnd == lineEnd) || isASCIIWS(bytes[runEnd])
            let beforePunct = !beforeWS && isASCIIPunct(bytes[i - 1])
            let afterPunct = !afterWS && isASCIIPunct(bytes[runEnd])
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
        lineStart = nextLine
      }
      return false
    }

    /// Safe `<p>`-wrapped HTML-escaped plain-text fallback when a stored
    /// Markdown body exceeds `maxServerNestingDepth` (`F01`), preserving
    /// paragraph and line breaks without invoking recursive cmark conversion.
    private static func renderBoundedPlainTextHTML(_ normalized: String) -> String {
      let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
      var paragraphs: [String] = []
      var currentLines: [String] = []

      func escape(_ s: Substring) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for ch in s {
          switch ch {
          case "&": out.append("&amp;")
          case "<": out.append("&lt;")
          case ">": out.append("&gt;")
          case "\"": out.append("&quot;")
          case "'": out.append("&#39;")
          default: out.append(ch)
          }
        }
        return out
      }

      func flushParagraph() {
        guard !currentLines.isEmpty else { return }
        paragraphs.append("<p>" + currentLines.joined(separator: "<br>") + "</p>")
        currentLines.removeAll(keepingCapacity: true)
      }

      for line in lines {
        let isBlank = line.allSatisfy { $0 == " " || $0 == "\t" }
        if isBlank {
          flushParagraph()
        } else {
          currentLines.append(escape(line))
        }
      }
      flushParagraph()
      return paragraphs.joined(separator: "\n")
    }

    /// Iterative plain-text extraction used when Markdown exceeds server nesting
    /// limits: strips block-quote, list, and ATX heading prefixes without
    /// recursion, collapsing whitespace and stopping at `maxCharacters`.
    private static func iterativePlainText(_ normalized: String, maxCharacters: Int?) -> String {
      var output = ""
      if let limit = maxCharacters {
        output.reserveCapacity(min(limit, 1_024))
      }
      var emittedCount = 0
      var pendingSpace = false

      let bytes = Array(normalized.utf8)
      let count = bytes.count
      var lineStart = 0

      while lineStart < count {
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
        if pos < lineEnd && bytes[pos] == 0x23 {
          var hashes = 0
          while pos + hashes < lineEnd && hashes < 6 && bytes[pos + hashes] == 0x23 { hashes += 1 }
          if pos + hashes == lineEnd
            || bytes[pos + hashes] == 0x20
            || bytes[pos + hashes] == 0x09
          {
            pos += hashes
            while pos < lineEnd && (bytes[pos] == 0x20 || bytes[pos] == 0x09) { pos += 1 }
          }
        }

        if pos < lineEnd {
          if !output.isEmpty { pendingSpace = true }
          let lineStr = String(decoding: bytes[pos..<lineEnd], as: UTF8.self)
          for ch in lineStr {
            if ch.isWhitespace {
              if !output.isEmpty { pendingSpace = true }
            } else {
              if pendingSpace {
                if let limit = maxCharacters, emittedCount >= limit { return output }
                output.append(" ")
                emittedCount += 1
                pendingSpace = false
              }
              if let limit = maxCharacters, emittedCount >= limit { return output }
              output.append(ch)
              emittedCount += 1
            }
          }
        }

        lineStart = nextLine
      }
      return output
    }

    /// Pre-slices very large Markdown inputs on a safe top-level blank-line
    /// boundary once generous non-syntax content has accumulated (and no
    /// reference-style link pattern was seen), avoiding full-body AST allocation
    /// for 500-character previews (`F01`).
    private static func sliceForPlainTextPreview(_ normalized: String, maxCharacters: Int) -> String? {
      let minTotalBytes = max(maxCharacters * 16, 8_192)
      let bytes = Array(normalized.utf8)
      guard bytes.count > minTotalBytes else { return nil }
      let targetVisibleUnits = max(maxCharacters * 4, 2_048)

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

    /// The text a document's syntax holds, in order, a space between blocks,
    /// collapsing whitespace incrementally and stopping early at `maxCharacters`.
    private struct PlainTextReader: MarkupWalker {
      let maxCharacters: Int?
      var output = ""
      var emittedCount = 0
      var reachedLimit = false
      private var pendingSpace = false

      init(maxCharacters: Int? = nil) {
        self.maxCharacters = maxCharacters
        if let limit = maxCharacters {
          output.reserveCapacity(min(limit, 1_024))
        }
      }

      private mutating func appendCollapsed(_ chunk: String) {
        guard !reachedLimit else { return }
        for ch in chunk {
          if ch.isWhitespace {
            if !output.isEmpty { pendingSpace = true }
          } else {
            if pendingSpace {
              if let limit = maxCharacters, emittedCount >= limit {
                reachedLimit = true
                return
              }
              output.append(" ")
              emittedCount += 1
              pendingSpace = false
            }
            if let limit = maxCharacters, emittedCount >= limit {
              reachedLimit = true
              return
            }
            output.append(ch)
            emittedCount += 1
          }
        }
      }

      mutating func defaultVisit(_ markup: any Markup) {
        guard !reachedLimit else { return }
        if markup is BlockMarkup, !output.isEmpty { pendingSpace = true }
        for child in markup.children {
          if reachedLimit { break }
          visit(child)
        }
      }
      mutating func visitText(_ text: Text) {
        guard !reachedLimit else { return }
        appendCollapsed(text.string)
      }
      mutating func visitInlineCode(_ code: InlineCode) {
        guard !reachedLimit else { return }
        appendCollapsed(code.code)
      }
      mutating func visitCodeBlock(_ code: CodeBlock) {
        guard !reachedLimit else { return }
        if !output.isEmpty { pendingSpace = true }
        appendCollapsed(code.code)
        if !output.isEmpty { pendingSpace = true }
      }
      mutating func visitSoftBreak(_ softBreak: SoftBreak) {
        guard !reachedLimit else { return }
        if !output.isEmpty { pendingSpace = true }
      }
      mutating func visitLineBreak(_ lineBreak: LineBreak) {
        guard !reachedLimit else { return }
        if !output.isEmpty { pendingSpace = true }
      }
      mutating func visitInlineHTML(_ html: InlineHTML) {
        guard !reachedLimit else { return }
        appendCollapsed(html.rawHTML)
      }
      mutating func visitHTMLBlock(_ html: HTMLBlock) {
        guard !reachedLimit else { return }
        if !output.isEmpty { pendingSpace = true }
        appendCollapsed(html.rawHTML)
        if !output.isEmpty { pendingSpace = true }
      }
      mutating func visitImage(_ image: Image) {
        guard !reachedLimit else { return }
        appendCollapsed(image.plainText)
      }
    }
  #endif
}

extension MarkdownRenderer {
  private static let maxClientDepth = 16
  static let maxClientTableCells = 50_000
  static let maxClientTableBytes = 2 * 1024 * 1024

  /// Lightweight CommonMark subset for Embedded / WASM (no swift-markdown).
  /// Streaming-safe: an unclosed `` ``` `` or `~~~` fence is rendered as an open code block.
  static func renderClient(_ markdown: String, depth: Int = 0) -> String {
    var remainingTableCells = maxClientTableCells
    var remainingTableBytes = maxClientTableBytes
    return renderClient(
      markdown,
      depth: depth,
      remainingTableCells: &remainingTableCells,
      remainingTableBytes: &remainingTableBytes)
  }

  private static func renderClient(
    _ markdown: String,
    depth: Int,
    remainingTableCells: inout Int,
    remainingTableBytes: inout Int
  ) -> String {
    let normalized = stringReplace(stringReplace(markdown, "\r\n", "\n"), "\r", "\n")
    let lines = stringSplit(normalized, separator: "\n")
    var chunks: [String] = []
    var i = 0
    var inFence = false
    var fenceByte: UInt8 = 0
    var fenceLength = 0
    var fenceIndent = 0
    var fenceLang = ""
    var fenceBody: [String] = []

    func flushParagraph(_ buf: inout [String]) {
      guard !buf.isEmpty else { return }
      chunks.append("<p>")
      for (idx, line) in buf.enumerated() {
        if idx > 0 { chunks.append("<br>\n") }
        chunks.append(renderInlines(line, depth: 0))
      }
      chunks.append("</p>\n")
      buf = []
    }

    func flushFence() {
      let code = stringJoin(fenceBody, separator: "\n")
      let lang = stringIsEmpty(fenceLang) ? "plaintext" : fenceLang
      chunks.append("<pre><code class=\"language-")
      chunks.append(escapeClientAttr(lang))
      chunks.append("\">")
      chunks.append(escapeClientHTML(code))
      chunks.append("</code></pre>\n")
      inFence = false
      fenceByte = 0
      fenceLength = 0
      fenceIndent = 0
      fenceLang = ""
      fenceBody = []
    }

    var paragraph: [String] = []

    while i < lines.count {
      let line = lines[i]
      let trimmed = stringTrim(line)

      if inFence {
        if isClosingFence(line, byte: fenceByte, minLength: fenceLength) {
          flushFence()
        } else {
          fenceBody.append(stripLeadingSpaces(line, upTo: fenceIndent))
        }
        i += 1
        continue
      }

      if let open = parseOpeningFence(line) {
        flushParagraph(&paragraph)
        inFence = true
        fenceByte = open.byte
        fenceLength = open.length
        fenceIndent = open.indent
        fenceLang = open.language
        fenceBody = []
        i += 1
        continue
      }

      if stringIsEmpty(trimmed) {
        flushParagraph(&paragraph)
        i += 1
        continue
      }

      if let heading = parseHeading(trimmed) {
        flushParagraph(&paragraph)
        let level = min(heading.level + 1, 6)
        let lvlStr = intToString(level)
        chunks.append("<h")
        chunks.append(lvlStr)
        if let id = heading.id {
          chunks.append(" id=\"")
          chunks.append(escapeClientAttr(id))
          chunks.append("\"")
        }
        chunks.append(">")
        chunks.append(renderInlines(heading.text, depth: 0))
        chunks.append("</h")
        chunks.append(lvlStr)
        chunks.append(">\n")
        i += 1
        continue
      }

      if depth < maxClientDepth, startsBlockquote(line) {
        flushParagraph(&paragraph)
        var quotedLines: [String] = []
        while i < lines.count {
          guard let stripped = stripBlockquotePrefix(lines[i]) else { break }
          quotedLines.append(stripped)
          i += 1
        }
        let inner = renderClient(
          stringJoin(quotedLines, separator: "\n"),
          depth: depth + 1,
          remainingTableCells: &remainingTableCells,
          remainingTableBytes: &remainingTableBytes)
        chunks.append("<blockquote>\n")
        chunks.append(inner)
        chunks.append("\n</blockquote>\n")
        continue
      }

      if let table = parseClientTable(
        lines: lines,
        start: i,
        remainingTableCells: &remainingTableCells,
        remainingTableBytes: &remainingTableBytes)
      {
        flushParagraph(&paragraph)
        chunks.append(table.html)
        i = table.nextIndex
        continue
      }

      if isThematicBreak(line) {
        flushParagraph(&paragraph)
        chunks.append("<hr>\n")
        i += 1
        continue
      }

      if stringStartsWith(trimmed, "- ") || stringStartsWith(trimmed, "* ") || stringStartsWith(trimmed, "+ ") {
        flushParagraph(&paragraph)
        chunks.append("<ul>\n")
        while i < lines.count {
          let itemLine = stringTrim(lines[i])
          if isThematicBreak(lines[i]) { break }
          if stringStartsWith(itemLine, "- ") || stringStartsWith(itemLine, "* ") || stringStartsWith(itemLine, "+ ") {
            let text = stringSubstring(itemLine, from: 2)
            chunks.append("<li>")
            chunks.append(renderInlines(text, depth: 0))
            chunks.append("</li>\n")
            i += 1
          } else {
            break
          }
        }
        chunks.append("</ul>\n")
        continue
      }

      if let firstItem = parseOrderedListItem(trimmed) {
        flushParagraph(&paragraph)
        if firstItem.start != 1 {
          chunks.append("<ol start=\"")
          chunks.append(intToString(firstItem.start))
          chunks.append("\">\n")
        } else {
          chunks.append("<ol>\n")
        }
        var text = firstItem.text
        while true {
          chunks.append("<li>")
          chunks.append(renderInlines(text, depth: 0))
          chunks.append("</li>\n")
          i += 1
          guard i < lines.count else { break }
          let next = stringTrim(lines[i])
          guard let more = parseOrderedListItem(next) else { break }
          text = more.text
        }
        chunks.append("</ol>\n")
        continue
      }

      paragraph.append(line)
      i += 1
    }

    if inFence {
      // Streaming: still emit the open fence body as a code block.
      flushFence()
    }
    flushParagraph(&paragraph)
    return stringTrim(stringJoin(chunks, separator: ""))
  }

  private static func stripLeadingSpaces(_ line: String, upTo maxSpaces: Int) -> String {
    guard maxSpaces > 0 else { return line }
    let utf8 = Array(line.utf8)
    var removed = 0
    while removed < maxSpaces && removed < utf8.count && utf8[removed] == 32 {
      removed += 1
    }
    if removed < maxSpaces && removed < utf8.count && utf8[removed] == 9 {
      // CommonMark §2.2 & §4.5: a tab encountered while stripping up to
      // `maxSpaces` (1–3) columns of fence indentation partially expands at
      // tab stop 4, emitting the remaining spaces after the stripped prefix.
      let tabWidth = 4 - (removed % 4)
      let remaining = maxSpaces - removed
      let leftover = tabWidth > remaining ? (tabWidth - remaining) : 0
      var out: [UInt8] = []
      out.reserveCapacity(leftover + (utf8.count - removed - 1))
      var s = 0
      while s < leftover {
        out.append(32)
        s += 1
      }
      var k = removed + 1
      while k < utf8.count {
        out.append(utf8[k])
        k += 1
      }
      return String(decoding: out, as: UTF8.self)
    }
    guard removed > 0 else { return line }
    return String(decoding: utf8[removed..<utf8.count], as: UTF8.self)
  }

  private static func startsBlockquote(_ line: String) -> Bool {
    let utf8 = Array(line.utf8)
    var lead = 0
    while lead < utf8.count && lead < 3 && utf8[lead] == 32 { lead += 1 }
    return lead < utf8.count && utf8[lead] == 62 /* '>' */
  }

  private static func stripBlockquotePrefix(_ line: String) -> String? {
    let utf8 = Array(line.utf8)
    var lead = 0
    while lead < utf8.count && lead < 3 && utf8[lead] == 32 { lead += 1 }
    guard lead < utf8.count, utf8[lead] == 62 /* '>' */ else { return nil }
    var after = lead + 1
    if after < utf8.count && utf8[after] == 32 { after += 1 }
    return String(decoding: utf8[after..<utf8.count], as: UTF8.self)
  }

  private static func isThematicBreak(_ line: String) -> Bool {
    let utf8 = Array(line.utf8)
    var idx = 0
    while idx < utf8.count && idx < 3 && utf8[idx] == 32 { idx += 1 }
    guard idx < utf8.count else { return false }
    let marker = utf8[idx]
    guard marker == 45 /* '-' */ || marker == 42 /* '*' */ || marker == 95 /* '_' */ else {
      return false
    }
    var count = 0
    while idx < utf8.count {
      let b = utf8[idx]
      if b == marker {
        count += 1
      } else if b != 32 && b != 9 {
        return false
      }
      idx += 1
    }
    return count >= 3
  }

  private static func parseOpeningFence(_ line: String) -> (byte: UInt8, length: Int, indent: Int, language: String)? {
    let utf8 = Array(line.utf8)
    var indent = 0
    while indent < utf8.count && indent < 3 && utf8[indent] == 32 { indent += 1 }
    guard indent < utf8.count, utf8[indent] == 96 || utf8[indent] == 126 else { return nil }
    let marker = utf8[indent]
    var run = 0
    while indent + run < utf8.count, utf8[indent + run] == marker { run += 1 }
    guard run >= 3 else { return nil }
    let infoStart = indent + run
    if marker == 96 {
      for j in infoStart..<utf8.count where utf8[j] == 96 { return nil }
    }
    let lang = stringTrim(String(decoding: utf8[infoStart..<utf8.count], as: UTF8.self))
    return (marker, run, indent, lang)
  }

  private static func isClosingFence(_ line: String, byte: UInt8, minLength: Int) -> Bool {
    let utf8 = Array(line.utf8)
    var idx = 0
    while idx < utf8.count && idx < 3 && utf8[idx] == 32 { idx += 1 }
    var run = 0
    while idx + run < utf8.count, utf8[idx + run] == byte { run += 1 }
    guard run >= minLength else { return false }
    for j in (idx + run)..<utf8.count {
      if utf8[j] != 32 && utf8[j] != 9 { return false }
    }
    return true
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
    case raw(String)
    case delim(Int)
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

  private static func extractHeadingID(_ text: String) -> (text: String, id: String?) {
    let bytes = Array(text.utf8)
    var end = bytes.count
    while end > 0 && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
    guard end >= 4, bytes[end - 1] == 125 /* '}' */ else { return (text, nil) }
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
        while textEnd > 0 && (bytes[textEnd - 1] == 32 || bytes[textEnd - 1] == 9) {
          textEnd -= 1
        }
        let stripped = String(decoding: bytes[0..<textEnd], as: UTF8.self)
        return (stripped, id)
      }
      open -= 1
    }
    return (text, nil)
  }

  private static func parseHeading(_ line: String) -> (level: Int, text: String, id: String?)? {
    var level = 0
    let utf8 = Array(line.utf8)
    while level < utf8.count, utf8[level] == 35 /* # */, level < 6 {
      level += 1
    }
    guard level > 0, level < utf8.count, utf8[level] == 32 else { return nil }
    let rawText = stringTrim(stringSubstring(line, from: level + 1))
    let extracted = extractHeadingID(rawText)
    return (level, extracted.text, extracted.id)
  }

  /// `7. item` → `(7, "item")`. Marker is 1–9 digits, then `. `.
  private static func parseOrderedListItem(_ line: String) -> (start: Int, text: String)? {
    let utf8 = Array(line.utf8)
    var i = 0
    var number = 0
    while i < utf8.count, utf8[i] >= 48, utf8[i] <= 57 {
      guard i < 9 else { return nil }
      number = number * 10 + Int(utf8[i] - 48)
      i += 1
    }
    guard i > 0, i + 1 < utf8.count, utf8[i] == 46, utf8[i + 1] == 32 else { return nil }
    return (number, stringSubstring(line, from: i + 2))
  }

    private enum ClientTableAlignment {
      case none
      case left
      case center
      case right
    }

    private static func splitClientTableRow(_ line: String) -> [String]? {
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
      var cells: [String] = []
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
          cells.append(stringTrim(String(decoding: bytes[cellStart..<i], as: UTF8.self)))
          cellStart = i + 1
        }
        i += 1
      }
      guard sawPipe else { return nil }
      cells.append(stringTrim(String(decoding: bytes[cellStart..<end], as: UTF8.self)))
      return cells
    }

    private static func parseClientTableAlignments(_ line: String) -> [ClientTableAlignment]? {
      guard let rawCells = splitClientTableRow(line), !rawCells.isEmpty else { return nil }
      var alignments: [ClientTableAlignment] = []
      alignments.reserveCapacity(rawCells.count)
      for cell in rawCells {
        let bytes = Array(cell.utf8)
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

    private static func parseClientTable(
      lines: [String],
      start: Int,
      remainingTableCells: inout Int,
      remainingTableBytes: inout Int
    ) -> (html: String, nextIndex: Int)? {
      guard remainingTableCells > 0, remainingTableBytes > 0, start + 1 < lines.count else {
        return nil
      }
      let headerLine = lines[start]
      let separatorLine = lines[start + 1]
      guard stringContains(headerLine, "|"), stringContains(separatorLine, "|") else { return nil }
      guard let headerCells = splitClientTableRow(headerLine),
        let alignments = parseClientTableAlignments(separatorLine),
        headerCells.count == alignments.count
      else { return nil }

      let columnCount = headerCells.count
      guard columnCount > 0 else { return nil }
      if columnCount > remainingTableCells {
        remainingTableCells = 0
        return nil
      }

      var localRemainingCells = remainingTableCells - columnCount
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

      guard appendChecked("<div class=\"markdown-table-scroll\"><table><thead><tr>") else {
        remainingTableBytes = 0
        return nil
      }
      var col = 0
      while col < columnCount {
        guard appendChecked("<th"),
          appendAlignmentAttr(alignments[col]),
          appendChecked(">"),
          appendChecked(stringIsEmpty(headerCells[col]) ? "" : renderInlines(headerCells[col], depth: 0)),
          appendChecked("</th>")
        else {
          remainingTableBytes = 0
          return nil
        }
        col += 1
      }
      guard appendChecked("</tr></thead>") else {
        remainingTableBytes = 0
        return nil
      }
      var i = start + 2
      var wroteBody = false
      while i < lines.count {
        let rowTrimmed = stringTrim(lines[i])
        if stringIsEmpty(rowTrimmed) || !stringContains(rowTrimmed, "|") { break }
        if let _ = parseOpeningFence(lines[i]) { break }
        if let _ = parseHeading(rowTrimmed) { break }
        guard let rowCells = splitClientTableRow(rowTrimmed) else { break }
        if columnCount > localRemainingCells {
          remainingTableCells = 0
          return nil
        }
        localRemainingCells -= columnCount
        if !wroteBody {
          guard appendChecked("<tbody>") else {
            remainingTableBytes = 0
            return nil
          }
          wroteBody = true
        }
        guard appendChecked("<tr>") else {
          remainingTableBytes = 0
          return nil
        }
        var c = 0
        while c < columnCount {
          let cellText = c < rowCells.count ? rowCells[c] : ""
          guard appendChecked("<td"),
            appendAlignmentAttr(alignments[c]),
            appendChecked(">"),
            appendChecked(stringIsEmpty(cellText) ? "" : renderInlines(cellText, depth: 0)),
            appendChecked("</td>")
          else {
            remainingTableBytes = 0
            return nil
          }
          c += 1
        }
        guard appendChecked("</tr>") else {
          remainingTableBytes = 0
          return nil
        }
        i += 1
      }
      if wroteBody {
        guard appendChecked("</tbody>") else {
          remainingTableBytes = 0
          return nil
        }
      }
      guard appendChecked("</table></div>\n") else {
        remainingTableBytes = 0
        return nil
      }
      remainingTableCells = localRemainingCells
      remainingTableBytes -= out.count
      return (String(decoding: out, as: UTF8.self), i)
    }

    private static func isASCIIPunctuation(_ byte: UInt8) -> Bool {
      (byte >= 33 && byte <= 47) || (byte >= 58 && byte <= 64)
        || (byte >= 91 && byte <= 96) || (byte >= 123 && byte <= 126)
    }

    // swiftformat:disable all
    /// Coalesced Unicode 17.0 General Category P (Pc/Pd/Pe/Pf/Pi/Po/Ps) and
    /// S (Sc/Sk/Sm/So) ranges for U+0080...U+10FFFF (CommonMark §2.1, `F29`).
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
    /// Pure integer binary search (Embedded Swift / WASM safe, `F29`).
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
    /// control bytes (`< 0x20`, `0x7F`) untouched for `isSafeDestination` (`F28`).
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
    /// `"..."` / `'...'` / `(...)` titles (`F28`). Pure UTF-8 byte arithmetic.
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
        var trimmedStart = destStart
        var trimmedEnd = pos
        while trimmedStart < trimmedEnd && (bytes[trimmedStart] == 32 || bytes[trimmedStart] == 9) {
          trimmedStart += 1
        }
        while trimmedEnd > trimmedStart && (bytes[trimmedEnd - 1] == 32 || bytes[trimmedEnd - 1] == 9) {
          trimmedEnd -= 1
        }
        decodedDestination = normalizeDestination(
          unescapeMarkdownDestination(bytes[trimmedStart..<trimmedEnd]))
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

    private static func unescapeMarkdownDestination(_ bytes: ArraySlice<UInt8>) -> String {
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count)
      var idx = bytes.startIndex
      let end = bytes.endIndex
      while idx < end {
        let b = bytes[idx]
        if b == 92 /* '\' */, idx + 1 < end, isASCIIPunctuation(bytes[idx + 1]) {
          out.append(bytes[idx + 1])
          idx += 2
        } else {
          out.append(b)
          idx += 1
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    private static func renderInlines(_ text: String, depth: Int = 0) -> String {
      if depth >= maxClientDepth { return escapeClientHTML(text) }
      let bytes = Array(text.utf8)
      func slice(_ start: Int, _ end: Int) -> String {
        String(decoding: bytes[start..<end], as: UTF8.self)
      }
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

      // Phase 1: linear inline tokenization (escapes, code spans, links, emphasis runs, text).
      var pieces: [ClientInlinePiece] = []
      var delims: [ClientDelimNode] = []

      // Track remaining unclosed link scans so adversarial inputs never degrade to O(n^2).
      var noCloseBracket = false
      var noCloseParen = false
      var parenScanBudget = bytes.count * 2
      var nextCloseBracket = -1

      var i = 0
      while i < bytes.count {
        let byte = bytes[i]
        if byte == 92, i + 1 < bytes.count, isASCIIPunctuation(bytes[i + 1]) {
          pieces.append(.text(i + 1, i + 2))
          i += 2
          continue
        }
        if byte == 96 {
          var length = 1
          while i + length < bytes.count, bytes[i + length] == 96 { length += 1 }
          if let closing = closingBacktick(after: i + length, length: length) {
            pieces.append(.code(i + length, closing))
            i = closing + length
            continue
          }
          // Unmatched backtick run: consume the whole run literally per CommonMark.
          pieces.append(.text(i, i + length))
          i += length
          continue
        }
        if byte == 91 && !noCloseBracket && !noCloseParen { // CommonMark §6.3 inline link [label](dest optional-title)
          var endLabel: Int
          if nextCloseBracket > i {
            endLabel = nextCloseBracket
          } else {
            endLabel = i + 1
            while endLabel < bytes.count {
              if bytes[endLabel] == 92, endLabel + 1 < bytes.count, isASCIIPunctuation(bytes[endLabel + 1]) {
                endLabel += 2
                continue
              }
              if bytes[endLabel] == 93 { break }
              endLabel += 1
            }
            nextCloseBracket = endLabel
          }
          if endLabel >= bytes.count {
            noCloseBracket = true
          } else if endLabel + 1 < bytes.count, bytes[endLabel + 1] == 40 {
            switch parseClientInlineLink(
              in: bytes, afterOpenParen: endLabel + 2, parenScanBudget: &parenScanBudget)
            {
            case .matched(let decodedDestination, let parsedTitle, let closeParenIndex):
              let renderedLabel = renderInlines(slice(i + 1, endLabel), depth: depth + 1)
              if isSafeDestination(decodedDestination, allowMailto: true) {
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
                pieces.append(.raw(String(decoding: linkBytes, as: UTF8.self)))
              } else {
                pieces.append(.raw(renderedLabel))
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
        if byte == 42 || byte == 95 {
          var runEnd = i + 1
          while runEnd < bytes.count, bytes[runEnd] == byte { runEnd += 1 }
          let runLen = runEnd - i
          let runFlank = flanking(i, runLen)
          if !runFlank.opens && !runFlank.closes {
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
          if b == 92 || b == 96 || b == 91 || b == 42 || b == 95 { break }
          i += 1
        }
        pieces.append(.text(runStart, i))
      }

      // Phase 2: linear CommonMark §6.2 delimiter-stack emphasis resolution.
      if !delims.isEmpty {
        // Indexed by (isStar ? 6 : 0) + (closer.origCount % 3) * 2 + (closer.canOpen ? 1 : 0).
        var openersBottom = [Int](repeating: -1, count: 12)

        func unlink(_ idx: Int) {
          let p = delims[idx].prev
          let n = delims[idx].next
          if p != -1 { delims[p].next = n }
          if n != -1 { delims[n].prev = p }
          delims[idx].prev = -1
          delims[idx].next = -1
        }

        var closer = 0
        while closer != -1 {
          guard delims[closer].canClose && delims[closer].count > 0 else {
            closer = delims[closer].next
            continue
          }

          let cByte = delims[closer].byte
          let cOrig = delims[closer].origCount
          let cCanOpen = delims[closer].canOpen
          let cMod3 = cOrig % 3
          let bottomSlot = (cByte == 42 ? 6 : 0) + cMod3 * 2 + (cCanOpen ? 1 : 0)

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

            let oCount = delims[matchedOpener].count
            let cCount = delims[closer].count
            // Consume 2 (<strong>) when both sides have >= 2 delimiters, except when both counts
            // are odd so `***bold italic***` nests inner <em> inside outer <strong>.
            let useDelims =
              (oCount >= 2 && cCount >= 2 && !(oCount % 2 == 1 && cCount % 2 == 1)) ? 2 : 1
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

      // Phase 3: linear UTF-8 HTML emission.
      var out: [UInt8] = []
      out.reserveCapacity(bytes.count + 32)
      func appendRaw(_ s: String) { out.append(contentsOf: s.utf8) }
      func appendEscapedSlice(_ start: Int, _ end: Int) {
        var p = start
        while p < end {
          let b = bytes[p]
          switch b {
          case 38: out.append(contentsOf: [38, 97, 109, 112, 59])       // &amp;
          case 60: out.append(contentsOf: [38, 108, 116, 59])           // &lt;
          case 62: out.append(contentsOf: [38, 103, 116, 59])           // &gt;
          case 34: out.append(contentsOf: [38, 113, 117, 111, 116, 59]) // &quot;
          case 39: out.append(contentsOf: [38, 35, 51, 57, 59])         // &#39;
          default: out.append(b)
          }
          p += 1
        }
      }

      for piece in pieces {
        switch piece {
        case .text(let start, let end):
          appendEscapedSlice(start, end)
        case .code(let start, let end):
          appendRaw("<code>")
          appendEscapedSlice(start, end)
          appendRaw("</code>")
        case .raw(let html):
          appendRaw(html)
        case .delim(let delimIdx):
          let d = delims[delimIdx]
          for tag in d.closeBefore {
            appendRaw(tag == 2 ? "</strong>" : "</em>")
          }
          var remaining = d.count
          while remaining > 0 {
            out.append(d.byte)
            remaining -= 1
          }
          var openIdx = d.openAfter.count - 1
          while openIdx >= 0 {
            appendRaw(d.openAfter[openIdx] == 2 ? "<strong>" : "<em>")
            openIdx -= 1
          }
        }
      }
      return String(decoding: out, as: UTF8.self)
    }

    private static func escapeClientHTML(_ string: String) -> String {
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

    private static func escapeClientAttr(_ string: String) -> String {
      var s = stringReplace(string, "&", "&amp;")
      s = stringReplace(s, "\"", "&quot;")
      s = stringReplace(s, "'", "&#39;")
      return s
    }
  }

#if SERVER
  /// Visitor that converts Markdown AST to HTMLContent
  private struct HTMLVisitor: MarkupWalker {
    var html = ""
    let imagePolicy: MarkdownRenderer.ImagePolicy
    var codeBlock: ((String, String) -> String)?
    private var skipPrefix: String?
    private var linkDepth = 0

    init(imagePolicy: MarkdownRenderer.ImagePolicy = .allowRemoteNoReferrer) {
      self.imagePolicy = imagePolicy
    }

    private static let headingAnchorRegex = try! NSRegularExpression(pattern: #"\s*\{#([^}]+)\}\s*$"#)

    mutating func visitHeading(_ heading: Heading) {
      let level = min(heading.level + 1, 6)
      let children = Array(heading.children)

      // Strip `{#custom-id}` only from the trailing Text node so inline formatting
      // (`*em*`, `**strong**`, `` `code` ``) in the heading stays intact.
      if let lastText = children.last as? Text {
        let raw = lastText.string
        if let match = Self.headingAnchorRegex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
          let idRange = Range(match.range(at: 1), in: raw),
          let fullRange = Range(match.range, in: raw)
        {
          let id = String(raw[idRange]).trimmingCharacters(in: .whitespaces)
          if !id.isEmpty {
            let trimmedTail = String(raw[raw.startIndex..<fullRange.lowerBound])
            html += "<h\(level) id=\"\(escapeAttribute(id))\">"
            for child in children.dropLast() {
              visit(child)
            }
            if !trimmedTail.isEmpty {
              html += escapeHTML(trimmedTail)
            }
            html += "</h\(level)>\n"
            return
          }
        }
      }
      html += "<h\(level)>"
      descendInto(heading)
      html += "</h\(level)>\n"
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
      let children = Array(paragraph.children)
      if children.count == 1, let image = children[0] as? Image {
        renderFigure(image)
        return
      }
      html += "<p>"
      descendInto(paragraph)
      html += "</p>\n"
    }

    mutating func visitText(_ text: Text) {
      var s = text.string
      if let prefix = skipPrefix, s.hasPrefix(prefix) {
        s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        skipPrefix = nil
      }
      html += escapeHTML(s)
    }

    mutating func visitStrong(_ strong: Strong) {
      html += "<strong>"
      descendInto(strong)
      html += "</strong>"
    }

    mutating func visitEmphasis(_ emphasis: Emphasis) {
      html += "<em>"
      descendInto(emphasis)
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
      let source = image.source ?? ""
      // Parse alt text as "Description | Attribution"
      let altText = image.plainText
      let parts = altText.split(separator: "|", maxSplits: 1).map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      let description = parts.first ?? altText.trimmingCharacters(in: .whitespaces)
      let attribution = parts.count == 2 ? parts[1] : nil
      let safe = isSafeURL(source, allowMailto: false)
      let remote = safe && MarkdownRenderer.isRemoteURL(source)

      if remote {
        switch imagePolicy {
        case .sameOriginOnly:
          let label = description.isEmpty ? "External image" : description
          let linkHTML =
            "<a href=\"\(escapeAttribute(source))\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">\(escapeHTML(label))</a>"
          if description.isEmpty && attribution == nil {
            html += "<p>\(linkHTML)</p>\n"
          } else {
            html += "<figure class=\"article-image\">\(linkHTML)<figcaption>"
            if !description.isEmpty {
              html += escapeHTML(description)
            }
            if let attr = attribution {
              html += "<br><i>\(escapeHTML(attr))</i>"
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
        html += "<img src=\"\(escapeAttribute(source))\" "
        if !description.isEmpty {
          html += "alt=\"\(escapeAttribute(description))\" "
        }
        if remote {
          html += "referrerpolicy=\"no-referrer\" "
        }
        html += "/>"
      }

      // Build figcaption
      if !description.isEmpty || attribution != nil {
        html += "<figcaption>"
        if !description.isEmpty {
          html += escapeHTML(description)
        }
        if let attr = attribution {
          html += "<br><i>\(escapeHTML(attr))</i>"
        }
        html += "</figcaption>"
      }
      html += "</figure>\n"
    }

    mutating func visitImage(_ image: Image) {
      let source = image.source ?? ""
      guard isSafeURL(source, allowMailto: false) else { return }
      let altText = image.plainText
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
              "<a href=\"\(escapeAttribute(source))\" rel=\"noopener noreferrer\" referrerpolicy=\"no-referrer\" class=\"markdown-external-image\">\(escapeHTML(label))</a>"
          }
          return
        case .allowRemoteNoReferrer:
          html +=
            "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(altText))\" referrerpolicy=\"no-referrer\" />"
          return
        }
      }
      html += "<img src=\"\(escapeAttribute(source))\" alt=\"\(escapeAttribute(altText))\" />"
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
        html += "</pre>"
      } else if let codeBlock = self.codeBlock {
        html += codeBlock(language, escapeHTML(code))
      } else {
        html += "<pre><code class=\"language-\(escapeAttribute(language))\">"
        html += escapeHTML(code)
        html += "</code></pre>"
      }
    }

    mutating func visitInlineCode(_ inlineCode: InlineCode) {
      html += "<code>"
      html += escapeHTML(inlineCode.code)
      html += "</code>"
    }

    mutating func visitUnorderedList(_ unorderedList: UnorderedList) {
      html += "<ul>\n"
      descendInto(unorderedList)
      html += "</ul>\n"
    }

    mutating func visitOrderedList(_ orderedList: OrderedList) {
      if orderedList.startIndex != 1 {
        html += "<ol start=\"\(orderedList.startIndex)\">\n"
      } else {
        html += "<ol>\n"
      }
      descendInto(orderedList)
      html += "</ol>\n"
    }

    mutating func visitListItem(_ listItem: ListItem) {
      html += "<li>"
      descendInto(listItem)
      html += "</li>\n"
    }

    mutating func visitBlockQuote(_ blockQuote: BlockQuote) {
      var alertClass: String?
      var icon: String?
      var markerToRemove: String?

      // Peek into first paragraph and text node to detect GFM markers
      if let firstParagraph = blockQuote.child(at: 0) as? Paragraph,
        let firstText = firstParagraph.child(at: 0) as? Text
      {
        let text = firstText.string
        let types: [(marker: String, className: String, icon: String)] = [
          ("[!TIP]", "markdown-alert-tip", "💡"),
          ("[!NOTE]", "markdown-alert-note", "ℹ️"),
          ("[!IMPORTANT]", "markdown-alert-important", "📢"),
          ("[!WARNING]", "markdown-alert-warning", "⚠️"),
          ("[!CAUTION]", "markdown-alert-caution", "🛑"),
        ]
        for t in types {
          if text.hasPrefix(t.marker) {
            alertClass = t.className
            icon = t.icon
            markerToRemove = t.marker
            break
          }
        }
      }

      if let alertClass = alertClass, let icon = icon, let marker = markerToRemove {
        html += "<blockquote class=\"markdown-alert \(alertClass)\">\n"
        html += "<span class=\"markdown-alert-icon\">\(icon)</span>\n"
        skipPrefix = marker
      } else {
        html += "<blockquote>\n"
      }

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
      html += "<hr>"
    }

    mutating func visitStrikethrough(_ strikethrough: Strikethrough) {
      html += "<del>"
      descendInto(strikethrough)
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

      html += "<\(tagName)\(style)>"
      descendInto(tableCell)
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
      string
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
    }

    private func escapeAttribute(_ string: String) -> String {
      string
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "'", with: "&#39;")
    }
  }
#endif
