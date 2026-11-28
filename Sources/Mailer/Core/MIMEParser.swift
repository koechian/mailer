import Foundation

/// One part of an RFC 5322 / MIME message: its headers and either decoded
/// content (a leaf) or child parts (a multipart).
struct MIMEPart: Sendable {
    /// Header fields in the order they appear, unfolded, values undecoded.
    var headers: [(name: String, value: String)]
    /// `type/subtype`, lowercased; `text/plain` when the part names none.
    var contentType: String
    /// Content-Type parameters (charset, boundary, name), keys lowercased.
    var parameters: [String: String]
    /// `attachment` or `inline`, lowercased, when the part says.
    var disposition: String?
    var dispositionParameters: [String: String]
    /// The IMAP section number (RFC 3501 §6.4.5): "1" for a single-part
    /// message, "1", "2", "2.1" … for the parts of a multipart one. An IMAP
    /// provider fetches an attachment by this number.
    var section: String
    /// The content with its transfer encoding (base64, quoted-printable)
    /// undone; empty for a multipart.
    var body: Data
    var parts: [MIMEPart]

    /// The first value of a header, by case-insensitive name.
    func header(_ name: String) -> String? {
        let name = name.lowercased()
        return headers.first { $0.name.lowercased() == name }?.value
    }

    var isMultipart: Bool { contentType.hasPrefix("multipart/") }

    /// The file name the sender gave, from Content-Disposition or the older
    /// Content-Type `name`, with RFC 2047 encoded words decoded.
    var filename: String? {
        let raw = dispositionParameters["filename"] ?? parameters["name"]
        return raw.map(MessageParser.decodeEncodedWords).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A text part's content as a string, in the part's charset.
    var text: String { MIMEParser.decode(body, charset: parameters["charset"]) }

    /// The leaf part with this IMAP section number, if there is one.
    func part(section: String) -> MIMEPart? {
        if !isMultipart, self.section == section { return self }
        for child in parts {
            if let found = child.part(section: section) { return found }
        }
        return nil
    }
}

/// Reads raw messages as IMAP and Microsoft Graph's `$value` deliver them.
///
/// Lenient by design: real mail breaks the rules (bare LF line endings,
/// unquoted parameters, a missing closing boundary, base64 without padding),
/// and a message that cannot be fully understood is still shown as well as
/// it can be rather than dropped.
enum MIMEParser {

    static func parse(_ data: Data) -> MIMEPart {
        parsePart(data, section: "")
    }

    /// Header fields of a message or header block, unfolded, as a dictionary
    /// keyed by lowercased name. The first occurrence wins, so `received` is
    /// the newest Received: line.
    static func headerMap(_ fields: [(name: String, value: String)]) -> [String: String] {
        Dictionary(fields.map { ($0.name.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Parts

    private static func parsePart(_ data: Data, section: String) -> MIMEPart {
        let (headerData, bodyData) = splitHeader(data)
        let headers = parseHeaders(headerData)
        let map = headerMap(headers)
        let (type, parameters) = parseParameterized(map["content-type"] ?? "text/plain")
        let contentType = type.isEmpty || !type.contains("/") ? "text/plain" : type
        let disposition = map["content-disposition"].map(parseParameterized)

        var part = MIMEPart(headers: headers, contentType: contentType, parameters: parameters,
                            disposition: disposition.map(\.value).flatMap { $0.isEmpty ? nil : $0 },
                            dispositionParameters: disposition?.parameters ?? [:],
                            section: section.isEmpty ? "1" : section, body: Data(), parts: [])
        if contentType.hasPrefix("multipart/"), let boundary = parameters["boundary"], !boundary.isEmpty {
            let bodies = splitMultipart(bodyData, boundary: boundary)
            part.parts = bodies.enumerated().map { index, body in
                parsePart(body, section: section.isEmpty ? "\(index + 1)" : "\(section).\(index + 1)")
            }
            // A multipart's own section is its children's prefix; at the top
            // level that prefix is empty.
            part.section = section
        } else {
            part.body = decodeTransfer(bodyData, encoding: map["content-transfer-encoding"])
        }
        return part
    }

    /// Splits at the first empty line. A message with no empty line is all
    /// header; one that starts with an empty line has no header.
    private static func splitHeader(_ data: Data) -> (Data, Data) {
        let crlf = data.range(of: Data("\r\n\r\n".utf8))
        let lf = data.range(of: Data("\n\n".utf8))
        let first = [crlf, lf].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
        if data.starts(with: Data("\r\n".utf8)) { return (Data(), data.dropFirst(2)) }
        if data.starts(with: Data("\n".utf8)) { return (Data(), data.dropFirst(1)) }
        guard let first else { return (data, Data()) }
        return (data[data.startIndex..<first.lowerBound], data[first.upperBound...])
    }

    private static func parseHeaders(_ data: Data) -> [(name: String, value: String)] {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var fields: [(name: String, value: String)] = []
        for line in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r\n" }) {
            let line = line.hasSuffix("\r") ? line.dropLast() : line
            if let first = line.first, first == " " || first == "\t", !fields.isEmpty {
                // A folded line continues the previous field.
                fields[fields.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.contains(" ") else { continue }
                fields.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        return fields
    }

    /// The bodies between `--boundary` lines. Text before the first one and
    /// after the closing `--boundary--` is ignored; a missing closing line
    /// ends the last part at the end of the data.
    private static func splitMultipart(_ data: Data, boundary: String) -> [Data] {
        let marker = Data("--\(boundary)".utf8)
        var delimiters: [(start: Data.Index, end: Data.Index, closing: Bool)] = []
        var searchFrom = data.startIndex
        while let found = data.range(of: marker, in: searchFrom..<data.endIndex) {
            searchFrom = found.upperBound
            let atLineStart = found.lowerBound == data.startIndex || data[data.index(before: found.lowerBound)] == 0x0A
            guard atLineStart else { continue }
            let closing = data[found.upperBound...].starts(with: Data("--".utf8))
            // The delimiter line runs to its line ending.
            let lineEnd = data[found.upperBound...].firstIndex(of: 0x0A).map { data.index(after: $0) } ?? data.endIndex
            // The line ending before a delimiter belongs to the delimiter.
            var start = found.lowerBound
            if start > data.startIndex, data[data.index(before: start)] == 0x0A {
                start = data.index(before: start)
                if start > data.startIndex, data[data.index(before: start)] == 0x0D { start = data.index(before: start) }
            }
            delimiters.append((start, lineEnd, closing))
            searchFrom = lineEnd
            if closing { break }
        }
        guard !delimiters.isEmpty else { return [] }
        var bodies: [Data] = []
        for (i, d) in delimiters.enumerated() where !d.closing {
            let end = i + 1 < delimiters.count ? delimiters[i + 1].start : data.endIndex
            bodies.append(d.end <= end ? data[d.end..<end] : Data())
        }
        return bodies
    }

    // MARK: Parameters

    /// `type/subtype; key=value; key="quoted value"` → the value, lowercased,
    /// and its parameters. RFC 2231 extended and continued parameters
    /// (`filename*=utf-8''%E2%82%AC.pdf`, `name*0=…; name*1=…`) are joined
    /// and decoded.
    static func parseParameterized(_ header: String) -> (value: String, parameters: [String: String]) {
        let pieces = splitOutsideQuotes(header, separator: ";")
        let value = (pieces.first ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        var plain: [String: String] = [:]
        // name → [(index, text, isEncoded)]
        var extended: [String: [(Int, String, Bool)]] = [:]
        for piece in pieces.dropFirst() {
            guard let eq = piece.firstIndex(of: "=") else { continue }
            var key = piece[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let raw = unquote(piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces))
            guard !key.isEmpty else { continue }
            guard key.contains("*") else { plain[key] = raw; continue }
            let encoded = key.hasSuffix("*")
            if encoded { key.removeLast() }
            let segments = key.split(separator: "*", maxSplits: 1)
            let name = String(segments[0])
            let index = segments.count > 1 ? Int(segments[1]) ?? 0 : 0
            extended[name, default: []].append((index, raw, encoded))
        }
        for (name, segments) in extended {
            let ordered = segments.sorted { $0.0 < $1.0 }
            var charset: String?
            var bytes = Data()
            for (position, segment) in ordered.enumerated() {
                var text = segment.1
                if segment.2 {
                    if position == 0 {
                        // charset'language'value
                        let quoteParts = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                        if quoteParts.count == 3 {
                            charset = String(quoteParts[0])
                            text = String(quoteParts[2])
                        }
                    }
                    bytes.append(percentDecoded(text))
                } else {
                    bytes.append(Data(text.utf8))
                }
            }
            plain[name] = decode(bytes, charset: charset)
        }
        return (value, plain)
    }

    private static func splitOutsideQuotes(_ s: String, separator: Character) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for ch in s {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\", quoted { current.append(ch); escaped = true; continue }
            if ch == "\"" { quoted.toggle() }
            if ch == separator, !quoted { out.append(current); current = "" } else { current.append(ch) }
        }
        out.append(current)
        return out
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") else { return s }
        var out = ""
        var escaped = false
        for ch in s.dropFirst().dropLast() {
            if escaped { out.append(ch); escaped = false }
            else if ch == "\\" { escaped = true }
            else { out.append(ch) }
        }
        return out
    }

    private static func percentDecoded(_ s: String) -> Data {
        var bytes: [UInt8] = []
        let utf8 = Array(s.utf8)
        var i = 0
        while i < utf8.count {
            if utf8[i] == UInt8(ascii: "%"), i + 2 < utf8.count,
               let v = UInt8(String(decoding: utf8[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                bytes.append(v)
                i += 3
            } else {
                bytes.append(utf8[i])
                i += 1
            }
        }
        return Data(bytes)
    }

    // MARK: Decoding

    static func decodeTransfer(_ data: Data, encoding: String?) -> Data {
        switch encoding?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "base64": return decodeBase64(data)
        case "quoted-printable": return decodeQuotedPrintable(data)
        default: return Data(data)
        }
    }

    private static func decodeBase64(_ data: Data) -> Data {
        var text = data.filter { !($0 == 0x0D || $0 == 0x0A || $0 == 0x20 || $0 == 0x09) }
        // Some senders leave out the padding.
        while text.count % 4 != 0 { text.append(UInt8(ascii: "=")) }
        return Data(base64Encoded: text, options: .ignoreUnknownCharacters) ?? Data()
    }

    private static func decodeQuotedPrintable(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: b - 0x30
            case 0x41...0x46: b - 0x41 + 10
            case 0x61...0x66: b - 0x61 + 10
            default: nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            guard b == UInt8(ascii: "=") else { out.append(b); i += 1; continue }
            // A soft line break: "=" at the end of a line joins it to the next.
            if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 2; continue }
            if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { i += 3; continue }
            if i + 2 < bytes.count, let high = hex(bytes[i + 1]), let low = hex(bytes[i + 2]) {
                out.append(high << 4 | low)
                i += 3
            } else {
                out.append(b)
                i += 1
            }
        }
        return Data(out)
    }

    /// Text in the named charset. Latin-1 is read as Windows-1252, its
    /// superset, as mail clients do; an unknown or wrong charset falls back
    /// to UTF-8, then Windows-1252, so something readable always comes out.
    static func decode(_ data: Data, charset: String?) -> String {
        if let charset = charset?.trimmingCharacters(in: .whitespaces).lowercased(), !charset.isEmpty {
            let name = ["iso-8859-1", "latin1", "us-ascii", "ascii"].contains(charset)
                ? (charset.contains("ascii") ? "utf-8" : "windows-1252") : charset
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: encoding) { return s }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }
}
