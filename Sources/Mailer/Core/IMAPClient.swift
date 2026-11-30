import Foundation
import Network

// Started from OpenOTP's IMAPClient (MIT, © 2026 jeninh — see
// Sources/OTPCore/LICENSE-OpenOTP.txt). Gmail uses it only for IDLE, signed
// in with the account's Google token (SASL XOAUTH2); iCloud uses it for all
// of its mail, signed in with an app-specific password (SASL PLAIN).

enum IMAPError: Error, LocalizedError {
    case connectionFailed(String)
    case commandFailed(String)
    case authFailed(String)
    case notConnected

    var errorDescription: String? {
        switch self {
        case .connectionFailed(let m): return "Couldn't connect: \(m)"
        case .commandFailed(let m): return m
        case .authFailed(let m): return "Sign-in failed: \(m)"
        case .notConnected: return "Not connected."
        }
    }
}

/// One IMAP connection. Commands run one at a time: a call made while
/// another is waiting for the server queues behind it, so the connection's
/// conversation never interleaves.
actor IMAPClient {
    private let host: String
    private let port: UInt16
    private let email: String
    /// Plain TCP only for the tests' local server; every real server is TLS.
    private let useTLS: Bool

    private var connection: NWConnection?
    private var buffer = Data()
    private var tagCounter = 0
    private let queue = DispatchQueue(label: "mailer.imap")

    /// Whether the server accepted IDLE (RFC 2177). Flipped to false the first
    /// time a server refuses it, so the source falls back to interval polling.
    private(set) var idleSupported = true
    private var idleDoneSent = false
    /// What the server said it can do, uppercased; refreshed after sign-in,
    /// since servers (iCloud among them) list most extensions only then.
    private(set) var capabilities: Set<String> = []

    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The mailbox SELECT last opened, if it is still open.
    private(set) var selectedMailbox: String?

    init(host: String = "imap.gmail.com", port: UInt16 = 993, email: String, useTLS: Bool = true) {
        self.host = host
        self.port = port
        self.email = email
        self.useTLS = useTLS
    }

    var isConnected: Bool { connection != nil }

    func connect() async throws {
        let params = useTLS ? NWParameters(tls: NWProtocolTLS.Options()) : .tcp
        let conn = NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: params)
        self.connection = conn

        let box = ResumeBox()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    box.resume { cont.resume() }
                case .failed(let e):
                    box.resume { cont.resume(throwing: IMAPError.connectionFailed(e.localizedDescription)) }
                case .waiting(let e):
                    box.resume { conn.cancel(); cont.resume(throwing: IMAPError.connectionFailed(e.localizedDescription)) }
                case .cancelled:
                    box.resume { cont.resume(throwing: IMAPError.connectionFailed("cancelled")) }
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 12) {
                box.resume { conn.cancel(); cont.resume(throwing: IMAPError.connectionFailed("timed out — check the server address")) }
            }
        }
        conn.stateUpdateHandler = nil
        let greeting = String(decoding: try await readResponse(), as: UTF8.self)
        capabilities = IMAPResponse.capabilities(greeting) ?? []
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        buffer.removeAll()
    }

    // MARK: Signing in

    /// SASL XOAUTH2 with the account's Google access token. A NO/BAD here is an
    /// authentication failure (expired or revoked), kept apart from a network
    /// hiccup so the watcher refreshes the token instead of hammering.
    func authenticate(accessToken: String) async throws {
        let sasl = Data("user=\(email)\u{01}auth=Bearer \(accessToken)\u{01}\u{01}".utf8).base64EncodedString()
        try await signIn("AUTHENTICATE XOAUTH2 \(sasl)")
    }

    /// SASL PLAIN (RFC 4616) with a password, sent in the first message
    /// (SASL-IR). iCloud answers a wrong, mistyped or revoked password the
    /// same way, `NO [AUTHENTICATIONFAILED]`, then closes the connection.
    func login(username: String, password: String) async throws {
        let sasl = Data("\u{0}\(username)\u{0}\(password)".utf8).base64EncodedString()
        try await signIn("AUTHENTICATE PLAIN \(sasl)")
    }

    private func signIn(_ command: String) async throws {
        do {
            let result = try await execute(command, timeout: 30)
            if let listed = IMAPResponse.capabilities(result.status) ?? result.untagged.lazy.compactMap({
                IMAPResponse.capabilities(String(decoding: $0, as: UTF8.self))
            }).first {
                capabilities = listed
            } else {
                try await refreshCapabilities()
            }
        } catch IMAPError.commandFailed(let m) {
            throw IMAPError.authFailed(m)
        }
    }

    func refreshCapabilities() async throws {
        let result = try await execute("CAPABILITY")
        for line in result.untagged {
            if let listed = IMAPResponse.capabilities(String(decoding: line, as: UTF8.self)) { capabilities = listed }
        }
    }

    // MARK: Mailboxes

    /// Every mailbox, with its attributes (`\sent`, `\trash`, `\noselect`…),
    /// names decoded from modified UTF-7.
    func listMailboxes() async throws -> [IMAPMailbox] {
        let result = try await execute(#"LIST "" "*""#)
        return result.untagged.compactMap { try? IMAPResponse.list($0) }
    }

    /// Opens a mailbox, with CONDSTORE when the server has it so that
    /// `HIGHESTMODSEQ` comes back.
    @discardableResult
    func select(_ mailbox: String) async throws -> IMAPMailboxStatus {
        let condstore = capabilities.contains("CONDSTORE")
        selectedMailbox = nil
        let result = try await execute("SELECT \(Self.mailboxName(mailbox))\(condstore ? " (CONDSTORE)" : "")")
        selectedMailbox = mailbox
        var status = IMAPMailboxStatus()
        for line in result.untagged { IMAPResponse.apply(String(decoding: line, as: UTF8.self), to: &status) }
        return status
    }

    /// A mailbox's counters without opening it. Asks for HIGHESTMODSEQ only
    /// when the server has CONDSTORE: iCloud answers an item it does not
    /// know with `BAD Parse Error`.
    func status(_ mailbox: String) async throws -> IMAPMailboxStatus {
        let items = "MESSAGES UIDNEXT UIDVALIDITY" + (capabilities.contains("CONDSTORE") ? " HIGHESTMODSEQ" : "")
        let result = try await execute("STATUS \(Self.mailboxName(mailbox)) (\(items))")
        guard let status = result.untagged.lazy.compactMap({ try? IMAPResponse.status($0) }).first else {
            throw IMAPError.commandFailed("no STATUS for \(mailbox)")
        }
        return status
    }

    /// Closes the open mailbox without expunging anything (RFC 3691). A
    /// server may answer STATUS for the mailbox that is open from what it
    /// had when it was opened, so a connection kept between syncs leaves
    /// none open.
    func unselect() async throws {
        guard selectedMailbox != nil, capabilities.contains("UNSELECT") else { return }
        try await execute("UNSELECT")
        selectedMailbox = nil
    }

    func create(_ mailbox: String) async throws {
        try await execute("CREATE \(Self.mailboxName(mailbox))")
    }

    func selectInboxUIDNext() async throws -> UInt32 {
        try await select("INBOX").uidNext
    }

    // MARK: Messages

    /// UIDs in the open mailbox matching `criteria` (`ALL`, `SINCE 1-Nov-2026`).
    /// iCloud leaves out the untagged SEARCH line when nothing matches.
    func searchUIDs(_ criteria: String) async throws -> [UInt32] {
        let result = try await execute("UID SEARCH \(criteria)")
        return result.untagged.compactMap { try? IMAPResponse.search($0) }.flatMap { $0 }
    }

    func searchUIDs(fromUID: UInt32) async throws -> [UInt32] {
        try await searchUIDs("UID \(fromUID):*").filter { $0 >= fromUID }
    }

    /// FETCH for a set of UIDs. `items` is the list inside the parentheses
    /// (`UID FLAGS BODY.PEEK[]`); `changedSince` adds CONDSTORE's
    /// CHANGEDSINCE. A response that cannot be read is skipped and logged
    /// rather than failing the rest: iCloud occasionally sends malformed
    /// ones.
    func fetch(_ uids: [UInt32], items: String, changedSince: UInt64? = nil, timeout: TimeInterval = 120) async throws -> [IMAPFetchedMessage] {
        guard !uids.isEmpty else { return [] }
        return try await fetch(set: UIDSet.format(uids), items: items, changedSince: changedSince, timeout: timeout)
    }

    /// FETCH for a UID set written out (`1:*`).
    func fetch(set: String, items: String, changedSince: UInt64? = nil, timeout: TimeInterval = 120) async throws -> [IMAPFetchedMessage] {
        let modifier = changedSince.map { " (CHANGEDSINCE \($0))" } ?? ""
        let result = try await execute("UID FETCH \(set) (\(items))\(modifier)", timeout: timeout)
        var out: [IMAPFetchedMessage] = []
        for response in result.untagged {
            do {
                if let m = try IMAPResponse.fetch(response), m.uid != nil { out.append(m) }
            } catch {
                Log.warning("imap \(host): skipped an unreadable FETCH response — \(error)")
            }
        }
        return out
    }

    func fetchRaw(uid: UInt32) async throws -> Data? {
        try await fetch([uid], items: "UID BODY.PEEK[]").first?.sections["BODY[]"]
    }

    /// Adds or removes flags (`\Seen`, `\Flagged`, `\Deleted`) without
    /// asking for the new flags back.
    func store(_ uids: [UInt32], add: Bool, flags: [String]) async throws {
        guard !uids.isEmpty, !flags.isEmpty else { return }
        try await execute("UID STORE \(UIDSet.format(uids)) \(add ? "+" : "-")FLAGS.SILENT (\(flags.joined(separator: " ")))")
    }

    /// Copies messages to another mailbox. Returns where they went when the
    /// server reports it (UIDPLUS's COPYUID).
    func copy(_ uids: [UInt32], to mailbox: String) async throws -> IMAPCopiedUIDs? {
        guard !uids.isEmpty else { return nil }
        let result = try await execute("UID COPY \(UIDSet.format(uids)) \(Self.mailboxName(mailbox))")
        return IMAPResponse.copyUIDs(result.status)
    }

    /// Moves messages: MOVE where the server has it, otherwise copy, mark
    /// deleted and expunge just those (iCloud has no MOVE). Returns where
    /// they went when the server reports it.
    func move(_ uids: [UInt32], to mailbox: String) async throws -> IMAPCopiedUIDs? {
        guard !uids.isEmpty else { return nil }
        if capabilities.contains("MOVE") {
            let result = try await execute("UID MOVE \(UIDSet.format(uids)) \(Self.mailboxName(mailbox))")
            return result.untagged.lazy.compactMap { IMAPResponse.copyUIDs(String(decoding: $0, as: UTF8.self)) }.first
                ?? IMAPResponse.copyUIDs(result.status)
        }
        let moved = try await copy(uids, to: mailbox)
        try await store(uids, add: true, flags: ["\\Deleted"])
        try await expunge(uids)
        return moved
    }

    /// Removes deleted messages: only these UIDs where the server has
    /// UIDPLUS, otherwise every deleted message in the mailbox.
    func expunge(_ uids: [UInt32]) async throws {
        if capabilities.contains("UIDPLUS") {
            try await execute("UID EXPUNGE \(UIDSet.format(uids))")
        } else {
            try await execute("EXPUNGE")
        }
    }

    /// Saves a message into a mailbox (a sent copy into Sent, or a draft into Drafts).
    /// Returns the server's `[APPENDUID validity uid]` when reported (UIDPLUS).
    @discardableResult
    func append(_ message: Data, to mailbox: String, flags: [String]) async throws -> (uidValidity: UInt32, uid: UInt32)? {
        let result = try await execute("APPEND \(Self.mailboxName(mailbox)) (\(flags.joined(separator: " "))) {\(message.count)}",
                                       literal: message, timeout: 120)
        return IMAPResponse.appendUID(result.status)
    }

    func noop() async throws {
        try await execute("NOOP")
    }

    // MARK: IDLE

    /// RFC 2177 IDLE. Enters IDLE and blocks until the server reports mailbox
    /// activity (an untagged EXISTS/RECENT/EXPUNGE) or `maxSeconds` elapses,
    /// then sends DONE and returns once the IDLE command completes. The caller
    /// re-runs its sync afterward to fetch whatever arrived.
    ///
    /// If the server refuses IDLE (a tagged reply instead of the `+` idling
    /// continuation), `idleSupported` is set false and the call returns at once
    /// so the source can fall back to interval polling.
    func idle(maxSeconds: TimeInterval) async throws {
        await acquire()
        defer { release() }
        guard connection != nil else { throw IMAPError.notConnected }
        let tag = nextTag()
        idleDoneSent = false
        try await send("\(tag) IDLE\r\n")

        // Wait for the "+ idling" continuation before we're allowed to DONE.
        while true {
            let line = String(decoding: try await readResponse(), as: UTF8.self)
            if line.hasPrefix("+") { break }
            if line.hasPrefix("\(tag) ") { idleSupported = false; return }
            // ignore stray untagged status lines before the continuation
        }

        // Force DONE after the timeout: servers drop IDLE after ~30 min, and a
        // periodic wake also lets us notice a silently-dropped connection.
        let timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(maxSeconds * 1_000_000_000))
            await self?.sendDoneOnce()
        }
        defer { timeout.cancel() }

        while true {
            let line = String(decoding: try await readResponse(), as: UTF8.self)
            if line.hasPrefix("\(tag) ") { break }          // IDLE completed
            if line.hasPrefix("* ") {
                let up = line.uppercased()
                if up.contains(" EXISTS") || up.contains(" RECENT") || up.contains(" EXPUNGE") || up.contains(" FETCH") {
                    await sendDoneOnce()                     // new activity → leave IDLE now
                }
            }
        }
    }

    /// Send DONE exactly once per IDLE (the timeout task and an EXISTS push can
    /// both race to end the same IDLE).
    private func sendDoneOnce() async {
        guard !idleDoneSent, connection != nil else { return }
        idleDoneSent = true
        try? await send("DONE\r\n")
    }

    // MARK: Command plumbing

    struct Result: Sendable {
        /// Each untagged response, literals included.
        var untagged: [Data]
        /// The tagged completion line, without the tag.
        var status: String
    }

    /// Sends one command and collects its untagged responses until the
    /// tagged completion. A `NO` or `BAD` throws `commandFailed`. With a
    /// `literal`, the command must end in `{n}`: the literal is sent once the
    /// server says to continue. Past `timeout` the connection is closed,
    /// which ends the wait with an error; a server that stops answering
    /// would otherwise hold the connection forever.
    @discardableResult
    func execute(_ command: String, literal: Data? = nil, timeout: TimeInterval = 60) async throws -> Result {
        await acquire()
        defer { release() }
        guard connection != nil else { throw IMAPError.notConnected }
        let watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.disconnect()
        }
        defer { watchdog.cancel() }

        let tag = nextTag()
        try await send("\(tag) \(command)\r\n")
        var pendingLiteral = literal
        var untagged: [Data] = []
        while true {
            let response = try await readResponse()
            if response.first == UInt8(ascii: "+") {
                if let data = pendingLiteral {
                    pendingLiteral = nil
                    try await send(data + Data("\r\n".utf8))
                } else {
                    // A failed XOAUTH2 answers with a "+ <error>" challenge and
                    // waits for an empty reply before the tagged NO; iCloud
                    // also asks to continue once more after an APPEND literal.
                    try await send("\r\n")
                }
                continue
            }
            if response.starts(with: Data("\(tag) ".utf8)) {
                let status = String(decoding: response.dropFirst(tag.count + 1), as: UTF8.self)
                if status.uppercased().hasPrefix("OK") { return Result(untagged: untagged, status: status) }
                throw IMAPError.commandFailed(status)
            }
            untagged.append(response)
        }
    }

    private func acquire() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    private func nextTag() -> String {
        tagCounter += 1
        return "A\(tagCounter)"
    }

    /// A mailbox name as a quoted string in modified UTF-7.
    static func mailboxName(_ name: String) -> String {
        quoted(ModifiedUTF7.encode(name))
    }

    /// Text as an IMAP quoted string.
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func literalSize(_ line: Data) -> Int? {
        guard line.last == UInt8(ascii: "}"), let open = line.lastIndex(of: UInt8(ascii: "{")) else { return nil }
        let digits = line[line.index(after: open)..<line.index(before: line.endIndex)].filter { $0 != UInt8(ascii: "+") }
        return Int(String(decoding: digits, as: UTF8.self))
    }

    private func send(_ s: String) async throws { try await send(Data(s.utf8)) }

    private func send(_ data: Data) async throws {
        guard let conn = connection else { throw IMAPError.notConnected }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// One whole response: its line, and for each `{n}` that ends a line, the
    /// literal's bytes and the line that continues after it. The CRLF after
    /// each `{n}` is kept so the tokenizer can read the literal in place.
    private func readResponse() async throws -> Data {
        var out = Data()
        while true {
            let line = try await readLine()
            out.append(line)
            guard let size = Self.literalSize(line) else { return out }
            out.append(contentsOf: [0x0D, 0x0A])
            out.append(try await readBytes(size))
        }
    }

    private func readLine() async throws -> Data {
        while true {
            if let r = buffer.firstRange(of: Data([0x0D, 0x0A])) {
                let line = buffer.subdata(in: buffer.startIndex..<r.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return line
            }
            try await fill()
        }
    }

    private func readBytes(_ n: Int) async throws -> Data {
        while buffer.count < n { try await fill() }
        let out = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + n))
        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + n))
        return out
    }

    private func fill() async throws {
        guard let conn = connection else { throw IMAPError.notConnected }
        let chunk: Data = try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, error in
                if let error { cont.resume(throwing: error); return }
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if isComplete { cont.resume(throwing: IMAPError.connectionFailed("closed")); return }
                cont.resume(returning: Data())
            }
        }
        buffer.append(chunk)
    }
}

private final class ResumeBox: @unchecked Sendable {
    private var done = false
    private let lock = NSLock()
    func resume(_ body: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        body()
    }
}
