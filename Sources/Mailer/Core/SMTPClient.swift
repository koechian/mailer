import Foundation

enum SMTPError: Error, LocalizedError {
    case connectionFailed(String)
    case authFailed(String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): "Couldn't reach the mail server: \(m)"
        case .authFailed(let m): "The mail server refused the password: \(m)"
        case .rejected(let m): "The mail server refused the message: \(m)"
        }
    }
}

/// Sends one message over SMTP submission (RFC 6409): port 587, upgraded to
/// TLS with STARTTLS before the password is sent, then SASL PLAIN. iCloud's
/// only route for outgoing mail; its port 465 does not answer.
///
/// `URLSessionStreamTask`, not Network.framework: an `NWConnection` cannot
/// switch to TLS part-way through, and STARTTLS needs exactly that.
struct SMTPClient {
    var host: String
    var port = 587
    var username: String
    var password: String
    /// Plain text throughout, for the tests' local server only. A real
    /// server that does not offer STARTTLS is refused before the password
    /// is sent.
    var requireTLS = true

    /// Sends `message` (RFC 5322, CRLF line endings) from `from` to every
    /// address in `recipients`.
    func send(_ message: Data, from: String, to recipients: [String]) async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let connection = Connection(task: session.streamTask(withHostName: host, port: port))
        connection.task.resume()
        defer { connection.task.cancel() }
        let extensions = try await signIn(connection)

        let size = extensions.contains("SIZE") ? " SIZE=\(message.count)" : ""
        try await connection.command("MAIL FROM:<\(from)>\(size)", expect: 250)
        for address in recipients {
            try await connection.command("RCPT TO:<\(address)>", expect: 250, 251)
        }
        try await connection.command("DATA", expect: 354)
        try await connection.write(Self.dotStuffed(message) + Data("\r\n.\r\n".utf8))
        try await connection.expect(250)
        _ = try? await connection.command("QUIT", expect: 221)
    }

    /// Signs in and leaves without sending anything: whether the password
    /// works for sending as well as for reading.
    func checkSignIn() async throws {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let connection = Connection(task: session.streamTask(withHostName: host, port: port))
        connection.task.resume()
        defer { connection.task.cancel() }
        _ = try await signIn(connection)
        _ = try? await connection.command("QUIT", expect: 221)
    }

    /// Greeting, EHLO, STARTTLS and AUTH. Returns the extensions the server
    /// lists once encrypted.
    private func signIn(_ connection: Connection) async throws -> Set<String> {
        try await connection.expect(220)
        var extensions = try await connection.hello()
        if extensions.contains("STARTTLS") {
            try await connection.command("STARTTLS", expect: 220)
            connection.task.startSecureConnection()
            extensions = try await connection.hello()
        } else if requireTLS {
            throw SMTPError.connectionFailed("\(host) does not offer an encrypted connection")
        }

        let plain = Data("\u{0}\(username)\u{0}\(password)".utf8).base64EncodedString()
        do {
            try await connection.command("AUTH PLAIN \(plain)", expect: 235)
        } catch SMTPError.rejected(let m) {
            throw SMTPError.authFailed(m)
        }
        return extensions
    }

    /// A line that starts with "." gets a second one, so it cannot end the
    /// message early (RFC 5321 §4.5.2). The message is first given CRLF
    /// line endings throughout.
    static func dotStuffed(_ message: Data) -> Data {
        var text = String(decoding: message, as: UTF8.self)
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        if text.hasPrefix(".") { text = "." + text }
        text = text.replacingOccurrences(of: "\r\n.", with: "\r\n..")
        // By scalars: "\r\n" is a single Character, so removeLast(2) on the
        // string would take a letter with it.
        if text.hasSuffix("\r\n") { text.unicodeScalars.removeLast(2) }
        return Data(text.utf8)
    }

    /// The bare address in `Name <address>` or `address`.
    static func address(_ field: String) -> String {
        MessageParser.splitAddress(field).1.trimmingCharacters(in: .whitespaces)
    }

    private final class Connection: @unchecked Sendable {
        let task: URLSessionStreamTask
        private var buffer = Data()

        init(task: URLSessionStreamTask) { self.task = task }

        /// EHLO, returning the extensions the server lists, uppercased.
        func hello() async throws -> Set<String> {
            let lines = try await command("EHLO mailer.local", expect: 250)
            return Set(lines.dropFirst().compactMap { $0.split(separator: " ").first.map { $0.uppercased() } })
        }

        @discardableResult
        func command(_ text: String, expect codes: Int...) async throws -> [String] {
            try await write(Data((text + "\r\n").utf8))
            return try await expect(codes)
        }

        @discardableResult
        func expect(_ codes: Int...) async throws -> [String] { try await expect(codes) }

        /// One reply, which may run over several `250-` lines. Returns the
        /// text of each line after its code.
        func expect(_ codes: [Int]) async throws -> [String] {
            var lines: [String] = []
            while true {
                let line = try await readLine()
                guard line.count >= 3, let code = Int(line.prefix(3)) else {
                    throw SMTPError.connectionFailed("unexpected reply \"\(line.prefix(80))\"")
                }
                lines.append(String(line.dropFirst(4)))
                let more = line.count > 3 && line[line.index(line.startIndex, offsetBy: 3)] == "-"
                guard !more else { continue }
                guard codes.contains(code) else { throw SMTPError.rejected(line) }
                return lines
            }
        }

        func write(_ data: Data) async throws {
            try await task.write(data, timeout: 60)
        }

        private func readLine() async throws -> String {
            while true {
                if let r = buffer.firstRange(of: Data("\r\n".utf8)) {
                    let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                    return line
                }
                let (data, atEOF) = try await task.readData(ofMinLength: 1, maxLength: 65536, timeout: 60)
                if let data { buffer.append(data) }
                if atEOF, data?.isEmpty ?? true { throw SMTPError.connectionFailed("the server closed the connection") }
            }
        }
    }
}
