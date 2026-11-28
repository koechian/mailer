import XCTest
@testable import Mailer

final class SMTPTests: XCTestCase {
    func testDotStuffingAndLineEndings() {
        let stuffed = SMTPClient.dotStuffed(Data(".starts\nmiddle\n.dot line\r\nend\r\n".utf8))
        XCTAssertEqual(String(decoding: stuffed, as: UTF8.self), "..starts\r\nmiddle\r\n..dot line\r\nend")
    }

    func testSendsEnvelopeAndMessage() async throws {
        let state = SMTPState()
        let server = try ScriptedServer(greeting: "220 smtp.test ESMTP\r\n") { line in
            if state.inData {
                if line == "." { state.inData = false; return "250 2.0.0 queued\r\n" }
                state.body.append(line)
                return ""
            }
            switch true {
            case line.hasPrefix("EHLO"): return "250-smtp.test\r\n250-SIZE 28319744\r\n250 AUTH PLAIN LOGIN\r\n"
            case line.hasPrefix("AUTH PLAIN"):
                let decoded = Data(base64Encoded: String(line.dropFirst("AUTH PLAIN ".count))).map { String(decoding: $0, as: UTF8.self) }
                return decoded == "\u{0}me@icloud.com\u{0}abcd-efgh-ijkl-mnop" ? "235 2.7.0 ok\r\n" : "535 5.7.8 bad\r\n"
            case line.hasPrefix("MAIL FROM"), line.hasPrefix("RCPT TO"): return "250 ok\r\n"
            case line == "DATA": state.inData = true; return "354 go\r\n"
            case line == "QUIT": return "221 bye\r\n"
            default: return "500 unknown\r\n"
            }
        }
        let port = try await server.start()
        let client = SMTPClient(host: "127.0.0.1", port: Int(port), username: "me@icloud.com",
                                password: "abcd-efgh-ijkl-mnop", requireTLS: false)
        try await client.send(Data("Subject: Hi\r\n\r\n.hidden\r\nbye".utf8), from: "me@icloud.com", to: ["ana@example.com", "bo@example.com"])

        XCTAssertTrue(server.lines.contains("MAIL FROM:<me@icloud.com> SIZE=27"))
        XCTAssertEqual(server.lines.filter { $0.hasPrefix("RCPT TO") }, ["RCPT TO:<ana@example.com>", "RCPT TO:<bo@example.com>"])
        XCTAssertEqual(state.body, ["Subject: Hi", "", "..hidden", "bye"])
        server.listener.cancel()
    }

    func testRefusesToSendThePasswordUnencrypted() async throws {
        let server = try ScriptedServer(greeting: "220 smtp.test\r\n") { line in
            line.hasPrefix("EHLO") ? "250 smtp.test\r\n" : "500 no\r\n"
        }
        let port = try await server.start()
        let client = SMTPClient(host: "127.0.0.1", port: Int(port), username: "u", password: "p")
        do {
            try await client.send(Data("x".utf8), from: "u@x.com", to: ["v@x.com"])
            XCTFail("expected a refusal")
        } catch SMTPError.connectionFailed {}
        XCTAssertFalse(server.lines.contains { $0.hasPrefix("AUTH") })
        server.listener.cancel()
    }

    func testWrongPasswordIsAnAuthenticationFailure() async throws {
        let server = try ScriptedServer(greeting: "220 smtp.test\r\n") { line in
            line.hasPrefix("EHLO") ? "250 smtp.test\r\n" : "535 5.7.8 Authentication credentials invalid\r\n"
        }
        let port = try await server.start()
        let client = SMTPClient(host: "127.0.0.1", port: Int(port), username: "u", password: "p", requireTLS: false)
        do {
            try await client.send(Data("x".utf8), from: "u@x.com", to: ["v@x.com"])
            XCTFail("expected a failure")
        } catch SMTPError.authFailed(let message) {
            XCTAssertTrue(message.hasPrefix("535"))
        }
        server.listener.cancel()
    }

    func testOutgoingMailCarriesItsOwnMessageID() throws {
        let draft = Draft(account: "me@icloud.com", from: SendAs(email: "me@icloud.com", name: "Me", isDefault: true),
                          to: "ana@example.com", subject: "Hi", body: "Hello")
        let headers = MIMEParser.headerMap(MIMEParser.parse(try draft.mime()).headers)
        XCTAssertEqual(headers["message-id"], draft.messageID)
        XCTAssertTrue(draft.messageID.hasSuffix("@icloud.com>"))
    }
}

private final class SMTPState: @unchecked Sendable {
    var inData = false
    var body: [String] = []
}
