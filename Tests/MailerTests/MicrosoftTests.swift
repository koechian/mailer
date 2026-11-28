import XCTest
@testable import Mailer

final class MicrosoftTests: XCTestCase {
    func testDeltaPageDecodesChangesAndRemovals() throws {
        let json = """
        {"@odata.context":"x","value":[
          {"id":"AAA=","conversationId":"C1","parentFolderId":"INBOXID","receivedDateTime":"2026-11-28T09:15:00Z",
           "isRead":false,"flag":{"flagStatus":"flagged"},"categories":["Red category"],"inferenceClassification":"other"},
          {"id":"BBB=","@removed":{"reason":"deleted"}}
        ],"@odata.deltaLink":"https://graph.microsoft.com/v1.0/me/mailFolders/INBOXID/messages/delta?$deltatoken=abc"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let page = try decoder.decode(GraphAPI.Page<GraphAPI.MessageSummary>.self, from: Data(json.utf8))
        XCTAssertEqual(page.value.count, 2)
        XCTAssertNil(page.nextLink)
        XCTAssertTrue(page.deltaLink?.contains("deltatoken=abc") == true)
        let message = page.value[0]
        XCTAssertNil(message.removed)
        XCTAssertEqual(message.receivedDateTime, ISO8601DateFormatter().date(from: "2026-11-28T09:15:00Z"))
        XCTAssertEqual(MicrosoftProvider.state(message, role: .inbox),
                       MailState(roles: [.inbox], isUnread: true, isFlagged: true, tags: ["Red category"]))
        XCTAssertEqual(page.value[1].removed?.reason, "deleted")
    }

    func testSyncStateFindsRoleByFolderID() {
        var state = MicrosoftSyncState()
        state[.inbox] = .init(id: "INBOXID", deltaLink: nil)
        state[.archive] = .init(id: "ARCHIVEID", deltaLink: "link")
        XCTAssertEqual(state.role(ofFolder: "ARCHIVEID"), .archive)
        XCTAssertNil(state.role(ofFolder: "SOMEUSERFOLDER"))
        XCTAssertNil(state.role(ofFolder: nil))
        XCTAssertEqual(MicrosoftSyncState.decode(state.encoded), state)
    }

    func testPartBySection() {
        let raw = "Content-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nHi\r\n--b\r\n"
            + "Content-Type: application/pdf\r\nContent-Disposition: attachment; filename=a.pdf\r\nContent-Transfer-Encoding: base64\r\n\r\n"
            + "JVBERg==\r\n--b--\r\n"
        let root = MIMEParser.parse(Data(raw.utf8))
        XCTAssertEqual(root.part(section: "2")?.body, Data("%PDF".utf8))
        XCTAssertNil(root.part(section: "3"))
    }
}
