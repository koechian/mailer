import Foundation

/// One value in an IMAP response (RFC 3501 §4): an atom or number, a string
/// (quoted or literal), NIL, or a parenthesised list.
enum IMAPValue: Equatable, Sendable {
    case atom(String)
    case string(Data)
    case list([IMAPValue])
    case none

    /// The value as text: an atom, or a string read as UTF-8.
    var text: String? {
        switch self {
        case .atom(let a): a
        case .string(let d): String(data: d, encoding: .utf8) ?? String(decoding: d, as: UTF8.self)
        default: nil
        }
    }

    var number: UInt64? { if case .atom(let a) = self { UInt64(a) } else { nil } }
    var data: Data? {
        switch self {
        case .string(let d): d
        case .atom(let a): Data(a.utf8)
        default: nil
        }
    }
    var items: [IMAPValue] { if case .list(let l) = self { l } else { [] } }
}

enum IMAPParseError: Error { case malformed(String) }

/// Reads the values of one complete response, literals included (the
/// client has already read each `{n}` literal's bytes into the response).
struct IMAPTokenizer {
    private let bytes: [UInt8]
    private var index = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    /// Every value up to the end of the response.
    static func values(_ data: Data) throws -> [IMAPValue] {
        var t = IMAPTokenizer(data)
        var out: [IMAPValue] = []
        while let v = try t.next() { out.append(v) }
        return out
    }

    mutating func next() throws -> IMAPValue? {
        skipSpaces()
        guard index < bytes.count else { return nil }
        switch bytes[index] {
        case UInt8(ascii: "("):
            index += 1
            var items: [IMAPValue] = []
            while true {
                skipSpaces()
                guard index < bytes.count else { throw IMAPParseError.malformed("unclosed list") }
                if bytes[index] == UInt8(ascii: ")") { index += 1; return .list(items) }
                guard let v = try next() else { throw IMAPParseError.malformed("unclosed list") }
                items.append(v)
            }
        case UInt8(ascii: ")"):
            throw IMAPParseError.malformed("unexpected )")
        case UInt8(ascii: "\""):
            return .string(try quoted())
        case UInt8(ascii: "{"):
            return .string(try literal())
        default:
            let a = atom()
            return a.uppercased() == "NIL" ? IMAPValue.none : .atom(a)
        }
    }

    private mutating func skipSpaces() {
        while index < bytes.count, bytes[index] == 0x20 || bytes[index] == 0x0D || bytes[index] == 0x0A { index += 1 }
    }

    private mutating func quoted() throws -> Data {
        index += 1
        var out: [UInt8] = []
        while index < bytes.count {
            let b = bytes[index]
            if b == UInt8(ascii: "\\"), index + 1 < bytes.count {
                out.append(bytes[index + 1])
                index += 2
                continue
            }
            if b == UInt8(ascii: "\"") {
                // iCloud has sent unescaped quotes inside quoted strings. A
                // quote that is not followed by a delimiter is kept as text.
                let following = index + 1 < bytes.count ? bytes[index + 1] : 0x20
                if [0x20, 0x29, 0x0D, 0x0A].contains(following) || index + 1 == bytes.count {
                    index += 1
                    return Data(out)
                }
            }
            out.append(b)
            index += 1
        }
        throw IMAPParseError.malformed("unterminated string")
    }

    private mutating func literal() throws -> Data {
        guard let close = bytes[index...].firstIndex(of: UInt8(ascii: "}")),
              let n = Int(String(decoding: bytes[(index + 1)..<close].filter { $0 != UInt8(ascii: "+") }, as: UTF8.self))
        else { throw IMAPParseError.malformed("bad literal") }
        index = close + 1
        if index < bytes.count, bytes[index] == 0x0D { index += 1 }
        if index < bytes.count, bytes[index] == 0x0A { index += 1 }
        guard index + n <= bytes.count else { throw IMAPParseError.malformed("short literal") }
        defer { index += n }
        return Data(bytes[index..<(index + n)])
    }

    /// An atom, keeping a bracketed section whole: `BODY[HEADER.FIELDS (A B)]<0>`.
    private mutating func atom() -> String {
        var out: [UInt8] = []
        var depth = 0
        while index < bytes.count {
            let b = bytes[index]
            if b == UInt8(ascii: "[") { depth += 1 }
            if b == UInt8(ascii: "]") { depth = max(0, depth - 1) }
            if depth == 0, b == 0x20 || b == UInt8(ascii: "(") || b == UInt8(ascii: ")") || b == 0x0D || b == 0x0A { break }
            out.append(b)
            index += 1
        }
        return String(decoding: out, as: UTF8.self)
    }
}

// MARK: Responses

/// What a FETCH response says about one message.
struct IMAPFetchedMessage: Equatable, Sendable {
    var sequence: UInt32
    var uid: UInt32?
    var flags: Set<String>?
    var internalDate: Date?
    var size: Int?
    var modseq: UInt64?
    /// Section bodies by name as the server returned them: `BODY[]`,
    /// `BODY[HEADER]`, `BODY[2]`, `BODY[2.MIME]`.
    var sections: [String: Data] = [:]
}

/// A mailbox from LIST.
struct IMAPMailbox: Equatable, Sendable {
    var name: String
    var attributes: Set<String>
    var selectable: Bool { !attributes.contains("\\noselect") && !attributes.contains("\\nonexistent") }
}

/// What COPY or MOVE reports about where the messages went.
struct IMAPCopiedUIDs: Equatable, Sendable {
    var uidValidity: UInt32
    var uids: [UInt32: UInt32]
}

/// What SELECT or STATUS reports about a mailbox.
struct IMAPMailboxStatus: Equatable, Sendable {
    var uidValidity: UInt32 = 0
    var uidNext: UInt32 = 0
    var exists: Int = 0
    /// Nil when the mailbox has no mod-sequences (NOMODSEQ) or the server
    /// has no CONDSTORE.
    var highestModseq: UInt64?
}

enum IMAPResponse {

    /// A FETCH response (`* 12 FETCH (...)`), or nil for any other.
    static func fetch(_ response: Data) throws -> IMAPFetchedMessage? {
        let values = try IMAPTokenizer.values(response)
        guard values.count >= 4, values[0] == .atom("*"), values[2].text?.uppercased() == "FETCH",
              let seq = values[1].number, case .list(let items) = values[3] else { return nil }
        var m = IMAPFetchedMessage(sequence: UInt32(clamping: seq))
        var i = 0
        while i + 1 < items.count {
            let key = items[i].text ?? ""
            let value = items[i + 1]
            switch key.uppercased() {
            case "UID": m.uid = value.number.map { UInt32(clamping: $0) }
            case "FLAGS": m.flags = Set(value.items.compactMap { $0.text?.lowercased() })
            case "INTERNALDATE": m.internalDate = value.text.flatMap(internalDate)
            case "RFC822.SIZE": m.size = value.number.map { Int($0) }
            case "MODSEQ": m.modseq = value.items.first?.number
            default:
                if key.uppercased().hasPrefix("BODY[") || key.uppercased().hasPrefix("BINARY[") {
                    // `BODY[]<0>` → `BODY[]`; the partial origin is not part of the name.
                    let name = key.firstIndex(of: "]").map { String(key[...$0]) } ?? key
                    m.sections[name.uppercased().replacingOccurrences(of: "BINARY[", with: "BODY[")] = value.data ?? Data()
                }
            }
            i += 2
        }
        return m
    }

    /// `* SEARCH 1 2 3` (optionally ending `(MODSEQ n)`), or nil.
    static func search(_ response: Data) throws -> [UInt32]? {
        let values = try IMAPTokenizer.values(response)
        guard values.count >= 2, values[0] == .atom("*"), values[1].text?.uppercased() == "SEARCH" else { return nil }
        return values.dropFirst(2).compactMap { $0.number.map { UInt32(clamping: $0) } }
    }

    /// `* LIST (\HasNoChildren \Sent) "/" "Sent Messages"`, or nil.
    static func list(_ response: Data) throws -> IMAPMailbox? {
        let values = try IMAPTokenizer.values(response)
        guard values.count >= 5, values[0] == .atom("*"), values[1].text?.uppercased() == "LIST",
              let raw = values[4].text else { return nil }
        return IMAPMailbox(name: ModifiedUTF7.decode(raw), attributes: Set(values[2].items.compactMap { $0.text?.lowercased() }))
    }

    /// `* CAPABILITY IMAP4rev1 IDLE …`, or the capabilities in a
    /// `[CAPABILITY …]` response code, uppercased.
    static func capabilities(_ line: String) -> Set<String>? {
        let upper = line.uppercased()
        if upper.hasPrefix("* CAPABILITY ") {
            return Set(upper.dropFirst("* CAPABILITY ".count).split(separator: " ").map(String.init))
        }
        if let range = upper.range(of: "[CAPABILITY "), let end = upper[range.upperBound...].firstIndex(of: "]") {
            return Set(upper[range.upperBound..<end].split(separator: " ").map(String.init))
        }
        return nil
    }

    /// Folds SELECT's untagged lines into the mailbox's status.
    static func apply(_ line: String, to status: inout IMAPMailboxStatus) {
        let upper = line.uppercased()
        func code(_ name: String) -> UInt64? {
            guard let r = upper.range(of: "[\(name) ") else { return nil }
            return UInt64(upper[r.upperBound...].prefix { $0.isNumber })
        }
        if let v = code("UIDVALIDITY") { status.uidValidity = UInt32(clamping: v) }
        if let v = code("UIDNEXT") { status.uidNext = UInt32(clamping: v) }
        if let v = code("HIGHESTMODSEQ") { status.highestModseq = v }
        if upper.hasSuffix(" EXISTS"), let n = Int(upper.dropFirst(2).prefix { $0.isNumber }) { status.exists = n }
    }

    /// The new UIDs of copied messages from a tagged `[COPYUID v src dst]`:
    /// the target mailbox's UIDVALIDITY, and old UID → new UID.
    static func copyUIDs(_ line: String) -> IMAPCopiedUIDs? {
        let upper = line.uppercased()
        guard let r = upper.range(of: "[COPYUID "), let end = upper[r.upperBound...].firstIndex(of: "]") else { return nil }
        let parts = upper[r.upperBound..<end].split(separator: " ")
        guard parts.count == 3, let validity = UInt32(parts[0]) else { return nil }
        let source = UIDSet.expand(String(parts[1])), target = UIDSet.expand(String(parts[2]))
        guard source.count == target.count else { return nil }
        return IMAPCopiedUIDs(uidValidity: validity, uids: Dictionary(zip(source, target), uniquingKeysWith: { first, _ in first }))
    }

    /// The new UID of an appended message from a tagged `[APPENDUID v uid]`.
    static func appendUID(_ line: String) -> (uidValidity: UInt32, uid: UInt32)? {
        let upper = line.uppercased()
        guard let r = upper.range(of: "[APPENDUID "), let end = upper[r.upperBound...].firstIndex(of: "]") else { return nil }
        let parts = upper[r.upperBound..<end].split(separator: " ")
        guard parts.count == 2, let validity = UInt32(parts[0]), let uid = UInt32(parts[1]) else { return nil }
        return (validity, uid)
    }

    /// `* STATUS "INBOX" (MESSAGES 3 UIDNEXT 4 UIDVALIDITY 5 HIGHESTMODSEQ 6)`.
    static func status(_ response: Data) throws -> IMAPMailboxStatus? {
        let values = try IMAPTokenizer.values(response)
        guard values.count >= 4, values[0] == .atom("*"), values[1].text?.uppercased() == "STATUS" else { return nil }
        let items = values[3].items
        var status = IMAPMailboxStatus()
        var i = 0
        while i + 1 < items.count {
            let value = items[i + 1].number
            switch items[i].text?.uppercased() {
            case "MESSAGES": status.exists = Int(value ?? 0)
            case "UIDNEXT": status.uidNext = UInt32(clamping: value ?? 0)
            case "UIDVALIDITY": status.uidValidity = UInt32(clamping: value ?? 0)
            case "HIGHESTMODSEQ": status.highestModseq = value
            default: break
            }
            i += 2
        }
        return status
    }

    /// `17-Jul-1996 02:44:25 -0700`.
    static func internalDate(_ s: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return f.date(from: s.trimmingCharacters(in: .whitespaces))
    }
}

// MARK: UID sets

enum UIDSet {
    /// `[1, 2, 3, 7]` → `1:3,7`.
    static func format(_ uids: [UInt32]) -> String {
        let sorted = Array(Set(uids)).sorted()
        var ranges: [String] = []
        var i = 0
        while i < sorted.count {
            var j = i
            while j + 1 < sorted.count, sorted[j + 1] == sorted[j] + 1 { j += 1 }
            ranges.append(i == j ? "\(sorted[i])" : "\(sorted[i]):\(sorted[j])")
            i = j + 1
        }
        return ranges.joined(separator: ",")
    }

    /// `1:3,7` → `[1, 2, 3, 7]`, in the order written.
    static func expand(_ s: String) -> [UInt32] {
        s.split(separator: ",").flatMap { piece -> [UInt32] in
            let ends = piece.split(separator: ":").compactMap { UInt32($0) }
            guard let first = ends.first else { return [] }
            guard ends.count == 2 else { return [first] }
            return first <= ends[1] ? Array(first...ends[1]) : Array((ends[1]...first).reversed())
        }
    }
}

// MARK: Mailbox names

/// IMAP's modified UTF-7 for mailbox names (RFC 3501 §5.1.3): `Entw&APw-rfe`
/// is "Entwürfe".
enum ModifiedUTF7 {
    static func decode(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            guard s[i] == "&" else { out.append(s[i]); i = s.index(after: i); continue }
            guard let dash = s[i...].firstIndex(of: "-") else { out += s[i...]; break }
            let encoded = s[s.index(after: i)..<dash]
            if encoded.isEmpty {
                out.append("&")
            } else {
                var b64 = encoded.replacingOccurrences(of: ",", with: "/")
                while b64.count % 4 != 0 { b64 += "=" }
                if let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf16BigEndian) {
                    out += text
                } else {
                    out += s[i...dash]
                }
            }
            i = s.index(after: dash)
        }
        return out
    }

    static func encode(_ s: String) -> String {
        var out = ""
        var pending: [Character] = []
        func flush() {
            guard !pending.isEmpty else { return }
            let data = String(pending).data(using: .utf16BigEndian) ?? Data()
            out += "&" + data.base64EncodedString().replacingOccurrences(of: "/", with: ",")
                .trimmingCharacters(in: CharacterSet(charactersIn: "=")) + "-"
            pending = []
        }
        for ch in s {
            if let ascii = ch.asciiValue, ascii >= 0x20, ascii <= 0x7E {
                flush()
                out += ch == "&" ? "&-" : String(ch)
            } else {
                pending.append(ch)
            }
        }
        flush()
        return out
    }
}
