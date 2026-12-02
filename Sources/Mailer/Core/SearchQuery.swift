import Foundation

/// Structured representation of what a user typed in the search box.
///
/// Supports plain text, quoted phrases, leading-dot file extensions (`.aar`,
/// `.pdf`, `*.xlsx`, `.tar.gz`), and standard mail operators (`from:`, `to:`,
/// `cc:`, `subject:`, `filename:`, `file:`, `ext:`, `has:attachment`,
/// `has:drive`, `in:`, `is:`, `before:`, `after:`, `newer_than:`,
/// `older_than:`, and `-` negation).
struct SearchQuery: Equatable, Sendable {

    enum Scope: Equatable, Sendable {
        case inbox, other, pinned, sent, drafts, archive, trash, spam, anywhere

        var mailbox: Mailbox? {
            switch self {
            case .inbox: .inbox
            case .other: .other
            case .pinned: .pinned
            case .sent: .sent
            case .drafts: .drafts
            case .archive: .archive
            case .trash: .trash
            case .spam: .spam
            case .anywhere: nil
            }
        }
    }

    struct ExtensionFilter: Equatable, Sendable {
        /// Lowercased extension without the leading dot, e.g. `"aar"`, `"tar.gz"`.
        var ext: String
        /// True for `ext:aar` or `filename:.aar` (only match real/inline attachments).
        /// False for bare `.aar` / `*.aar` (attachments first, plus literal `.aar` filename mentions).
        var strictAttachmentOnly: Bool
        var negated: Bool = false

        var isCompound: Bool { ext.contains(".") }
    }

    struct FilenameFilter: Equatable, Sendable {
        /// Lowercased filename or partial name (without leading dot).
        var pattern: String
        var negated: Bool = false
    }

    struct Term: Equatable, Sendable {
        var text: String
        var isPhrase: Bool
        /// True for tokens like `invoice.pdf` or `2026.pdf` (no `@`, not a URL) that may
        /// match either FTS5 or a substring of an attachment filename.
        var matchesAttachmentSubstring: Bool
        var negated: Bool = false
    }

    struct ColumnTerm: Equatable, Sendable {
        enum Column: String, Equatable, Sendable {
            case subject, sender, recipients
        }
        var column: Column
        var text: String
        var isPhrase: Bool
        var negated: Bool = false
    }

    var raw: String
    var terms: [Term] = []
    var columnTerms: [ColumnTerm] = []
    var extensions: [ExtensionFilter] = []
    var filenames: [FilenameFilter] = []
    var hasAttachment: Bool?
    var hasInlineLink: Bool?
    var scope: Scope?
    var isUnread: Bool?
    var isFlagged: Bool?
    var after: Date?
    var before: Date?

    var isEmpty: Bool {
        terms.isEmpty && columnTerms.isEmpty && extensions.isEmpty && filenames.isEmpty
            && hasAttachment == nil && hasInlineLink == nil && scope == nil
            && isUnread == nil && isFlagged == nil && after == nil && before == nil
    }

    /// Extensions that users treat interchangeably.
    static let extensionAliases: [String: [String]] = [
        "jpg": ["jpg", "jpeg"],
        "jpeg": ["jpg", "jpeg"],
        "tif": ["tif", "tiff"],
        "tiff": ["tif", "tiff"],
        "htm": ["htm", "html"],
        "html": ["htm", "html"],
        "mpg": ["mpg", "mpeg"],
        "mpeg": ["mpg", "mpeg"],
        "tgz": ["tgz", "gz"],
    ]

    static func exactAndAliasExtensions(for ext: String) -> [String] {
        extensionAliases[ext] ?? [ext]
    }

    // MARK: Parsing

    static func parse(_ input: String, now: Date = Date()) -> SearchQuery {
        var q = SearchQuery(raw: input.trimmingCharacters(in: .whitespacesAndNewlines))
        let tokens = tokenize(q.raw)
        for token in tokens {
            parseToken(token, into: &q, now: now)
        }
        return q
    }

    private struct RawToken {
        var value: String
        var wasQuoted: Bool
        var negated: Bool
        var op: String?
    }

    /// Splits a query into tokens, respecting `"quoted phrases"` and `op:"quoted value"`.
    private static func tokenize(_ input: String) -> [RawToken] {
        var out: [RawToken] = []
        var i = input.startIndex
        let end = input.endIndex

        while i < end {
            while i < end, input[i].isWhitespace { i = input.index(after: i) }
            guard i < end else { break }

            var negated = false
            if input[i] == "-" {
                let next = input.index(after: i)
                if next < end, !input[next].isWhitespace {
                    negated = true
                    i = next
                }
            }

            if input[i] == "\"" {
                i = input.index(after: i)
                let start = i
                while i < end, input[i] != "\"" { i = input.index(after: i) }
                let value = String(input[start..<i])
                if i < end, input[i] == "\"" { i = input.index(after: i) }
                if !value.trimmingCharacters(in: .whitespaces).isEmpty {
                    out.append(RawToken(value: value, wasQuoted: true, negated: negated, op: nil))
                }
                continue
            }

            // Read until whitespace or quote (which might follow `op:`).
            let tokenStart = i
            var colonIndex: String.Index?
            var emitted = false
            while i < end, !input[i].isWhitespace {
                if input[i] == ":", colonIndex == nil {
                    let prefix = String(input[tokenStart..<i]).lowercased()
                    if knownOperators.contains(prefix) {
                        colonIndex = i
                        i = input.index(after: i)
                        if i < end, input[i] == "\"" {
                            i = input.index(after: i)
                            let qStart = i
                            while i < end, input[i] != "\"" { i = input.index(after: i) }
                            let val = String(input[qStart..<i])
                            if i < end, input[i] == "\"" { i = input.index(after: i) }
                            if !val.trimmingCharacters(in: .whitespaces).isEmpty {
                                out.append(RawToken(value: val, wasQuoted: true, negated: negated, op: prefix))
                            }
                            emitted = true
                            break
                        }
                        continue
                    }
                }
                i = input.index(after: i)
            }

            guard !emitted else { continue }
            if let colon = colonIndex {
                let op = String(input[tokenStart..<colon]).lowercased()
                let val = String(input[input.index(after: colon)..<i])
                if !val.isEmpty {
                    out.append(RawToken(value: val, wasQuoted: false, negated: negated, op: op))
                }
            } else if i > tokenStart {
                let raw = String(input[tokenStart..<i])
                out.append(RawToken(value: raw, wasQuoted: false, negated: negated, op: nil))
            }
        }
        return out
    }

    private static let knownOperators: Set<String> = [
        "from", "to", "cc", "recipient", "subject",
        "filename", "file", "attachment", "ext", "type",
        "has", "in", "folder", "label", "is",
        "after", "since", "before", "until", "newer_than", "older_than"
    ]

    private static func parseToken(_ token: RawToken, into q: inout SearchQuery, now: Date) {
        if let op = token.op {
            let val = token.value.trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { return }
            let low = val.lowercased()
            switch op {
            case "from":
                q.columnTerms.append(.init(column: .sender, text: val, isPhrase: token.wasQuoted, negated: token.negated))
            case "to", "cc", "recipient":
                q.columnTerms.append(.init(column: .recipients, text: val, isPhrase: token.wasQuoted, negated: token.negated))
            case "subject":
                q.columnTerms.append(.init(column: .subject, text: val, isPhrase: token.wasQuoted, negated: token.negated))
            case "ext", "type":
                if let ext = normalizeExtension(low) {
                    q.extensions.append(.init(ext: ext, strictAttachmentOnly: true, negated: token.negated))
                }
            case "filename", "file", "attachment":
                if low.hasPrefix(".") || low.hasPrefix("*.") {
                    if let ext = normalizeExtension(low) {
                        q.extensions.append(.init(ext: ext, strictAttachmentOnly: true, negated: token.negated))
                    }
                } else {
                    q.filenames.append(.init(pattern: low, negated: token.negated))
                }
            case "has":
                switch low {
                case "attachment", "attachments", "file", "files":
                    q.hasAttachment = !token.negated
                case "drive", "cloud", "link":
                    q.hasInlineLink = !token.negated
                default:
                    break
                }
            case "in", "folder", "label":
                guard !token.negated else { return }
                switch low {
                case "inbox": q.scope = .inbox
                case "other": q.scope = .other
                case "sent": q.scope = .sent
                case "draft", "drafts": q.scope = .drafts
                case "archive", "archived": q.scope = .archive
                case "pinned", "starred": q.scope = .pinned
                case "trash", "bin", "deleted": q.scope = .trash
                case "spam", "junk": q.scope = .spam
                case "all", "anywhere": q.scope = .anywhere
                default: break
                }
            case "is":
                switch low {
                case "unread": q.isUnread = !token.negated
                case "read": q.isUnread = token.negated
                case "pinned", "starred", "flagged": q.isFlagged = !token.negated
                default: break
                }
            case "after", "since":
                if let d = parseDate(low) { q.after = d }
            case "before", "until":
                if let d = parseDate(low) { q.before = d }
            case "newer_than":
                if let d = parseRelativeDate(low, before: now) { q.after = d }
            case "older_than":
                if let d = parseRelativeDate(low, before: now) { q.before = d }
            default:
                break
            }
            return
        }

        if token.wasQuoted {
            q.terms.append(.init(text: token.value, isPhrase: true, matchesAttachmentSubstring: false, negated: token.negated))
            return
        }

        // Bare leading-dot or wildcard extension: `.aar`, `*.aar`, `.pdf`, `.tar.gz`.
        let low = token.value.lowercased()
        if low.hasPrefix(".") || low.hasPrefix("*.") {
            if let ext = normalizeExtension(low) {
                q.extensions.append(.init(ext: ext, strictAttachmentOnly: false, negated: token.negated))
            }
            return
        }

        // Plain word or compound filename/domain (e.g. `sladeid-android-sdk-1.0.0.aar`, `2026.pdf`, `karlmax`).
        let isFilenameLike = !low.contains("@") && !low.contains("://") && low.contains(".")
            && !SearchIndex.extensionOf(low).isEmpty
        if hasSearchableChars(token.value) {
            q.terms.append(.init(text: token.value, isPhrase: false, matchesAttachmentSubstring: isFilenameLike, negated: token.negated))
        }
    }

    private static func hasSearchableChars(_ s: String) -> Bool {
        s.contains { $0.isLetter || $0.isNumber }
    }

    /// Normalizes `.aar`, `*.aar`, `.tar.gz`, `aar` → `"aar"` or `"tar.gz"`.
    static func normalizeExtension(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        while s.hasPrefix("*") { s.removeFirst() }
        while s.hasPrefix(".") { s.removeFirst() }
        while s.hasSuffix(".") { s.removeLast() }
        guard !s.isEmpty, s.count <= 20 else { return nil }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        for part in parts {
            guard !part.isEmpty, part.count <= 12,
                  part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                return nil
            }
        }
        return s
    }

    private static func parseDate(_ s: String) -> Date? {
        let normalized = s.replacingOccurrences(of: "/", with: "-")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        for format in ["yyyy-MM-dd", "yyyy-M-d", "yyyy-MM", "yyyy"] {
            f.dateFormat = format
            if let d = f.date(from: normalized) { return d }
        }
        return nil
    }

    private static func parseRelativeDate(_ s: String, before now: Date) -> Date? {
        guard s.count >= 2, let unit = s.last, let n = Int(s.dropLast()), n > 0 else { return nil }
        let cal = Calendar.current
        switch unit {
        case "d": return cal.date(byAdding: .day, value: -n, to: now)
        case "w": return cal.date(byAdding: .weekOfYear, value: -n, to: now)
        case "m": return cal.date(byAdding: .month, value: -n, to: now)
        case "y": return cal.date(byAdding: .year, value: -n, to: now)
        default: return nil
        }
    }

    // MARK: Provider query translation (for server search)

    /// Gmail `q=` search string matching this query.
    func gmailQuery() -> String {
        var parts: [String] = []
        for t in terms {
            let prefix = t.negated ? "-" : ""
            if t.isPhrase {
                parts.append("\(prefix)\"\(t.text.replacingOccurrences(of: "\"", with: ""))\"")
            } else {
                parts.append("\(prefix)\(t.text)")
            }
        }
        for ct in columnTerms {
            let prefix = ct.negated ? "-" : ""
            let key = ct.column == .sender ? "from" : ct.column == .recipients ? "to" : "subject"
            let val = ct.isPhrase || ct.text.contains(" ") ? "\"\(ct.text.replacingOccurrences(of: "\"", with: ""))\"" : ct.text
            parts.append("\(prefix)\(key):\(val)")
        }
        for ext in extensions {
            let prefix = ext.negated ? "-" : ""
            if ext.strictAttachmentOnly {
                parts.append("\(prefix)filename:\(ext.ext)")
            } else {
                // Gmail's `filename:` covers MIME attachments; `".ext"` also finds
                // inline Google Drive chips (e.g. `sladeid-android-sdk-1.0.0.aar`).
                parts.append("\(prefix)(filename:\(ext.ext) OR \".\(ext.ext)\")")
            }
        }
        for f in filenames {
            let prefix = f.negated ? "-" : ""
            let val = f.pattern.contains(" ") ? "\"\(f.pattern.replacingOccurrences(of: "\"", with: ""))\"" : f.pattern
            parts.append("\(prefix)filename:\(val)")
        }
        if let has = hasAttachment { parts.append(has ? "has:attachment" : "-has:attachment") }
        if let has = hasInlineLink { parts.append(has ? "has:drive" : "-has:drive") }
        if let scope {
            switch scope {
            case .inbox: parts.append("in:inbox")
            case .other: parts.append("in:inbox")
            case .sent: parts.append("in:sent")
            case .drafts: parts.append("in:drafts")
            case .pinned: parts.append("is:starred")
            case .archive: parts.append("-in:inbox -in:sent -in:drafts -in:trash -in:spam")
            case .trash: parts.append("in:trash")
            case .spam: parts.append("in:spam")
            case .anywhere: parts.append("in:anywhere")
            }
        }
        if let unread = isUnread { parts.append(unread ? "is:unread" : "is:read") }
        if let flagged = isFlagged { parts.append(flagged ? "is:starred" : "-is:starred") }
        if let after { parts.append("after:\(Int(after.timeIntervalSince1970))") }
        if let before { parts.append("before:\(Int(before.timeIntervalSince1970))") }
        if scope != .trash && scope != .spam && scope != .anywhere {
            parts.append("-in:chats")
        }
        return parts.joined(separator: " ")
    }

    /// Microsoft Graph `$search` KQL string.
    func graphQuery() -> String {
        var parts: [String] = []
        for t in terms where !t.negated {
            let clean = t.text.replacingOccurrences(of: "\"", with: "")
            parts.append(t.isPhrase || clean.contains(" ") ? "\"\(clean)\"" : clean)
        }
        for ct in columnTerms where !ct.negated {
            let key = ct.column == .sender ? "from" : ct.column == .recipients ? "participants" : "subject"
            let clean = ct.text.replacingOccurrences(of: "\"", with: "")
            parts.append("\(key):\"\(clean)\"")
        }
        for ext in extensions where !ext.negated {
            if ext.strictAttachmentOnly {
                parts.append("attachment:\(ext.ext)")
            } else {
                parts.append("(attachment:\(ext.ext) OR \".\(ext.ext)\")")
            }
        }
        for f in filenames where !f.negated {
            parts.append("attachment:\"\(f.pattern.replacingOccurrences(of: "\"", with: ""))\"")
        }
        if hasAttachment == true { parts.append("hasAttachments:true") }
        return parts.joined(separator: " ")
    }

    /// IMAP `UID SEARCH` criteria string.
    func imapCriteria() -> String {
        var parts: [String] = []
        for t in terms where !t.negated {
            parts.append("TEXT \(IMAPClient.quoted(t.text))")
        }
        for ct in columnTerms where !ct.negated {
            switch ct.column {
            case .sender: parts.append("FROM \(IMAPClient.quoted(ct.text))")
            case .recipients: parts.append("TO \(IMAPClient.quoted(ct.text))")
            case .subject: parts.append("SUBJECT \(IMAPClient.quoted(ct.text))")
            }
        }
        for ext in extensions where !ext.negated {
            parts.append("TEXT \(IMAPClient.quoted("." + ext.ext))")
        }
        for f in filenames where !f.negated {
            parts.append("TEXT \(IMAPClient.quoted(f.pattern))")
        }
        if let unread = isUnread { parts.append(unread ? "UNSEEN" : "SEEN") }
        if isFlagged == true { parts.append("FLAGGED") }
        if let after { parts.append("SINCE \(IMAPMapping.searchDate(after))") }
        if let before { parts.append("BEFORE \(IMAPMapping.searchDate(before))") }
        return parts.isEmpty ? "ALL" : parts.joined(separator: " ")
    }

    /// Whether an attachment filename matches this query (used to surface matching
    /// attachment pills first on search result rows).
    func matchesAttachment(_ filename: String) -> Bool {
        let low = filename.lowercased()
        let ext = SearchIndex.extensionOf(low)
        for ef in extensions where !ef.negated {
            if ef.isCompound {
                if low.hasSuffix("." + ef.ext) { return true }
            } else if !ext.isEmpty {
                let exacts = Self.exactAndAliasExtensions(for: ef.ext)
                if exacts.contains(ext) || ext.hasPrefix(ef.ext) { return true }
            }
        }
        for ff in filenames where !ff.negated {
            if low.contains(ff.pattern) || (!ext.isEmpty && ext.hasPrefix(ff.pattern)) { return true }
        }
        for t in terms where !t.negated {
            if low.contains(t.text.lowercased()) { return true }
        }
        return false
    }
}

// MARK: - Indexing helpers

/// Extracts searchable attachment metadata (MIME attachments + inline cloud file
/// chips like Gmail's Google Drive chips) and builds FTS5 tokens.
enum SearchIndex {

    struct IndexedFile: Equatable, Sendable {
        var filename: String
        var filenameLower: String
        var ext: String
        var mimeType: String
        var isInlineLink: Bool
    }

    /// All searchable files for a message: real MIME attachments plus inline
    /// cloud file chips (Google Drive, Dropbox, OneDrive, Box, iCloud Drive).
    static func files(attachments: [Attachment], html: String?) -> [IndexedFile] {
        var out: [IndexedFile] = []
        var seen: Set<String> = []
        for a in attachments {
            let name = a.filename.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let lower = name.lowercased()
            let ext = extensionOf(lower).isEmpty ? extensionForMime(a.mimeType) : extensionOf(lower)
            out.append(IndexedFile(filename: name, filenameLower: lower, ext: ext,
                                   mimeType: a.mimeType.lowercased(), isInlineLink: false))
            seen.insert(lower)
        }
        if let html, !html.isEmpty {
            for name in inlineFiles(fromHTML: html) {
                let lower = name.lowercased()
                guard !seen.contains(lower) else { continue }
                seen.insert(lower)
                out.append(IndexedFile(filename: name, filenameLower: lower, ext: extensionOf(lower),
                                       mimeType: "", isInlineLink: true))
            }
        }
        return out
    }

    /// Extracts file names from Gmail Drive chips (`gmail_drive_chip`) and
    /// cloud storage links whose link text is a filename with an extension.
    static func inlineFiles(fromHTML html: String) -> [String] {
        var names: [String] = []
        var seen: Set<String> = []

        func consider(_ raw: String, requireExtension: Bool) {
            let stripped = stripTags(raw)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty, stripped.count <= 240 else { return }
            if requireExtension {
                guard !extensionOf(stripped).isEmpty else { return }
                // Avoid matching long prose sentences that happen to contain a dot.
                guard stripped.split(separator: " ").count <= 12 else { return }
            }
            let key = stripped.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            names.append(stripped)
        }

        // 1. Gmail Google Drive chips: <div class="gmail_chip gmail_drive_chip">...<span>file.aar</span>...</div>
        if html.range(of: "gmail_drive_chip", options: .caseInsensitive) != nil
            || html.range(of: "gmail_chip", options: .caseInsensitive) != nil {
            for match in matches(of: driveChipRegex, in: html) {
                consider(match, requireExtension: false)
            }
        }

        // 2. Cloud-storage links whose anchor text looks like a filename (`drive.google.com`, `dropbox.com`, etc.).
        if html.range(of: "drive.google.com", options: .caseInsensitive) != nil
            || html.range(of: "docs.google.com", options: .caseInsensitive) != nil
            || html.range(of: "dropbox.com", options: .caseInsensitive) != nil
            || html.range(of: "onedrive.live.com", options: .caseInsensitive) != nil
            || html.range(of: "1drv.ms", options: .caseInsensitive) != nil
            || html.range(of: "sharepoint.com", options: .caseInsensitive) != nil
            || html.range(of: "box.com", options: .caseInsensitive) != nil
            || html.range(of: "icloud.com/iclouddrive", options: .caseInsensitive) != nil {
            for match in matches(of: cloudLinkRegex, in: html) {
                consider(match, requireExtension: true)
            }
        }

        return names
    }

    private static let driveChipRegex = try! NSRegularExpression(
        pattern: #"<div\b[^>]*\bclass\s*=\s*["'][^"']*\bgmail_drive_chip\b[^"']*["'][^>]*>([\s\S]*?)</div>"#,
        options: [.caseInsensitive]
    )

    private static let cloudLinkRegex = try! NSRegularExpression(
        pattern: #"<a\b[^>]*\bhref\s*=\s*["']https?://[^"']*(?:drive\.google\.com|docs\.google\.com|dropbox\.com|1drv\.ms|onedrive\.live\.com|sharepoint\.com|box\.com|icloud\.com/iclouddrive)[^"']*["'][^>]*>([\s\S]*?)</a>"#,
        options: [.caseInsensitive]
    )

    private static func matches(of regex: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func stripTags(_ html: String) -> String {
        let noTags = html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        return MessageParser.decodeEntities(noTags)
    }

    /// Lowercased file extension without the dot (`"aar"`, `"pdf"`, `"jpeg"`), or `""`.
    /// Requires a non-empty stem before the last dot and 1–12 ASCII alphanumeric chars
    /// containing at least one letter (so version numbers like `v1.0` aren't treated as extensions).
    static func extensionOf(_ filename: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let dot = trimmed.lastIndex(of: "."), dot > trimmed.startIndex else { return "" }
        let ext = trimmed[trimmed.index(after: dot)...]
        guard !ext.isEmpty, ext.count <= 12 else { return "" }
        guard ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return "" }
        guard ext.contains(where: { $0.isASCII && $0.isLetter }) else { return "" }
        return ext.lowercased()
    }

    private static func extensionForMime(_ mime: String) -> String {
        switch mime.lowercased() {
        case "application/pdf": "pdf"
        case "text/calendar": "ics"
        case "image/jpeg": "jpeg"
        case "image/png": "png"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "application/zip": "zip"
        case "text/csv": "csv"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx"
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx"
        default: ""
        }
    }

    /// Text indexed into the `attachments` FTS5 column for a message: original filenames,
    /// CamelCase / letter-digit splits (so `Q4Report2026.pdf` matches `report` and `2026`),
    /// and extension aliases (so `jpg` matches `Slide1.jpeg`).
    static func attachmentSearchText(for files: [IndexedFile]) -> String {
        guard !files.isEmpty else { return "" }
        var pieces: [String] = []
        for f in files {
            pieces.append(f.filename)
            let split = splitIdentifierTokens(f.filename)
            if !split.isEmpty { pieces.append(split) }
            if !f.ext.isEmpty, let aliases = SearchQuery.extensionAliases[f.ext] {
                for alias in aliases where alias != f.ext { pieces.append(alias) }
            }
        }
        return pieces.joined(separator: " ")
    }

    /// Splits CamelCase and letter↔digit transitions so `Q4Report2026.pdf` yields `Q 4 Report 2026 pdf`.
    static func splitIdentifierTokens(_ s: String) -> String {
        var result = ""
        var prev: Character?
        let chars = Array(s)
        for i in chars.indices {
            let c = chars[i]
            if let p = prev {
                let lowerToUpper = p.isLowercase && c.isUppercase
                let acronymBreak = p.isUppercase && c.isUppercase && i + 1 < chars.count && chars[i + 1].isLowercase
                let letterDigit = (p.isLetter && c.isNumber) || (p.isNumber && c.isLetter)
                if lowerToUpper || acronymBreak || letterDigit {
                    result.append(" ")
                }
            }
            result.append(c)
            prev = c
        }
        return result == s ? "" : result
    }

    /// Checks whether `text` contains a filename-like literal `.ext` (e.g. `foo.aar`),
    /// ignoring bare words like `AAR` or `Aaron`.
    static func containsLiteralExtension(_ ext: String, in text: String) -> Bool {
        guard !text.isEmpty, !ext.isEmpty else { return false }
        let needle = "." + ext.lowercased()
        let low = text.lowercased()
        var searchFrom = low.startIndex
        while let range = low.range(of: needle, range: searchFrom..<low.endIndex) {
            let precededByName: Bool
            if range.lowerBound > low.startIndex {
                let before = low[low.index(before: range.lowerBound)]
                precededByName = before.isLetter || before.isNumber || before == "_" || before == "-" || before == ")"
            } else {
                precededByName = false
            }
            let followedByBoundary: Bool
            if range.upperBound < low.endIndex {
                let after = low[range.upperBound]
                followedByBoundary = !after.isLetter && !after.isNumber
            } else {
                followedByBoundary = true
            }
            if precededByName && followedByBoundary { return true }
            searchFrom = range.upperBound
        }
        return false
    }
}
