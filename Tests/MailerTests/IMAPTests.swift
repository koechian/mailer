import XCTest
import Network
@testable import Mailer

final class IMAPResponseTests: XCTestCase {
    private func data(_ s: String) -> Data { Data(s.utf8) }

    func testFetchWithFlagsDateModseqAndLiteral() throws {
        let response = data("* 12 FETCH (UID 345 FLAGS (\\Seen $MailFlagBit0) INTERNALDATE \"14-Nov-2023 22:13:20 +0000\" RFC822.SIZE 11 MODSEQ (98765) BODY[HEADER] {11}\r\nSubject: Hi)")
        let m = try XCTUnwrap(IMAPResponse.fetch(response))
        XCTAssertEqual(m.sequence, 12)
        XCTAssertEqual(m.uid, 345)
        XCTAssertEqual(m.flags, ["\\seen", "$mailflagbit0"])
        XCTAssertEqual(m.internalDate, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(m.size, 11)
        XCTAssertEqual(m.modseq, 98765)
        XCTAssertEqual(m.sections["BODY[HEADER]"], data("Subject: Hi"))
    }

    func testPartialOriginIsDroppedFromSectionName() throws {
        let m = try XCTUnwrap(IMAPResponse.fetch(data("* 1 FETCH (UID 2 BODY[2.MIME]<0> {4}\r\nabcd BODY[2] \"xy\")")))
        XCTAssertEqual(m.sections["BODY[2.MIME]"], data("abcd"))
        XCTAssertEqual(m.sections["BODY[2]"], data("xy"))
    }

    func testUnescapedQuoteInsideAQuotedString() throws {
        // iCloud has sent Message-IDs with bare quotes inside quoted strings.
        let values = try IMAPTokenizer.values(data(#"("<a"b@x.com>" NIL)"#))
        XCTAssertEqual(values, [.list([.string(data(#"<a"b@x.com>"#)), .none])])
    }

    func testOtherResponsesAreNotFetches() throws {
        XCTAssertNil(try IMAPResponse.fetch(data("* 3 EXISTS")))
        XCTAssertNil(try IMAPResponse.search(data("* 3 EXISTS")))
    }

    func testSearchWithAndWithoutModseq() throws {
        XCTAssertEqual(try IMAPResponse.search(data("* SEARCH 4 9 12")), [4, 9, 12])
        XCTAssertEqual(try IMAPResponse.search(data("* SEARCH 4 (MODSEQ 77)")), [4])
        XCTAssertEqual(try IMAPResponse.search(data("* SEARCH")), [])
    }

    func testListDecodesNamesAndAttributes() throws {
        let sent = try XCTUnwrap(IMAPResponse.list(data(#"* LIST (\HasNoChildren \Sent) "/" "Sent Messages""#)))
        XCTAssertEqual(sent.name, "Sent Messages")
        XCTAssertEqual(sent.attributes, ["\\hasnochildren", "\\sent"])
        let drafts = try XCTUnwrap(IMAPResponse.list(data(#"* LIST (\HasNoChildren) "/" Entw&APw-rfe"#)))
        XCTAssertEqual(drafts.name, "Entwürfe")
        XCTAssertFalse(try XCTUnwrap(IMAPResponse.list(data(#"* LIST (\Noselect) "/" "[Gmail]""#))).selectable)
    }

    func testSelectStatus() {
        var status = IMAPMailboxStatus()
        for line in ["* 172 EXISTS", "* OK [UIDVALIDITY 3857529045] UIDs valid", "* OK [UIDNEXT 4392] Predicted next UID",
                     "* OK [HIGHESTMODSEQ 715194045007]"] {
            IMAPResponse.apply(line, to: &status)
        }
        XCTAssertEqual(status, IMAPMailboxStatus(uidValidity: 3_857_529_045, uidNext: 4392, exists: 172, highestModseq: 715_194_045_007))
    }

    func testCopyUIDsAndUIDSets() {
        XCTAssertEqual(IMAPResponse.copyUIDs("OK [COPYUID 38505 304,319:320 3956:3958] Done"), [304: 3956, 319: 3957, 320: 3958])
        XCTAssertEqual(IMAPResponse.copyUIDs("OK Done"), [:])
        XCTAssertEqual(UIDSet.format([7, 1, 3, 2, 9, 8]), "1:3,7:9")
        XCTAssertEqual(UIDSet.expand("1:3,7"), [1, 2, 3, 7])
    }

    func testCapabilities() {
        XCTAssertEqual(IMAPResponse.capabilities("* CAPABILITY IMAP4rev1 IDLE condstore"), ["IMAP4REV1", "IDLE", "CONDSTORE"])
        XCTAssertEqual(IMAPResponse.capabilities("OK [CAPABILITY IMAP4rev1 UIDPLUS] Logged in"), ["IMAP4REV1", "UIDPLUS"])
        XCTAssertNil(IMAPResponse.capabilities("* OK ready"))
    }

    func testModifiedUTF7RoundTrip() {
        for name in ["INBOX", "Entwürfe", "Ящик", "A&B", "日本語 folder"] {
            XCTAssertEqual(ModifiedUTF7.decode(ModifiedUTF7.encode(name)), name)
        }
        XCTAssertEqual(ModifiedUTF7.encode("A&B"), "A&-B")
    }
}

/// The client against a scripted local server, for the parts that only show
/// on a real connection: tags, literals split across reads, continuations.
final class IMAPClientTests: XCTestCase {

    /// Answers each command line with the reply its handler gives, `*TAG*`
    /// replaced by the command's tag.
    private final class ScriptedServer: @unchecked Sendable {
        let listener: NWListener
        let handler: @Sendable (String) -> String
        private(set) var received: [String] = []
        private let lock = NSLock()

        init(greeting: String, handler: @escaping @Sendable (String) -> String) throws {
            listener = try NWListener(using: .tcp, on: .any)
            self.handler = handler
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                connection.send(content: Data(greeting.utf8), completion: .idempotent)
                self?.read(connection, pending: Data())
            }
        }

        func start() async throws -> UInt16 {
            let ready = AsyncStream<UInt16> { continuation in
                listener.stateUpdateHandler = { [listener] state in
                    if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port); continuation.finish() }
                }
            }
            listener.start(queue: .global())
            for await port in ready { return port }
            throw IMAPError.notConnected
        }

        var lines: [String] { lock.lock(); defer { lock.unlock() }; return received }

        private func read(_ connection: NWConnection, pending: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, _ in
                guard let self else { return }
                var buffer = pending + (data ?? Data())
                while let r = buffer.firstRange(of: Data("\r\n".utf8)) {
                    let line = String(decoding: buffer[buffer.startIndex..<r.lowerBound], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                    lock.lock(); received.append(line); lock.unlock()
                    let tag = line.split(separator: " ").first.map(String.init) ?? ""
                    let reply = handler(line).replacingOccurrences(of: "*TAG*", with: tag)
                    if !reply.isEmpty { connection.send(content: Data(reply.utf8), completion: .idempotent) }
                }
                if !done { read(connection, pending: buffer) }
            }
        }
    }

    func testSignInSelectFetchAndAppend() async throws {
        let body = "Subject: Hi\r\n\r\nHello there"
        let server = try ScriptedServer(greeting: "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=PLAIN] ready\r\n") { line in
            let command = line.split(separator: " ").dropFirst().joined(separator: " ")
            switch true {
            case command.hasPrefix("AUTHENTICATE PLAIN"):
                return "*TAG* OK Logged in\r\n"
            case command == "CAPABILITY":
                return "* CAPABILITY IMAP4rev1 IDLE CONDSTORE UIDPLUS\r\n*TAG* OK done\r\n"
            case command.hasPrefix("SELECT"):
                return "* 2 EXISTS\r\n* OK [UIDVALIDITY 9] ok\r\n* OK [UIDNEXT 31] ok\r\n* OK [HIGHESTMODSEQ 500] ok\r\n*TAG* OK [READ-WRITE] done\r\n"
            case command.hasPrefix("UID SEARCH"):
                return "*TAG* OK no matches\r\n"   // iCloud leaves out "* SEARCH" when empty
            case command.hasPrefix("UID FETCH"):
                return "* 1 FETCH (UID 30 FLAGS (\\Seen) BODY[] {\(body.utf8.count)}\r\n\(body))\r\n* 2 FETCH (UID 31 FLAGS (\r\n*TAG* OK done\r\n"
            case command.hasPrefix("APPEND"):
                return "+ go ahead\r\n"
            case line == "Subject: sent":
                // iCloud asks to continue once more after an APPEND literal.
                return "+ more\r\n"
            case line == "":
                return "A6 OK [APPENDUID 9 32] saved\r\n"
            default:
                return "*TAG* BAD unknown\r\n"
            }
        }
        let port = try await server.start()
        let client = IMAPClient(host: "127.0.0.1", port: port, email: "me@icloud.com", useTLS: false)
        try await client.connect()
        try await client.login(username: "me", password: "abcd-efgh-ijkl-mnop")
        let capabilities = await client.capabilities
        XCTAssertTrue(capabilities.contains("CONDSTORE"), "capabilities are asked for again after sign-in")

        let status = try await client.select("INBOX")
        XCTAssertEqual(status, IMAPMailboxStatus(uidValidity: 9, uidNext: 31, exists: 2, highestModseq: 500))
        XCTAssertTrue(server.lines.contains { $0.hasSuffix("SELECT \"INBOX\" (CONDSTORE)") })

        let none = try await client.searchUIDs("ALL")
        XCTAssertEqual(none, [])

        let fetched = try await client.fetch([30, 31], items: "UID FLAGS BODY.PEEK[]")
        XCTAssertEqual(fetched.map(\.uid), [30], "the unreadable second response is skipped, not fatal")
        XCTAssertEqual(fetched.first?.sections["BODY[]"], Data(body.utf8))
        XCTAssertTrue(server.lines.contains { $0.hasSuffix("UID FETCH 30:31 (UID FLAGS BODY.PEEK[])") })

        try await client.append(Data("Subject: sent".utf8), to: "Sent Messages", flags: ["\\Seen"])
        XCTAssertTrue(server.lines.contains { $0.hasSuffix("APPEND \"Sent Messages\" (\\Seen) {13}") })
        await client.disconnect()
        server.listener.cancel()
    }

    func testRejectedPasswordIsAnAuthenticationFailure() async throws {
        let server = try ScriptedServer(greeting: "* OK ready\r\n") { _ in
            "*TAG* NO [AUTHENTICATIONFAILED] Authentication Failed\r\n* BYE\r\n"
        }
        let port = try await server.start()
        let client = IMAPClient(host: "127.0.0.1", port: port, email: "me@icloud.com", useTLS: false)
        try await client.connect()
        do {
            try await client.login(username: "me", password: "wrong")
            XCTFail("expected a failure")
        } catch IMAPError.authFailed(let message) {
            XCTAssertTrue(message.contains("AUTHENTICATIONFAILED"))
        }
        await client.disconnect()
        server.listener.cancel()
    }
}
