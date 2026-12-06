import Foundation

/// Markdown to email-safe HTML and live editor styling for outgoing drafts.
///
/// The same parser drives both the `text/html` MIME part that recipients see
/// and the live pre-rendering inside `SmartEditor`, so what you see while
/// typing matches what goes out.
enum ComposeMarkdown {

    // MARK: - Live editor spans

    enum SpanKind: Equatable {
        /// Delimiters like `**`, `*`, `` ` ``, `#`, `~~`, `[`, `](url)` — dimmed in the editor.
        case syntax
        case bold
        case italic
        case strikethrough
        case inlineCode
        case codeBlock
        case heading(Int)
        case link
        case blockquote
        case listMarker
        case horizontalRule
    }

    struct StyledSpan: Equatable {
        /// UTF-16 range inside the original Markdown string.
        let range: NSRange
        let kind: SpanKind
    }

    // MARK: - Public API

    /// Converts authored Markdown into an email-safe HTML fragment with inline
    /// styles (Gmail and Outlook strip or rewrite `<style>` blocks).
    static func html(_ markdown: String) -> String {
        let normalized = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = parseBlocks(in: normalized, baseOffset: 0)
        guard !blocks.isEmpty else {
            return "<div style=\"\(Self.rootStyle)\"></div>"
        }
        var rendered: [String] = []
        for (idx, block) in blocks.enumerated() {
            let isLast = idx == blocks.count - 1
            rendered.append(renderHTML(block, isLast: isLast))
        }
        return "<div style=\"\(Self.rootStyle)\">\n" + rendered.joined(separator: "\n") + "\n</div>"
    }

    /// Computes UTF-16 styling spans for live inline pre-rendering in `NSTextView`.
    static func spans(in text: String) -> [StyledSpan] {
        guard !text.isEmpty else { return [] }
        let blocks = parseBlocks(in: text, baseOffset: 0)
        var out: [StyledSpan] = []
        for block in blocks {
            collectSpans(block, into: &out)
        }
        return out
    }

    /// True when `text` contains Markdown constructs that benefit from HTML
    /// rendering (emphasis, headings, lists, links, code, quotes, tables, rules).
    static func hasFormatting(_ text: String) -> Bool {
        !spans(in: text).isEmpty
    }

    // MARK: - AST

    private indirect enum Block {
        case paragraph(lines: [Slice])
        case heading(level: Int, marker: NSRange, content: Slice)
        case codeBlock(openFence: NSRange, closeFence: NSRange?, content: String, fullRange: NSRange)
        case horizontalRule(range: NSRange)
        case blockquote(markers: [NSRange], fullRange: NSRange, inner: [Block])
        case list(ordered: Bool, items: [ListItem])
        case table(headers: [Slice], alignments: [Alignment], rows: [[Slice]], delimiterRange: NSRange)
    }

    private struct ListItem {
        let indent: Int
        let markerRange: NSRange
        let content: Slice
        var children: [Block] = []
    }

    private enum Alignment {
        case left, center, right
        var css: String {
            switch self {
            case .left: "left"
            case .center: "center"
            case .right: "right"
            }
        }
    }

    /// A substring together with its exact UTF-16 offset in the root document.
    private struct Slice {
        let text: String
        let utf16Offset: Int
        var utf16Length: Int { (text as NSString).length }
        var range: NSRange { NSRange(location: utf16Offset, length: utf16Length) }
    }

    private struct Line {
        let text: String
        let utf16Offset: Int
        /// Length of the line excluding its trailing line ending.
        let utf16Length: Int
        var range: NSRange { NSRange(location: utf16Offset, length: utf16Length) }
    }

    private indirect enum Inline {
        case text(String)
        case escaped(character: String, slashRange: NSRange)
        case code(content: String, open: NSRange, close: NSRange, inner: NSRange)
        case bold(children: [Inline], open: NSRange, close: NSRange, inner: NSRange)
        case italic(children: [Inline], open: NSRange, close: NSRange, inner: NSRange)
        case boldItalic(children: [Inline], open: NSRange, close: NSRange, inner: NSRange)
        case strikethrough(children: [Inline], open: NSRange, close: NSRange, inner: NSRange)
        case link(label: [Inline], url: String, openBracket: NSRange, tailSyntax: NSRange, labelRange: NSRange)
        case autoLink(url: String, display: String, openAngle: NSRange?, closeAngle: NSRange?, linkRange: NSRange)
    }

    // MARK: - Block parser

    private static func splitLines(_ text: String, baseOffset: Int) -> [Line] {
        var lines: [Line] = []
        let ns = text as NSString
        var loc = 0
        let total = ns.length
        while loc <= total {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            if loc == total {
                if lines.isEmpty { break }
                break
            }
            ns.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: loc, length: 0))
            let contentRange = NSRange(location: lineStart, length: contentsEnd - lineStart)
            let lineText = ns.substring(with: contentRange)
            lines.append(Line(text: lineText, utf16Offset: baseOffset + lineStart, utf16Length: contentRange.length))
            loc = lineEnd
        }
        return lines
    }

    private static func parseBlocks(in text: String, baseOffset: Int) -> [Block] {
        let lines = splitLines(text, baseOffset: baseOffset)
        return parseBlocks(lines: lines)
    }

    private static func parseBlocks(lines: [Line]) -> [Block] {
        var blocks: [Block] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            if line.text.trimmingCharacters(in: .whitespaces).isEmpty {
                i += 1
                continue
            }

            // 1. Fenced code block (``` or ~~~)
            if let fence = parseFenceOpen(line) {
                let startOffset = line.utf16Offset
                var codeLines: [String] = []
                var closeRange: NSRange?
                var endOffset = line.utf16Offset + line.utf16Length
                i += 1
                while i < lines.count {
                    let cur = lines[i]
                    if isFenceClose(cur.text, char: fence.char, minCount: fence.count) {
                        closeRange = cur.range
                        endOffset = cur.utf16Offset + cur.utf16Length
                        i += 1
                        break
                    }
                    codeLines.append(cur.text)
                    endOffset = cur.utf16Offset + cur.utf16Length
                    i += 1
                }
                blocks.append(.codeBlock(
                    openFence: line.range,
                    closeFence: closeRange,
                    content: codeLines.joined(separator: "\n"),
                    fullRange: NSRange(location: startOffset, length: max(0, endOffset - startOffset))
                ))
                continue
            }

            // 2. ATX Heading (# .. ######)
            if let heading = parseHeading(line) {
                blocks.append(heading)
                i += 1
                continue
            }

            // 3. Horizontal rule (---, ***, ___)
            if isHorizontalRule(line.text) {
                blocks.append(.horizontalRule(range: line.range))
                i += 1
                continue
            }

            // 4. Blockquote (> ...)
            if isBlockquoteLine(line.text) {
                var quoteLines: [Line] = []
                var markers: [NSRange] = []
                let startOffset = line.utf16Offset
                var endOffset = line.utf16Offset + line.utf16Length
                while i < lines.count, let stripped = stripBlockquotePrefix(lines[i]) {
                    markers.append(stripped.marker)
                    quoteLines.append(stripped.inner)
                    endOffset = lines[i].utf16Offset + lines[i].utf16Length
                    i += 1
                }
                let innerBlocks = parseBlocks(lines: quoteLines)
                blocks.append(.blockquote(
                    markers: markers,
                    fullRange: NSRange(location: startOffset, length: max(0, endOffset - startOffset)),
                    inner: innerBlocks
                ))
                continue
            }

            // 5. GFM Pipe Table
            if i + 1 < lines.count,
               let alignments = parseTableDelimiter(lines[i + 1].text),
               let headers = parseTableRow(lines[i]),
               headers.count == alignments.count {
                let delimiterRange = lines[i + 1].range
                var rows: [[Slice]] = []
                i += 2
                while i < lines.count {
                    let cur = lines[i]
                    if cur.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    if isBlockStarter(cur, next: i + 1 < lines.count ? lines[i + 1] : nil) { break }
                    guard cur.text.contains("|"), let cells = parseTableRow(cur) else { break }
                    rows.append(cells)
                    i += 1
                }
                blocks.append(.table(headers: headers, alignments: alignments, rows: rows, delimiterRange: delimiterRange))
                continue
            }

            // 6. Unordered / ordered list
            if let firstItem = parseListItem(line) {
                let ordered = firstItem.ordered
                let baseIndent = firstItem.indent
                var rawItems: [(ordered: Bool, item: ListItem)] = [(ordered, firstItem.item)]
                i += 1
                while i < lines.count {
                    let cur = lines[i]
                    if cur.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                    guard let nextItem = parseListItem(cur) else { break }
                    // Start a new list block if top-level switches between ordered and unordered.
                    if nextItem.indent <= baseIndent && nextItem.ordered != ordered { break }
                    rawItems.append((nextItem.ordered, nextItem.item))
                    i += 1
                }
                blocks.append(buildList(from: rawItems))
                continue
            }

            // 7. Paragraph (consecutive plain lines)
            var paraLines: [Slice] = []
            while i < lines.count {
                let cur = lines[i]
                if cur.text.trimmingCharacters(in: .whitespaces).isEmpty { break }
                if !paraLines.isEmpty, isBlockStarter(cur, next: i + 1 < lines.count ? lines[i + 1] : nil) { break }
                paraLines.append(Slice(text: cur.text, utf16Offset: cur.utf16Offset))
                i += 1
            }
            if !paraLines.isEmpty {
                blocks.append(.paragraph(lines: paraLines))
            }
        }

        return blocks
    }

    private static func isBlockStarter(_ line: Line, next: Line?) -> Bool {
        if parseFenceOpen(line) != nil { return true }
        if parseHeading(line) != nil { return true }
        if isHorizontalRule(line.text) { return true }
        if isBlockquoteLine(line.text) { return true }
        if parseListItem(line) != nil { return true }
        if let next,
           let alignments = parseTableDelimiter(next.text),
           let headers = parseTableRow(line),
           headers.count == alignments.count {
            return true
        }
        return false
    }

    // MARK: Block detectors

    private static func parseFenceOpen(_ line: Line) -> (char: Character, count: Int)? {
        let trimmed = line.text.drop(while: { $0 == " " })
        guard line.text.count - trimmed.count <= 3, let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let rest = trimmed.dropFirst(count)
        // Info string for backtick fences cannot contain backticks (otherwise it's inline code).
        if first == "`" && rest.contains("`") { return nil }
        return (first, count)
    }

    private static func isFenceClose(_ text: String, char: Character, minCount: Int) -> Bool {
        let trimmed = text.drop(while: { $0 == " " })
        guard text.count - trimmed.count <= 3 else { return false }
        let count = trimmed.prefix(while: { $0 == char }).count
        guard count >= minCount else { return false }
        return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func parseHeading(_ line: Line) -> Block? {
        let text = line.text
        var idx = text.startIndex
        var leadingSpaces = 0
        while idx < text.endIndex && text[idx] == " " && leadingSpaces < 3 {
            idx = text.index(after: idx)
            leadingSpaces += 1
        }
        var level = 0
        while idx < text.endIndex && text[idx] == "#" && level < 6 {
            idx = text.index(after: idx)
            level += 1
        }
        guard level >= 1, idx < text.endIndex, text[idx] == " " || text[idx] == "\t" else { return nil }
        while idx < text.endIndex && (text[idx] == " " || text[idx] == "\t") {
            idx = text.index(after: idx)
        }
        let prefixLen = text[..<idx].utf16.count
        let contentStr = String(text[idx...])
        let marker = NSRange(location: line.utf16Offset, length: prefixLen)
        let content = Slice(text: contentStr, utf16Offset: line.utf16Offset + prefixLen)
        return .heading(level: level, marker: marker, content: content)
    }

    private static func isHorizontalRule(_ text: String) -> Bool {
        let stripped = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func isBlockquoteLine(_ text: String) -> Bool {
        let trimmed = text.drop(while: { $0 == " " })
        return (text.count - trimmed.count) <= 3 && trimmed.first == ">"
    }

    private static func stripBlockquotePrefix(_ line: Line) -> (marker: NSRange, inner: Line)? {
        let text = line.text
        var idx = text.startIndex
        var spaces = 0
        while idx < text.endIndex && text[idx] == " " && spaces < 3 {
            idx = text.index(after: idx)
            spaces += 1
        }
        guard idx < text.endIndex, text[idx] == ">" else { return nil }
        idx = text.index(after: idx)
        if idx < text.endIndex && text[idx] == " " {
            idx = text.index(after: idx)
        }
        let prefixLen = text[..<idx].utf16.count
        let rest = String(text[idx...])
        return (
            marker: NSRange(location: line.utf16Offset, length: prefixLen),
            inner: Line(text: rest, utf16Offset: line.utf16Offset + prefixLen, utf16Length: max(0, line.utf16Length - prefixLen))
        )
    }

    private static func parseListItem(_ line: Line) -> (ordered: Bool, indent: Int, item: ListItem)? {
        let text = line.text
        var idx = text.startIndex
        var indent = 0
        while idx < text.endIndex {
            if text[idx] == " " { indent += 1; idx = text.index(after: idx) }
            else if text[idx] == "\t" { indent += 2; idx = text.index(after: idx) }
            else { break }
        }
        guard idx < text.endIndex else { return nil }
        let markerStart = idx

        // Unordered: -, *, + followed by space or tab
        if text[idx] == "-" || text[idx] == "*" || text[idx] == "+" {
            let afterMarker = text.index(after: idx)
            guard afterMarker < text.endIndex, text[afterMarker] == " " || text[afterMarker] == "\t" else { return nil }
            let contentStart = text.index(after: afterMarker)
            let markerLoc = line.utf16Offset + text[..<markerStart].utf16.count
            let markerLen = text[markerStart..<contentStart].utf16.count
            let contentOffset = line.utf16Offset + text[..<contentStart].utf16.count
            return (
                ordered: false,
                indent: indent,
                item: ListItem(
                    indent: indent,
                    markerRange: NSRange(location: markerLoc, length: markerLen),
                    content: Slice(text: String(text[contentStart...]), utf16Offset: contentOffset)
                )
            )
        }

        // Ordered: digits + "." + space or tab
        if text[idx].isASCII && text[idx].isNumber {
            var numEnd = idx
            var digits = 0
            while numEnd < text.endIndex && text[numEnd].isASCII && text[numEnd].isNumber && digits < 9 {
                numEnd = text.index(after: numEnd)
                digits += 1
            }
            guard numEnd < text.endIndex, text[numEnd] == "." else { return nil }
            let afterDot = text.index(after: numEnd)
            guard afterDot < text.endIndex, text[afterDot] == " " || text[afterDot] == "\t" else { return nil }
            let contentStart = text.index(after: afterDot)
            let markerLoc = line.utf16Offset + text[..<markerStart].utf16.count
            let markerLen = text[markerStart..<contentStart].utf16.count
            let contentOffset = line.utf16Offset + text[..<contentStart].utf16.count
            return (
                ordered: true,
                indent: indent,
                item: ListItem(
                    indent: indent,
                    markerRange: NSRange(location: markerLoc, length: markerLen),
                    content: Slice(text: String(text[contentStart...]), utf16Offset: contentOffset)
                )
            )
        }

        return nil
    }

    private static func buildList(from flat: [(ordered: Bool, item: ListItem)]) -> Block {
        let baseIndent = flat[0].item.indent
        let ordered = flat[0].ordered
        var items: [ListItem] = []
        var idx = 0

        while idx < flat.count {
            var current = flat[idx].item
            idx += 1
            var nested: [(ordered: Bool, item: ListItem)] = []
            while idx < flat.count && flat[idx].item.indent > baseIndent {
                nested.append(flat[idx])
                idx += 1
            }
            if !nested.isEmpty {
                current.children.append(buildList(from: nested))
            }
            items.append(current)
        }
        return .list(ordered: ordered, items: items)
    }

    private static func parseTableDelimiter(_ text: String) -> [Alignment]? {
        guard text.contains("|") else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        var core = trimmed[...]
        if core.hasPrefix("|") { core = core.dropFirst() }
        if core.hasSuffix("|") { core = core.dropLast() }
        let rawCells = core.split(separator: "|", omittingEmptySubsequences: false)
        guard !rawCells.isEmpty else { return nil }
        var alignments: [Alignment] = []
        for raw in rawCells {
            let cell = raw.trimmingCharacters(in: .whitespaces)
            guard cell.count >= 3 else { return nil }
            let leftColon = cell.hasPrefix(":")
            let rightColon = cell.hasSuffix(":")
            var dashes = cell[...]
            if leftColon { dashes = dashes.dropFirst() }
            if rightColon { dashes = dashes.dropLast() }
            guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon { alignments.append(.center) }
            else if rightColon { alignments.append(.right) }
            else { alignments.append(.left) }
        }
        return alignments
    }

    private static func parseTableRow(_ line: Line) -> [Slice]? {
        guard line.text.contains("|") else { return nil }
        let text = line.text
        var start = text.startIndex
        var end = text.endIndex
        while start < end && text[start] == " " { start = text.index(after: start) }
        while end > start && text[text.index(before: end)] == " " { end = text.index(before: end) }
        if start < end && text[start] == "|" { start = text.index(after: start) }
        if end > start && text[text.index(before: end)] == "|" { end = text.index(before: end) }

        var cells: [Slice] = []
        var cellStart = start
        var cur = start
        while cur <= end {
            if cur == end || text[cur] == "|" {
                // Trim outer whitespace while keeping accurate UTF-16 offsets.
                var s = cellStart
                var e = cur
                while s < e && text[s] == " " { s = text.index(after: s) }
                while e > s && text[text.index(before: e)] == " " { e = text.index(before: e) }
                let offset = line.utf16Offset + text[..<s].utf16.count
                cells.append(Slice(text: String(text[s..<e]), utf16Offset: offset))
                if cur == end { break }
                cur = text.index(after: cur)
                cellStart = cur
            } else {
                cur = text.index(after: cur)
            }
        }
        return cells.isEmpty ? nil : cells
    }

    // MARK: - Inline parser

    private static let escapableChars: Set<Character> = ["\\", "*", "_", "`", "~", "[", "]", "(", ")", "#", ">", "-", "+", "!", "|"]

    private static func parseInlines(_ slice: Slice) -> [Inline] {
        parseInlines(slice.text, baseOffset: slice.utf16Offset)
    }

    private static func parseInlines(_ text: String, baseOffset: Int) -> [Inline] {
        var nodes: [Inline] = []
        var plain = ""
        var i = text.startIndex

        func flushPlain() {
            if !plain.isEmpty {
                nodes.append(.text(plain))
                plain = ""
            }
        }

        func utf16Offset(of index: String.Index) -> Int {
            baseOffset + text[..<index].utf16.count
        }

        while i < text.endIndex {
            let ch = text[i]

            // 1. Backslash escape
            if ch == "\\" {
                let next = text.index(after: i)
                if next < text.endIndex && escapableChars.contains(text[next]) {
                    flushPlain()
                    let slashRange = NSRange(location: utf16Offset(of: i), length: 1)
                    nodes.append(.escaped(character: String(text[next]), slashRange: slashRange))
                    i = text.index(after: next)
                    continue
                }
            }

            // 2. Inline code span (`...` or ``...``)
            if ch == "`" {
                if let match = matchCodeSpan(in: text, from: i, baseOffset: baseOffset) {
                    flushPlain()
                    nodes.append(match.node)
                    i = match.nextIndex
                    continue
                }
            }

            // 3. Markdown link: [label](url)
            if ch == "[" {
                if let match = matchMarkdownLink(in: text, from: i, baseOffset: baseOffset) {
                    flushPlain()
                    nodes.append(match.node)
                    i = match.nextIndex
                    continue
                }
            }

            // 4. Autolink: <https://...> or <mailto:...>
            if ch == "<" {
                if let match = matchAngleAutolink(in: text, from: i, baseOffset: baseOffset) {
                    flushPlain()
                    nodes.append(match.node)
                    i = match.nextIndex
                    continue
                }
            }

            // 5. Bare URL: https://... or http://...
            if ch == "h", (text[i...].hasPrefix("https://") || text[i...].hasPrefix("http://")) {
                let prevIsWord = i > text.startIndex && isWordChar(text[text.index(before: i)])
                if !prevIsWord, let match = matchBareURL(in: text, from: i, baseOffset: baseOffset) {
                    flushPlain()
                    nodes.append(match.node)
                    i = match.nextIndex
                    continue
                }
            }

            // 6. Emphasis & strikethrough (*, _, ~)
            if ch == "*" || ch == "_" || ch == "~" {
                if let match = matchDelimited(in: text, from: i, baseOffset: baseOffset) {
                    flushPlain()
                    nodes.append(match.node)
                    i = match.nextIndex
                    continue
                }
            }

            plain.append(ch)
            i = text.index(after: i)
        }

        flushPlain()
        return nodes
    }

    private static func matchCodeSpan(in text: String, from start: String.Index, baseOffset: Int) -> (node: Inline, nextIndex: String.Index)? {
        var tickEnd = start
        while tickEnd < text.endIndex && text[tickEnd] == "`" {
            tickEnd = text.index(after: tickEnd)
        }
        let count = text.distance(from: start, to: tickEnd)
        let closingMarker = String(repeating: "`", count: count)

        var search = tickEnd
        while search < text.endIndex {
            guard let found = text.range(of: closingMarker, range: search..<text.endIndex) else { return nil }
            // Ensure exact run length (no extra adjacent backticks).
            let beforeOK = found.lowerBound == tickEnd || text[text.index(before: found.lowerBound)] != "`"
            let afterOK = found.upperBound == text.endIndex || text[found.upperBound] != "`"
            if beforeOK && afterOK {
                var content = String(text[tickEnd..<found.lowerBound])
                if content.count >= 2 && content.hasPrefix(" ") && content.hasSuffix(" ") && !content.allSatisfy({ $0 == " " }) {
                    content = String(content.dropFirst().dropLast())
                }
                let openLoc = baseOffset + text[..<start].utf16.count
                let innerLoc = baseOffset + text[..<tickEnd].utf16.count
                let closeLoc = baseOffset + text[..<found.lowerBound].utf16.count
                let node = Inline.code(
                    content: content,
                    open: NSRange(location: openLoc, length: count),
                    close: NSRange(location: closeLoc, length: count),
                    inner: NSRange(location: innerLoc, length: closeLoc - innerLoc)
                )
                return (node, found.upperBound)
            }
            search = found.upperBound
        }
        return nil
    }

    private static func matchMarkdownLink(in text: String, from start: String.Index, baseOffset: Int) -> (node: Inline, nextIndex: String.Index)? {
        let labelStart = text.index(after: start)
        var cursor = labelStart
        var bracketDepth = 0
        var labelEnd: String.Index?

        while cursor < text.endIndex {
            let c = text[cursor]
            if c == "\\" {
                let next = text.index(after: cursor)
                cursor = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            if c == "[" {
                bracketDepth += 1
            } else if c == "]" {
                if bracketDepth == 0 {
                    labelEnd = cursor
                    break
                }
                bracketDepth -= 1
            }
            cursor = text.index(after: cursor)
        }

        guard let labelEnd else { return nil }
        let afterCloseBracket = text.index(after: labelEnd)
        guard afterCloseBracket < text.endIndex, text[afterCloseBracket] == "(" else { return nil }

        let urlStart = text.index(after: afterCloseBracket)
        var urlCursor = urlStart
        var parenDepth = 0
        var urlEnd: String.Index?
        while urlCursor < text.endIndex {
            let c = text[urlCursor]
            if c == "\\" {
                let next = text.index(after: urlCursor)
                urlCursor = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            if c.isWhitespace { break }
            if c == "(" {
                parenDepth += 1
            } else if c == ")" {
                if parenDepth == 0 {
                    urlEnd = urlCursor
                    break
                }
                parenDepth -= 1
            }
            urlCursor = text.index(after: urlCursor)
        }

        guard let urlEnd else { return nil }
        let rawURL = String(text[urlStart..<urlEnd]).trimmingCharacters(in: .whitespaces)
        guard isSafeURL(rawURL) else { return nil }

        let labelText = String(text[labelStart..<labelEnd])
        guard !labelText.isEmpty else { return nil }

        let openLoc = baseOffset + text[..<start].utf16.count
        let labelLoc = baseOffset + text[..<labelStart].utf16.count
        let labelLen = text[labelStart..<labelEnd].utf16.count
        let tailLoc = baseOffset + text[..<labelEnd].utf16.count
        let afterParen = text.index(after: urlEnd)
        let tailLen = text[labelEnd..<afterParen].utf16.count

        let children = parseInlines(labelText, baseOffset: labelLoc)
        let node = Inline.link(
            label: children,
            url: rawURL,
            openBracket: NSRange(location: openLoc, length: 1),
            tailSyntax: NSRange(location: tailLoc, length: tailLen),
            labelRange: NSRange(location: labelLoc, length: labelLen)
        )
        return (node, afterParen)
    }

    private static func matchAngleAutolink(in text: String, from start: String.Index, baseOffset: Int) -> (node: Inline, nextIndex: String.Index)? {
        let contentStart = text.index(after: start)
        guard let close = text[contentStart...].firstIndex(of: ">") else { return nil }
        let raw = String(text[contentStart..<close])
        guard !raw.contains(where: \.isWhitespace), isSafeURL(raw) else { return nil }

        let openLoc = baseOffset + text[..<start].utf16.count
        let contentLoc = baseOffset + text[..<contentStart].utf16.count
        let contentLen = text[contentStart..<close].utf16.count
        let closeLoc = baseOffset + text[..<close].utf16.count
        let display = raw.lowercased().hasPrefix("mailto:") ? String(raw.dropFirst(7)) : raw
        let node = Inline.autoLink(
            url: raw,
            display: display,
            openAngle: NSRange(location: openLoc, length: 1),
            closeAngle: NSRange(location: closeLoc, length: 1),
            linkRange: NSRange(location: contentLoc, length: contentLen)
        )
        return (node, text.index(after: close))
    }

    private static func matchBareURL(in text: String, from start: String.Index, baseOffset: Int) -> (node: Inline, nextIndex: String.Index)? {
        var end = start
        while end < text.endIndex {
            let c = text[end]
            if c.isWhitespace || c == "<" || c == ">" || c == "\"" || c == "'" { break }
            end = text.index(after: end)
        }
        // Strip trailing sentence punctuation unless balanced parentheses.
        while end > start {
            let prev = text.index(before: end)
            let c = text[prev]
            if c == "." || c == "," || c == ";" || c == ":" || c == "!" || c == "?" {
                end = prev
            } else if c == ")" {
                let candidate = text[start..<end]
                let opens = candidate.filter { $0 == "(" }.count
                let closes = candidate.filter { $0 == ")" }.count
                if closes > opens { end = prev } else { break }
            } else {
                break
            }
        }
        let raw = String(text[start..<end])
        guard raw.count > 8, isSafeURL(raw) else { return nil }
        let loc = baseOffset + text[..<start].utf16.count
        let len = text[start..<end].utf16.count
        return (.autoLink(url: raw, display: raw, openAngle: nil, closeAngle: nil, linkRange: NSRange(location: loc, length: len)), end)
    }

    private static func matchDelimited(in text: String, from start: String.Index, baseOffset: Int) -> (node: Inline, nextIndex: String.Index)? {
        let ch = text[start]

        // Count consecutive delimiter characters at start.
        var runEnd = start
        while runEnd < text.endIndex && text[runEnd] == ch {
            runEnd = text.index(after: runEnd)
        }
        let runCount = text.distance(from: start, to: runEnd)

        // Candidate delimiter widths, longest first.
        let candidates: [Int]
        switch ch {
        case "~":
            guard runCount == 2 else { return nil }
            candidates = [2]
        case "*", "_":
            candidates = [3, 2, 1].filter { $0 <= runCount }
        default:
            return nil
        }

        for width in candidates {
            let openEnd = text.index(start, offsetBy: width)
            guard openEnd < text.endIndex else { continue }
            let afterOpen = text[openEnd]
            // Opening delimiter cannot be followed by whitespace (or the same delimiter).
            if afterOpen.isWhitespace || afterOpen == ch { continue }
            // Intraword underscore cannot open emphasis (e.g. foo_bar_baz).
            if ch == "_", start > text.startIndex, isWordChar(text[text.index(before: start)]) {
                continue
            }

            if let closeStart = findClosingDelimiter(ch, width: width, in: text, from: openEnd) {
                let closeEnd = text.index(closeStart, offsetBy: width)
                let innerText = String(text[openEnd..<closeStart])
                guard !innerText.isEmpty else { continue }

                let openLoc = baseOffset + text[..<start].utf16.count
                let innerLoc = baseOffset + text[..<openEnd].utf16.count
                let closeLoc = baseOffset + text[..<closeStart].utf16.count
                let openRange = NSRange(location: openLoc, length: width)
                let closeRange = NSRange(location: closeLoc, length: width)
                let innerRange = NSRange(location: innerLoc, length: closeLoc - innerLoc)
                let children = parseInlines(innerText, baseOffset: innerLoc)

                let node: Inline
                if ch == "~" {
                    node = .strikethrough(children: children, open: openRange, close: closeRange, inner: innerRange)
                } else if width == 3 {
                    node = .boldItalic(children: children, open: openRange, close: closeRange, inner: innerRange)
                } else if width == 2 {
                    node = .bold(children: children, open: openRange, close: closeRange, inner: innerRange)
                } else {
                    node = .italic(children: children, open: openRange, close: closeRange, inner: innerRange)
                }
                return (node, closeEnd)
            }
        }
        return nil
    }

    private static func findClosingDelimiter(_ ch: Character, width: Int, in text: String, from searchStart: String.Index) -> String.Index? {
        var cur = searchStart
        while cur < text.endIndex {
            let c = text[cur]
            if c == "\\" {
                let next = text.index(after: cur)
                cur = next < text.endIndex ? text.index(after: next) : next
                continue
            }
            // Skip over inline code spans so delimiters inside `code` don't close outer emphasis.
            if c == "`" {
                var tickEnd = cur
                while tickEnd < text.endIndex && text[tickEnd] == "`" { tickEnd = text.index(after: tickEnd) }
                let count = text.distance(from: cur, to: tickEnd)
                let marker = String(repeating: "`", count: count)
                if let close = text.range(of: marker, range: tickEnd..<text.endIndex) {
                    cur = close.upperBound
                    continue
                }
                cur = tickEnd
                continue
            }
            if c == ch {
                var runEnd = cur
                while runEnd < text.endIndex && text[runEnd] == ch {
                    runEnd = text.index(after: runEnd)
                }
                let runCount = text.distance(from: cur, to: runEnd)
                if runCount >= width {
                    // Closing delimiter cannot be preceded by whitespace.
                    let beforeClose = text[text.index(before: cur)]
                    if !beforeClose.isWhitespace {
                        let candidateStart = text.index(runEnd, offsetBy: -width)
                        // If a longer run like `***` closes inner `**` or `*`, take the matching width
                        // when exact or when runCount == width (or when closing * inside **...*...***).
                        let afterCloseOK: Bool
                        if ch == "_", runEnd < text.endIndex, isWordChar(text[runEnd]) {
                            afterCloseOK = false
                        } else {
                            afterCloseOK = true
                        }
                        if afterCloseOK {
                            if runCount == width {
                                return cur
                            }
                            // Allow `**bold *italic***` or `*italic **bold***` where `***` closes both.
                            if ch == "*" && runCount == 3 && width < 3 {
                                return candidateStart
                            }
                        }
                    }
                }
                cur = runEnd
                continue
            }
            cur = text.index(after: cur)
        }
        return nil
    }

    private static func isWordChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber
    }

    static func isSafeURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme)
    }

    // MARK: - HTML rendering

    private static let rootStyle = "font-family:-apple-system,BlinkMacSystemFont,'Helvetica Neue',Arial,sans-serif;font-size:14px;line-height:1.6;color:#18181b;"

    private static func renderHTML(_ block: Block, isLast: Bool) -> String {
        let mb = isLast ? "0" : "12px"
        switch block {
        case .paragraph(let lines):
            let body = lines.map { renderInlines(parseInlines($0)) }.joined(separator: "<br>")
            return "<p style=\"margin:0 0 \(mb) 0;\">\(body)</p>"

        case .heading(let level, _, let content):
            let sizes = [1: "20px", 2: "17px", 3: "15px", 4: "14px", 5: "13px", 6: "13px"]
            let size = sizes[level] ?? "14px"
            let inner = renderInlines(parseInlines(content))
            return "<h\(level) style=\"margin:0 0 \(mb) 0;font-size:\(size);font-weight:600;line-height:1.35;color:#18181b;\">\(inner)</h\(level)>"

        case .codeBlock(_, _, let content, _):
            return "<pre style=\"margin:0 0 \(mb) 0;padding:10px 12px;background:#f4f4f5;border-radius:6px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px;line-height:1.5;overflow-x:auto;white-space:pre-wrap;\"><code>\(escapeHTML(content))</code></pre>"

        case .horizontalRule:
            return "<hr style=\"border:none;border-top:1px solid #e4e4e7;margin:16px 0;\">"

        case .blockquote(_, _, let inner):
            var parts: [String] = []
            for (idx, child) in inner.enumerated() {
                parts.append(renderHTML(child, isLast: idx == inner.count - 1))
            }
            return "<blockquote style=\"margin:0 0 \(mb) 0;padding-left:12px;border-left:2px solid #d4d4d8;color:#71717a;\">\(parts.joined(separator: "\n"))</blockquote>"

        case .list(let ordered, let items):
            let tag = ordered ? "ol" : "ul"
            let renderedItems = items.map { item -> String in
                var html = renderInlines(parseInlines(item.content))
                if !item.children.isEmpty {
                    html += "\n" + item.children.enumerated().map { idx, child in
                        renderHTML(child, isLast: idx == item.children.count - 1)
                    }.joined(separator: "\n")
                }
                return "<li style=\"margin:2px 0;\">\(html)</li>"
            }.joined(separator: "\n")
            return "<\(tag) style=\"margin:0 0 \(mb) 0;padding-left:22px;\">\n\(renderedItems)\n</\(tag)>"

        case .table(let headers, let alignments, let rows, _):
            let headCells = headers.enumerated().map { idx, cell in
                let align = idx < alignments.count ? alignments[idx].css : "left"
                return "<th style=\"text-align:\(align);padding:6px 10px;border-bottom:2px solid #e4e4e7;font-weight:600;\">\(renderInlines(parseInlines(cell)))</th>"
            }.joined()
            let bodyRows = rows.map { row in
                let tds = (0..<headers.count).map { idx in
                    let align = idx < alignments.count ? alignments[idx].css : "left"
                    let cellHTML = idx < row.count ? renderInlines(parseInlines(row[idx])) : ""
                    return "<td style=\"text-align:\(align);padding:6px 10px;border-bottom:1px solid #f4f4f5;\">\(cellHTML)</td>"
                }.joined()
                return "<tr>\(tds)</tr>"
            }.joined(separator: "\n")
            return "<table style=\"border-collapse:collapse;margin:0 0 \(mb) 0;font-size:14px;\"><thead><tr>\(headCells)</tr></thead><tbody>\(bodyRows)</tbody></table>"
        }
    }

    private static func renderInlines(_ nodes: [Inline]) -> String {
        var out = ""
        for node in nodes {
            switch node {
            case .text(let s):
                out += escapeHTML(s)
            case .escaped(let ch, _):
                out += escapeHTML(ch)
            case .code(let content, _, _, _):
                out += "<code style=\"font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:13px;background:#f4f4f5;padding:1px 5px;border-radius:4px;\">\(escapeHTML(content))</code>"
            case .bold(let children, _, _, _):
                out += "<strong>\(renderInlines(children))</strong>"
            case .italic(let children, _, _, _):
                out += "<em>\(renderInlines(children))</em>"
            case .boldItalic(let children, _, _, _):
                out += "<strong><em>\(renderInlines(children))</em></strong>"
            case .strikethrough(let children, _, _, _):
                out += "<del>\(renderInlines(children))</del>"
            case .link(let label, let url, _, _, _):
                out += "<a href=\"\(escapeAttribute(url))\" style=\"color:#2563eb;text-decoration:underline;\">\(renderInlines(label))</a>"
            case .autoLink(let url, let display, _, _, _):
                out += "<a href=\"\(escapeAttribute(url))\" style=\"color:#2563eb;text-decoration:underline;\">\(escapeHTML(display))</a>"
            }
        }
        return out
    }

    static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for c in text {
            switch c {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(c)
            }
        }
        return out
    }

    private static func escapeAttribute(_ text: String) -> String {
        escapeHTML(text)
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    // MARK: - Live editor span collection

    private static func collectSpans(_ block: Block, into out: inout [StyledSpan]) {
        switch block {
        case .paragraph(let lines):
            for line in lines {
                collectInlineSpans(parseInlines(line), into: &out)
            }

        case .heading(let level, let marker, let content):
            out.append(StyledSpan(range: marker, kind: .syntax))
            if content.utf16Length > 0 {
                out.append(StyledSpan(range: content.range, kind: .heading(level)))
                collectInlineSpans(parseInlines(content), into: &out)
            }

        case .codeBlock(let openFence, let closeFence, _, let fullRange):
            out.append(StyledSpan(range: fullRange, kind: .codeBlock))
            out.append(StyledSpan(range: openFence, kind: .syntax))
            if let closeFence {
                out.append(StyledSpan(range: closeFence, kind: .syntax))
            }

        case .horizontalRule(let range):
            out.append(StyledSpan(range: range, kind: .horizontalRule))

        case .blockquote(let markers, let fullRange, let inner):
            out.append(StyledSpan(range: fullRange, kind: .blockquote))
            for m in markers { out.append(StyledSpan(range: m, kind: .syntax)) }
            for child in inner { collectSpans(child, into: &out) }

        case .list(_, let items):
            for item in items {
                out.append(StyledSpan(range: item.markerRange, kind: .listMarker))
                collectInlineSpans(parseInlines(item.content), into: &out)
                for child in item.children { collectSpans(child, into: &out) }
            }

        case .table(let headers, _, let rows, let delimiterRange):
            for header in headers {
                if header.utf16Length > 0 {
                    out.append(StyledSpan(range: header.range, kind: .bold))
                    collectInlineSpans(parseInlines(header), into: &out)
                }
            }
            out.append(StyledSpan(range: delimiterRange, kind: .syntax))
            for row in rows {
                for cell in row {
                    collectInlineSpans(parseInlines(cell), into: &out)
                }
            }
        }
    }

    private static func collectInlineSpans(_ nodes: [Inline], into out: inout [StyledSpan]) {
        for node in nodes {
            switch node {
            case .text:
                break
            case .escaped(_, let slashRange):
                out.append(StyledSpan(range: slashRange, kind: .syntax))
            case .code(_, let open, let close, let inner):
                out.append(StyledSpan(range: open, kind: .syntax))
                out.append(StyledSpan(range: inner, kind: .inlineCode))
                out.append(StyledSpan(range: close, kind: .syntax))
            case .bold(let children, let open, let close, let inner):
                out.append(StyledSpan(range: open, kind: .syntax))
                out.append(StyledSpan(range: inner, kind: .bold))
                out.append(StyledSpan(range: close, kind: .syntax))
                collectInlineSpans(children, into: &out)
            case .italic(let children, let open, let close, let inner):
                out.append(StyledSpan(range: open, kind: .syntax))
                out.append(StyledSpan(range: inner, kind: .italic))
                out.append(StyledSpan(range: close, kind: .syntax))
                collectInlineSpans(children, into: &out)
            case .boldItalic(let children, let open, let close, let inner):
                out.append(StyledSpan(range: open, kind: .syntax))
                out.append(StyledSpan(range: inner, kind: .bold))
                out.append(StyledSpan(range: inner, kind: .italic))
                out.append(StyledSpan(range: close, kind: .syntax))
                collectInlineSpans(children, into: &out)
            case .strikethrough(let children, let open, let close, let inner):
                out.append(StyledSpan(range: open, kind: .syntax))
                out.append(StyledSpan(range: inner, kind: .strikethrough))
                out.append(StyledSpan(range: close, kind: .syntax))
                collectInlineSpans(children, into: &out)
            case .link(let label, _, let openBracket, let tailSyntax, let labelRange):
                out.append(StyledSpan(range: openBracket, kind: .syntax))
                out.append(StyledSpan(range: labelRange, kind: .link))
                out.append(StyledSpan(range: tailSyntax, kind: .syntax))
                collectInlineSpans(label, into: &out)
            case .autoLink(_, _, let openAngle, let closeAngle, let linkRange):
                if let openAngle { out.append(StyledSpan(range: openAngle, kind: .syntax)) }
                out.append(StyledSpan(range: linkRange, kind: .link))
                if let closeAngle { out.append(StyledSpan(range: closeAngle, kind: .syntax)) }
            }
        }
    }
}
