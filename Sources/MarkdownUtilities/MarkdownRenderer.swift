import EmbeddedSwiftUtilities
#if SERVER
  import Foundation
  import Markdown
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
      let normalized = markdown
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
      let document = Document(parsing: normalized)
      var visitor = HTMLVisitor()
      visitor.codeBlock = codeBlock
      visitor.visit(document)
      return visitor.html.trimmingCharacters(in: .whitespacesAndNewlines)
    #else
      #error("MarkdownRenderer requires either CLIENT or SERVER to be defined")
    #endif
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
      mutating func visitInlineHTML(_ html: InlineHTML) { text += html.rawHTML }
      mutating func visitHTMLBlock(_ html: HTMLBlock) {
        if !text.isEmpty { text += " " }
        text += html.rawHTML
        text += " "
      }
      mutating func visitImage(_ image: Image) { text += image.plainText }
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

  private static func extractHeadingID(_ text: String) -> (text: String, id: String?) {
    let bytes = Array(text.utf8)
    var end = bytes.count
    while end > 0 && (bytes[end - 1] == 32 || bytes[end - 1] == 9) { end -= 1 }
    guard end >= 4, bytes[end - 1] == 125 /* '}' */ else { return (text, nil) }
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
        var k = i + run
        var matched = false
        while k < end {
          if bytes[k] == 96 {
            var closeRun = 1
            while k + closeRun < end, bytes[k + closeRun] == 96 { closeRun += 1 }
            if closeRun == run {
              i = k + closeRun
              lastSafeOffset = i
              matched = true
              break
            }
            k += closeRun
          } else {
            k += 1
          }
        }
        if !matched { i += run }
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
          var closing: Int? = nil
          if !isBacktickLengthUnmatched(run) {
            var j = i + run
            while j < end {
              if bytes[j] == 96 {
                var closeRun = 1
                while j + closeRun < end, bytes[j + closeRun] == 96 { closeRun += 1 }
                if closeRun == run {
                  closing = j
                  break
                }
                j += closeRun
              } else {
                j += 1
              }
            }
          }
          if let closing {
            i = closing + run
          } else {
            markBacktickLengthUnmatched(run)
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
      var emphasisScanBudget = max(256, bytes.count * 4)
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
          emphasisScanBudget -= 1
          if emphasisScanBudget <= 0 { return nil }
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
            var closeRunEnd = j + 1
            while closeRunEnd < bytes.count, bytes[closeRunEnd] == byte { closeRunEnd += 1 }
            let closeRunLen = closeRunEnd - j
            if closeRunLen >= length && flanking(j, closeRunLen).closes {
              return j
            }
            j = closeRunEnd
            continue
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
            var endURL = endLabel + 2
            var depthParen = 1
            var sawCloseParen = false
            while endURL < bytes.count {
              parenScanBudget -= 1
              if parenScanBudget <= 0 { break }
              if bytes[endURL] == 92, endURL + 1 < bytes.count, isASCIIPunctuation(bytes[endURL + 1]) {
                endURL += 2
                continue
              }
              if bytes[endURL] == 40 { depthParen += 1 }
              if bytes[endURL] == 41 {
                sawCloseParen = true
                depthParen -= 1
                if depthParen == 0 { break }
              }
              endURL += 1
            }
            if depthParen == 0 {
              let decodedDestination = unescapeMarkdownDestination(bytes[(endLabel + 2)..<endURL])
              if isSafeDestination(decodedDestination, allowMailto: true) {
                appendRaw("<a href=\"")
                appendRaw(escapeClientAttr(decodedDestination))
                appendRaw("\">")
                appendRaw(renderInlines(slice(i + 1, endLabel), depth: depth + 1))
                appendRaw("</a>")
              } else {
                appendRaw(renderInlines(slice(i + 1, endLabel), depth: depth + 1))
              }
              i = endURL + 1; continue
            } else if !sawCloseParen || parenScanBudget <= 0 {
              noCloseParen = true
            }
          }
        }
        if byte == 42 || byte == 95 {
          var runEnd = i + 1
          while runEnd < bytes.count, bytes[runEnd] == byte { runEnd += 1 }
          let runLen = runEnd - i
          let isStar = byte == 42
          let runFlank = flanking(i, runLen)
          if !runFlank.opens || emphasisScanBudget <= 0 {
            appendEscapedSlice(i, runEnd)
            i = runEnd
            continue
          }
          if runLen >= 3 {
            let skip3 = isStar ? noCloseStar3 : noCloseUnder3
            if !skip3 {
              if let closing = findEmphasisClose(from: runEnd, byte: byte, length: 3) {
                if runLen > 3 { appendEscapedSlice(i, runEnd - 3) }
                appendRaw("<strong><em>")
                appendRaw(renderInlines(slice(runEnd, closing), depth: depth + 1))
                appendRaw("</em></strong>")
                i = closing + 3
                continue
              }
              if isStar { noCloseStar3 = true } else { noCloseUnder3 = true }
            }
            // No matching 3-delimiter close: handle `***bold** italic*` vs `***italic* bold**`.
            let noClose1From = isStar ? noCloseStar1From : noCloseUnder1From
            let skip2 = isStar ? noCloseStar2 : noCloseUnder2
            if !skip2 {
              if let close2 = findEmphasisClose(from: runEnd, byte: byte, length: 2) {
                if close2 + 2 < noClose1From {
                  if let close1 = findEmphasisClose(from: close2 + 2, byte: byte, length: 1) {
                    if runLen > 3 { appendEscapedSlice(i, runEnd - 3) }
                    appendRaw("<em>")
                    appendRaw(renderInlines(slice(runEnd - 2, close1), depth: depth + 1))
                    appendRaw("</em>")
                    i = close1 + 1
                    continue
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
          if runLen >= 2 {
            let skip2 = isStar ? noCloseStar2 : noCloseUnder2
            if !skip2 {
              if let closing = findEmphasisClose(from: runEnd, byte: byte, length: 2) {
                let noClose1From = isStar ? noCloseStar1From : noCloseUnder1From
                let hasInnerSingle: Bool
                if runLen >= 3 && runEnd < noClose1From,
                  let inner1 = findEmphasisClose(from: runEnd, byte: byte, length: 1),
                  inner1 < closing
                {
                  hasInnerSingle = true
                } else {
                  hasInnerSingle = false
                }
                if hasInnerSingle {
                  if runLen > 3 { appendEscapedSlice(i, runEnd - 3) }
                  appendRaw("<strong>")
                  appendRaw(renderInlines(slice(runEnd - 1, closing), depth: depth + 1))
                  appendRaw("</strong>")
                } else {
                  if runLen > 2 { appendEscapedSlice(i, runEnd - 2) }
                  appendRaw("<strong>")
                  appendRaw(renderInlines(slice(runEnd, closing), depth: depth + 1))
                  appendRaw("</strong>")
                }
                i = closing + 2
                continue
              }
              if isStar { noCloseStar2 = true } else { noCloseUnder2 = true }
            }
          }
          let noClose1From = isStar ? noCloseStar1From : noCloseUnder1From
          if runEnd < noClose1From {
            if let closing = findEmphasisClose(from: runEnd, byte: byte, length: 1) {
              if runLen > 1 { appendEscapedSlice(i, runEnd - 1) }
              appendRaw("<em>")
              appendRaw(renderInlines(slice(runEnd, closing), depth: depth + 1))
              appendRaw("</em>")
              i = closing + 1
              continue
            }
            if isStar {
              if runEnd < noCloseStar1From { noCloseStar1From = runEnd }
            } else {
              if runEnd < noCloseUnder1From { noCloseUnder1From = runEnd }
            }
          }
          appendEscapedSlice(i, runEnd)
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

#if SERVER
  /// Visitor that converts Markdown AST to HTMLContent
  private struct HTMLVisitor: MarkupWalker {
    var html = ""
    var codeBlock: ((String, String) -> String)?
    private var skipPrefix: String?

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
      let destination = link.destination ?? ""
      let safe = isSafeURL(destination, allowMailto: true)
      if safe { html += "<a href=\"\(escapeAttribute(destination))\">" }
      descendInto(link)
      if safe { html += "</a>" }
    }

    private mutating func renderFigure(_ image: Image) {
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

    mutating func visitImage(_ image: Image) {
      let source = image.source ?? ""
      guard isSafeURL(source, allowMailto: false) else { return }
      let altText = image.plainText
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
