#if SERVER
  import Foundation
  import Markdown
#endif
#if CLIENT
  import EmbeddedSwiftUtilities
#endif

public struct MarkdownRenderer {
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
  public static func render(_ markdown: String, codeBlock: ((String, String) -> String)? = nil) -> String {
    #if CLIENT
      return renderClient(markdown)
    #elseif SERVER
      let processedMarkdown = preserveHardLineBreaks(markdown)
      let document = Document(parsing: processedMarkdown)
      var visitor = HTMLVisitor()
      visitor.codeBlock = codeBlock
      visitor.visit(document)
      return visitor.html.trimmingCharacters(in: .whitespacesAndNewlines)
    #else
      return markdown
    #endif
  }

  #if SERVER
    /// Markdown as the text it reads (user, 2026-10-11): what its syntax
    /// says, not the syntax—emphasis, list and heading marks gone, a link
    /// its text, code its code, an image its description—its white space
    /// collapsed to single spaces on one line.
    public static func plainText(_ markdown: String) -> String {
      var reader = PlainTextReader()
      reader.visit(Document(parsing: markdown))
      return reader.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The text a document's syntax holds, in order, a space between blocks.
    private struct PlainTextReader: MarkupWalker {
      var text = ""

      mutating func defaultVisit(_ markup: any Markup) {
        if markup is BlockMarkup, !text.isEmpty { text += " " }
        descendInto(markup)
      }
      mutating func visitText(_ text: Text) { self.text += text.string }
      mutating func visitInlineCode(_ code: InlineCode) { text += code.code }
      mutating func visitCodeBlock(_ code: CodeBlock) { text += " " + code.code + " " }
      mutating func visitSoftBreak(_ softBreak: SoftBreak) { text += " " }
      mutating func visitLineBreak(_ lineBreak: LineBreak) { text += " " }
      mutating func visitInlineHTML(_ html: InlineHTML) {}
      mutating func visitHTMLBlock(_ html: HTMLBlock) {}
      mutating func visitImage(_ image: Image) { text += image.plainText }
    }

    /// Proof/Sight transcripts are plain line-oriented text. CommonMark soft breaks
    /// can collapse to spaces in some paths—force hard breaks outside fences.
    private static func preserveHardLineBreaks(_ markdown: String) -> String {
      let normalized = markdown
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      var out = ""
      var fenceChar: Character?
      var fenceLength = 0
      for line in normalized.components(separatedBy: "\n") {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if let openChar = fenceChar {
          let run = trimmed.prefix { $0 == openChar }.count
          if run >= fenceLength && trimmed.dropFirst(run).allSatisfy(\.isWhitespace) {
            fenceChar = nil
            fenceLength = 0
          }
          out += line + "\n"
          continue
        }
        if let first = trimmed.first, first == "`" || first == "~" {
          let run = trimmed.prefix { $0 == first }.count
          if run >= 3 && (first == "~" || !trimmed.dropFirst(run).contains("`")) {
            fenceChar = first
            fenceLength = run
            out += line + "\n"
            continue
          }
        }
        if trimmed.isEmpty {
          out += line + "\n"
        } else if isMarkdownListItem(trimmed) {
          // Hard-breaks glue the next line into the same paragraph and
          // prevent `1.` / `-` lists from interrupting.
          out += line + "\n"
        } else {
          out += line + "  \n"
        }
      }
      return out
    }

    /// `1. item` / `- item` / `* item` / `+ item`
    private static func isMarkdownListItem(_ trimmed: String) -> Bool {
      if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
        return true
      }
      var digits = 0
      var i = trimmed.startIndex
      while i < trimmed.endIndex, trimmed[i].isNumber {
        digits += 1
        if digits > 9 { return false }
        i = trimmed.index(after: i)
      }
      guard digits > 0, i < trimmed.endIndex, trimmed[i] == "." else { return false }
      let afterDot = trimmed.index(after: i)
      return afterDot < trimmed.endIndex && trimmed[afterDot] == " "
    }
  #endif
}

#if CLIENT
  extension MarkdownRenderer {
    private static let maxClientDepth = 16

    /// Lightweight CommonMark subset for Embedded / WASM (no swift-markdown).
    /// Streaming-safe: an unclosed `` ``` `` or `~~~` fence is rendered as an open code block.
    private static func renderClient(_ markdown: String, depth: Int = 0) -> String {
      let normalized = stringReplace(stringReplace(markdown, "\r\n", "\n"), "\r", "\n")
      let lines = stringSplit(normalized, separator: "\n")
      var chunks: [String] = []
      var i = 0
      var inFence = false
      var fenceByte: UInt8 = 0
      var fenceLength = 0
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
        fenceLang = ""
        fenceBody = []
      }

      var paragraph: [String] = []

      while i < lines.count {
        let line = lines[i]
        let trimmed = stringTrim(line)

        if inFence {
          if isClosingFence(trimmed, byte: fenceByte, minLength: fenceLength) {
            flushFence()
          } else {
            fenceBody.append(line)
          }
          i += 1
          continue
        }

        if let open = parseOpeningFence(trimmed) {
          flushParagraph(&paragraph)
          inFence = true
          fenceByte = open.byte
          fenceLength = open.length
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
          chunks.append(">")
          chunks.append(renderInlines(heading.text, depth: 0))
          chunks.append("</h")
          chunks.append(lvlStr)
          chunks.append(">\n")
          i += 1
          continue
        }

        if depth < maxClientDepth, stringStartsWith(trimmed, ">") {
          flushParagraph(&paragraph)
          var quotedLines: [String] = []
          while i < lines.count {
            let qTrimmed = stringTrim(lines[i])
            if stringStartsWith(qTrimmed, "> ") {
              quotedLines.append(stringSubstring(qTrimmed, from: 2))
              i += 1
            } else if stringEquals(qTrimmed, ">") {
              quotedLines.append("")
              i += 1
            } else if stringStartsWith(qTrimmed, ">") {
              quotedLines.append(stringSubstring(qTrimmed, from: 1))
              i += 1
            } else {
              break
            }
          }
          let inner = renderClient(stringJoin(quotedLines, separator: "\n"), depth: depth + 1)
          chunks.append("<blockquote>\n")
          chunks.append(inner)
          chunks.append("\n</blockquote>\n")
          continue
        }

        if let table = parseClientTable(lines: lines, start: i) {
          flushParagraph(&paragraph)
          chunks.append(table.html)
          i = table.nextIndex
          continue
        }

        if stringStartsWith(trimmed, "- ") || stringStartsWith(trimmed, "* ") {
          flushParagraph(&paragraph)
          chunks.append("<ul>\n")
          while i < lines.count {
            let itemLine = stringTrim(lines[i])
            if stringStartsWith(itemLine, "- ") || stringStartsWith(itemLine, "* ") {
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

        if let itemText = orderedListItemText(trimmed) {
          flushParagraph(&paragraph)
          chunks.append("<ol>\n")
          var text = itemText
          while true {
            chunks.append("<li>")
            chunks.append(renderInlines(text, depth: 0))
            chunks.append("</li>\n")
            i += 1
            guard i < lines.count else { break }
            let next = stringTrim(lines[i])
            guard let more = orderedListItemText(next) else { break }
            text = more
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

    private static func parseOpeningFence(_ line: String) -> (byte: UInt8, length: Int, language: String)? {
      let utf8 = Array(line.utf8)
      guard !utf8.isEmpty, utf8[0] == 96 || utf8[0] == 126 else { return nil }
      let marker = utf8[0]
      var run = 0
      while run < utf8.count, utf8[run] == marker { run += 1 }
      guard run >= 3 else { return nil }
      if marker == 96 {
        for j in run..<utf8.count where utf8[j] == 96 { return nil }
      }
      let lang = stringTrim(String(decoding: utf8[run..<utf8.count], as: UTF8.self))
      return (marker, run, lang)
    }

    private static func isClosingFence(_ line: String, byte: UInt8, minLength: Int) -> Bool {
      let utf8 = Array(line.utf8)
      var run = 0
      while run < utf8.count, utf8[run] == byte { run += 1 }
      guard run >= minLength else { return false }
      for j in run..<utf8.count {
        if utf8[j] != 32 && utf8[j] != 9 { return false }
      }
      return true
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
      var level = 0
      let utf8 = Array(line.utf8)
      while level < utf8.count, utf8[level] == 35 /* # */, level < 6 {
        level += 1
      }
      guard level > 0, level < utf8.count, utf8[level] == 32 else { return nil }
      let text = stringTrim(stringSubstring(line, from: level + 1))
      return (level, text)
    }

    /// `1. item` → `item`. Marker is 1–9 digits, then `. `.
    private static func orderedListItemText(_ line: String) -> String? {
      let utf8 = Array(line.utf8)
      var i = 0
      while i < utf8.count, utf8[i] >= 48, utf8[i] <= 57 {
        i += 1
        if i > 9 { return nil }
      }
      guard i > 0, i + 1 < utf8.count, utf8[i] == 46, utf8[i + 1] == 32 else { return nil }
      return stringSubstring(line, from: i + 2)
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
      var cells: [String] = []
      var cellStart = start
      var i = start
      var inCodeTickCount = 0
      while i < end {
        let b = bytes[i]
        if b == 92, i + 1 < end {
          i += 2
          continue
        }
        if b == 96 {
          var run = 1
          while i + run < end, bytes[i + run] == 96 { run += 1 }
          if inCodeTickCount == 0 {
            inCodeTickCount = run
          } else if inCodeTickCount == run {
            inCodeTickCount = 0
          }
          i += run
          continue
        }
        if b == 124, inCodeTickCount == 0 {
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

    private static func parseClientTableAlignments(_ line: String) -> [String]? {
      guard let rawCells = splitClientTableRow(line), !rawCells.isEmpty else { return nil }
      var alignments: [String] = []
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
          alignments.append("center")
        } else if rightColon {
          alignments.append("right")
        } else if leftColon {
          alignments.append("left")
        } else {
          alignments.append("")
        }
      }
      return alignments
    }

    private static func clientTableCellAttr(_ alignment: String) -> String {
      if stringEquals(alignment, "left") { return " style=\"text-align: left;\"" }
      if stringEquals(alignment, "center") { return " style=\"text-align: center;\"" }
      if stringEquals(alignment, "right") { return " style=\"text-align: right;\"" }
      return ""
    }

    private static func parseClientTable(lines: [String], start: Int) -> (html: String, nextIndex: Int)? {
      guard start + 1 < lines.count else { return nil }
      let headerLine = lines[start]
      let separatorLine = lines[start + 1]
      guard stringContains(headerLine, "|"), stringContains(separatorLine, "|") else { return nil }
      guard let headerCells = splitClientTableRow(headerLine),
        let alignments = parseClientTableAlignments(separatorLine),
        headerCells.count == alignments.count
      else { return nil }
      var parts: [String] = []
      parts.append("<div class=\"markdown-table-scroll\"><table><thead><tr>")
      var col = 0
      while col < headerCells.count {
        parts.append("<th")
        parts.append(clientTableCellAttr(alignments[col]))
        parts.append(">")
        parts.append(renderInlines(headerCells[col], depth: 0))
        parts.append("</th>")
        col += 1
      }
      parts.append("</tr></thead>")
      var i = start + 2
      var wroteBody = false
      while i < lines.count {
        let rowTrimmed = stringTrim(lines[i])
        if stringIsEmpty(rowTrimmed) || !stringContains(rowTrimmed, "|") { break }
        if parseOpeningFence(rowTrimmed) != nil || parseHeading(rowTrimmed) != nil { break }
        guard let rowCells = splitClientTableRow(rowTrimmed) else { break }
        if !wroteBody {
          parts.append("<tbody>")
          wroteBody = true
        }
        parts.append("<tr>")
        var c = 0
        while c < headerCells.count {
          let cellText = c < rowCells.count ? rowCells[c] : ""
          parts.append("<td")
          parts.append(clientTableCellAttr(alignments[c]))
          parts.append(">")
          parts.append(renderInlines(cellText, depth: 0))
          parts.append("</td>")
          c += 1
        }
        parts.append("</tr>")
        i += 1
      }
      if wroteBody { parts.append("</tbody>") }
      parts.append("</table></div>\n")
      return (stringJoin(parts, separator: ""), i)
    }

    private static func isSafeClientURL(_ destination: String) -> Bool {
      let bytes = Array(destination.utf8)
      if bytes.isEmpty { return false }
      for b in bytes where b <= 32 || b == 127 { return false }
      let lower = stringLowercased(destination)
      if stringStartsWith(lower, "//") || stringStartsWith(lower, "/\\") || stringStartsWith(lower, "\\\\") {
        return false
      }
      return stringStartsWith(lower, "https://") || stringStartsWith(lower, "http://")
        || stringStartsWith(lower, "mailto:") || stringStartsWith(lower, "#")
        || stringStartsWith(lower, "/")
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
      func isASCIIPunctuation(_ byte: UInt8) -> Bool {
        (byte >= 33 && byte <= 47) || (byte >= 58 && byte <= 64)
          || (byte >= 91 && byte <= 96) || (byte >= 123 && byte <= 126)
      }
      func isPunctuation(_ cp: UInt32?) -> Bool {
        guard let cp else { return false }
        if cp < 0x80 { return isASCIIPunctuation(UInt8(cp)) }
        return (cp >= 0x00A1 && cp <= 0x00BF)
          || (cp >= 0x2010 && cp <= 0x2027)
          || (cp >= 0x2030 && cp <= 0x205E)
          || (cp >= 0x3001 && cp <= 0x301F)
          || (cp >= 0xFF01 && cp <= 0xFF0F)
          || (cp >= 0xFF1A && cp <= 0xFF20)
          || (cp >= 0xFF3B && cp <= 0xFF40)
          || (cp >= 0xFF5B && cp <= 0xFF65)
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
      // Track unclosed scans so adversarial inputs never degrade to O(n^2).
      var unmatchedBackticksMask: UInt64 = 0
      var unmatchedLongBackticks: Set<Int> = []
      func isBacktickLengthUnmatched(_ length: Int) -> Bool {
        length <= 64
          ? ((unmatchedBackticksMask & (UInt64(1) << UInt64(length - 1))) != 0)
          : unmatchedLongBackticks.contains(length)
      }
      func markBacktickLengthUnmatched(_ length: Int) {
        if length <= 64 {
          unmatchedBackticksMask |= (UInt64(1) << UInt64(length - 1))
        } else {
          unmatchedLongBackticks.insert(length)
        }
      }
      func findEmphasisClose(from start: Int, byte: UInt8, length: Int) -> Int? {
        var j = start
        while j + length <= bytes.count {
          if bytes[j] == 92 { j += 2; continue }
          if bytes[j] == 96 {
            // Skip complete multi-backtick code span so delimiters inside it stay literal.
            var run = 1
            while j + run < bytes.count, bytes[j + run] == 96 { run += 1 }
            if isBacktickLengthUnmatched(run) {
              j += run
              continue
            }
            var k = j + run
            var matched = false
            while k < bytes.count {
              if bytes[k] == 96 {
                var closeRun = 1
                while k + closeRun < bytes.count, bytes[k + closeRun] == 96 { closeRun += 1 }
                if closeRun == run { j = k + closeRun; matched = true; break }
                k += closeRun
              } else { k += 1 }
            }
            if !matched {
              markBacktickLengthUnmatched(run)
              j += run
            }
            continue
          }
          if bytes[j] == byte {
            var ok = true
            var offset = 1
            while offset < length {
              if bytes[j + offset] != byte { ok = false; break }
              offset += 1
            }
            if ok && flanking(j, length).closes { return j }
          }
          j += 1
        }
        return nil
      }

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

      // Track remaining unclosed scans so adversarial inputs never degrade to O(n^2).
      var noCloseBracket = false
      var noCloseParen = false
      var parenScanBudget = bytes.count * 2
      var nextCloseBracket = -1
      var noCloseStar1From = bytes.count
      var noCloseStar2 = false
      var noCloseStar3 = false
      var noCloseUnder1From = bytes.count
      var noCloseUnder2 = false
      var noCloseUnder3 = false

      var i = 0
      while i < bytes.count {
        let byte = bytes[i]
        if byte == 92, i + 1 < bytes.count, isASCIIPunctuation(bytes[i + 1]) {
          appendEscapedSlice(i + 1, i + 2); i += 2; continue
        }
        if byte == 96 {
          var length = 1
          while i + length < bytes.count, bytes[i + length] == 96 { length += 1 }
          var closing: Int? = nil
          if !isBacktickLengthUnmatched(length) {
            var j = i + length
            while j < bytes.count {
              if bytes[j] == 96 {
                var run = 1
                while j + run < bytes.count, bytes[j + run] == 96 { run += 1 }
                if run == length { closing = j; break }
                j += run
              } else { j += 1 }
            }
          }
          if let closing {
            appendRaw("<code>")
            appendEscapedSlice(i + length, closing)
            appendRaw("</code>")
            i = closing + length; continue
          }
          markBacktickLengthUnmatched(length)
          // Unmatched backtick run: consume the whole run literally per CommonMark.
          appendEscapedSlice(i, i + length)
          i += length; continue
        }
        if byte == 91 && !noCloseBracket && !noCloseParen { // [label](destination), with balanced destination parentheses.
          var endLabel: Int
          if nextCloseBracket > i {
            endLabel = nextCloseBracket
          } else {
            endLabel = i + 1
            while endLabel < bytes.count {
              if bytes[endLabel] == 92 { endLabel += 2; continue }
              if bytes[endLabel] == 93 { break }
              endLabel += 1
            }
            nextCloseBracket = endLabel
          }
          if endLabel >= bytes.count {
            noCloseBracket = true
          } else if endLabel + 1 < bytes.count, bytes[endLabel + 1] == 40 {
            var endURL = endLabel + 2
            var depthParen = 1
            var sawCloseParen = false
            while endURL < bytes.count {
              parenScanBudget -= 1
              if parenScanBudget <= 0 { break }
              if bytes[endURL] == 92 { endURL += 2; continue }
              if bytes[endURL] == 40 { depthParen += 1 }
              if bytes[endURL] == 41 {
                sawCloseParen = true
                depthParen -= 1
                if depthParen == 0 { break }
              }
              endURL += 1
            }
            if depthParen == 0 {
              let destination = slice(endLabel + 2, endURL)
              if isSafeClientURL(destination) {
                appendRaw("<a href=\"")
                appendRaw(escapeClientAttr(destination))
                appendRaw("\">")
                appendRaw(renderInlines(slice(i + 1, endLabel), depth: depth + 1))
                appendRaw("</a>")
                i = endURL + 1; continue
              }
            } else if !sawCloseParen || parenScanBudget <= 0 {
              noCloseParen = true
            }
          }
        }
        if byte == 42 || byte == 95 {
          var runLen = 1
          while i + runLen < bytes.count, bytes[i + runLen] == byte { runLen += 1 }
          let isStar = byte == 42
          if runLen >= 3 {
            let skip3 = isStar ? noCloseStar3 : noCloseUnder3
            if !skip3 && flanking(i, 3).opens {
              if let closing = findEmphasisClose(from: i + 3, byte: byte, length: 3) {
                appendRaw("<strong><em>")
                appendRaw(renderInlines(slice(i + 3, closing), depth: depth + 1))
                appendRaw("</em></strong>")
                i = closing + 3; continue
              }
              if isStar { noCloseStar3 = true } else { noCloseUnder3 = true }
            }
            // No matching 3-delimiter close: handle `***bold** italic*` vs `***italic* bold**`
            // by opening with the single delimiter if a matching single closer sits past a double closer.
            let noClose1From = isStar ? noCloseStar1From : noCloseUnder1From
            let skip2 = isStar ? noCloseStar2 : noCloseUnder2
            if !skip2 && flanking(i, 1).opens {
              if let close2 = findEmphasisClose(from: i + 3, byte: byte, length: 2) {
                if close2 + 2 < noClose1From {
                  if let close1 = findEmphasisClose(from: close2 + 2, byte: byte, length: 1) {
                    appendRaw("<em>")
                    appendRaw(renderInlines(slice(i + 1, close1), depth: depth + 1))
                    appendRaw("</em>")
                    i = close1 + 1; continue
                  }
                  if isStar {
                    if close2 + 2 < noCloseStar1From { noCloseStar1From = close2 + 2 }
                  } else {
                    if close2 + 2 < noCloseUnder1From { noCloseUnder1From = close2 + 2 }
                  }
                }
              }
            }
          }
          let length = runLen >= 2 ? 2 : 1
          let skip =
            length == 2
            ? (isStar ? noCloseStar2 : noCloseUnder2)
            : (i + length >= (isStar ? noCloseStar1From : noCloseUnder1From))
          if !skip && flanking(i, length).opens {
            if let closing = findEmphasisClose(from: i + length, byte: byte, length: length) {
              let tag = length == 2 ? "strong" : "em"
              appendRaw("<")
              appendRaw(tag)
              appendRaw(">")
              appendRaw(renderInlines(slice(i + length, closing), depth: depth + 1))
              appendRaw("</")
              appendRaw(tag)
              appendRaw(">")
              i = closing + length; continue
            }
            if length == 2 {
              if isStar { noCloseStar2 = true } else { noCloseUnder2 = true }
            } else {
              if isStar {
                if i + length < noCloseStar1From { noCloseStar1From = i + length }
              } else {
                if i + length < noCloseUnder1From { noCloseUnder1From = i + length }
              }
            }
          }
          appendEscapedSlice(i, i + length); i += length; continue
        }
        // Copy plain text runs in bulk without per-character String allocations.
        let runStart = i
        i += 1
        while i < bytes.count {
          let b = bytes[i]
          if b == 92 || b == 96 || b == 91 || b == 42 || b == 95 { break }
          i += 1
        }
        appendEscapedSlice(runStart, i)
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
#endif

#if SERVER
  /// Visitor that converts Markdown AST to HTMLContent
  private struct HTMLVisitor: MarkupWalker {
    var html = ""
    var codeBlock: ((String, String) -> String)?
    private var skipPrefix: String?

    private static let headingAnchorRegex = try! NSRegularExpression(pattern: #"\s*\{#([^}]+)\}\s*$"#)

    mutating func visitHeading(_ heading: Heading) {
      let level = min(heading.level + 1, 6)
      let text = heading.plainText

      // An id only where the text names one: `{#custom-id}`
      if let match = Self.headingAnchorRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
        let idRange = Range(match.range(at: 1), in: text),
        let fullRange = Range(match.range, in: text)
      {
        html += "<h\(level) id=\"\(escapeAttribute(String(text[idRange])))\">"
        html += escapeHTML(String(text[text.startIndex..<fullRange.lowerBound]))
      } else {
        html += "<h\(level)>"
        descendInto(heading)
      }
      html += "</h\(level)>\n"
    }

    mutating func visitParagraph(_ paragraph: Paragraph) {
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
      guard !destination.isEmpty, !destination.utf8.contains(where: { $0 <= 32 || $0 == 127 }) else {
        return false
      }
      let lower = destination.lowercased()
      if lower.hasPrefix("//") || lower.hasPrefix("/\\") || lower.hasPrefix("\\") { return false }
      if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("#") || lower.hasPrefix("/") {
        return true
      }
      if allowMailto && lower.hasPrefix("mailto:") { return true }
      return !destination.contains(":")
    }

    mutating func visitLink(_ link: Link) {
      let destination = link.destination ?? ""
      let safe = isSafeURL(destination, allowMailto: true)
      if safe { html += "<a href=\"\(escapeAttribute(destination))\">" }
      descendInto(link)
      if safe { html += "</a>" }
    }

    mutating func visitImage(_ image: Image) {
      let source = image.source ?? ""
      // Parse alt text as "Description | Attribution"
      let altText = image.plainText
      let parts = altText.split(separator: "|", maxSplits: 1).map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      let description = parts.first ?? altText
      let attribution = parts.count == 2 ? parts[1] : nil

      html += "<figure class=\"article-image\">"
      if isSafeURL(source, allowMailto: false) {
        html += "<img src=\"\(escapeAttribute(source))\" "
        if !description.isEmpty {
          html += "alt=\"\(escapeAttribute(description))\" "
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

    mutating func visitCodeBlock(_ codeBlock: CodeBlock) {
      let language = codeBlock.language ?? "plaintext"
      let code = codeBlock.code.trimmingCharacters(in: .whitespacesAndNewlines)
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
      html += "<ol>\n"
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
      html += "<thead>"
      descendInto(tableHead)
      html += "</thead>"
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
