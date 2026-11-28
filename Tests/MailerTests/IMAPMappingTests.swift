import XCTest
@testable import Mailer

final class IMAPMappingTests: XCTestCase {
    func testFoldersByAttributeThenName() {
        let folders = IMAPMapping.folders([
            IMAPMailbox(name: "INBOX", attributes: []),
            IMAPMailbox(name: "Sent Messages", attributes: ["\\sent"]),
            IMAPMailbox(name: "Papierkorb", attributes: ["\\trash"]),
            IMAPMailbox(name: "Junk", attributes: []),
            IMAPMailbox(name: "Drafts", attributes: ["\\haschildren"]),
            IMAPMailbox(name: "Archive", attributes: ["\\noselect"])
        ])
        XCTAssertEqual(folders, [.inbox: "INBOX", .sent: "Sent Messages", .trash: "Papierkorb", .spam: "Junk", .drafts: "Drafts"],
                       "an unselectable Archive is no Archive")
    }

    func testOneFolderPerMessage() {
        XCTAssertEqual(IMAPMapping.normalised(MailState(roles: [.archive])).roles, [.archive])
        XCTAssertEqual(IMAPMapping.normalised(MailState(roles: [])).roles, [.archive], "out of the Inbox is archived")
        XCTAssertEqual(IMAPMapping.normalised(MailState(roles: [.sent, .trash])).roles, [.trash])
        XCTAssertEqual(IMAPMapping.normalised(MailState(roles: [.sent, .archive])).roles, [.sent], "archiving sent mail leaves it in Sent")
        XCTAssertEqual(IMAPMapping.state(flags: ["\\seen", "\\flagged"], role: .inbox),
                       MailState(roles: [.inbox], isUnread: false, isFlagged: true, tags: []))
    }

    func testFlagChanges() {
        let unreadPinned = MailState(roles: [.inbox], isUnread: true, isFlagged: true)
        let read = MailState(roles: [.inbox], isUnread: false, isFlagged: false)
        XCTAssertEqual(IMAPMapping.flagChanges(from: unreadPinned, to: read).add, ["\\Seen"])
        XCTAssertEqual(IMAPMapping.flagChanges(from: unreadPinned, to: read).remove, ["\\Flagged"])
        XCTAssertTrue(IMAPMapping.flagChanges(from: read, to: read).add.isEmpty)
    }

    func testRemoteIDRoundTripWithAwkwardFolderNames() {
        for folder in ["INBOX", "Sent Messages", "Work/2026: Q4", "Entwürfe"] {
            let id = IMAPRemoteID(folder: folder, uidValidity: 7, uid: 42)
            XCTAssertEqual(IMAPRemoteID(encoded: id.encoded), id)
            XCTAssertTrue(id.encoded.hasPrefix(IMAPRemoteID.prefix(folder: folder, uidValidity: 7)))
        }
        XCTAssertNil(IMAPRemoteID(encoded: "gmail-id-123"))
    }

    func testConversationHeaders() {
        let headers = ["references": "<root@x> <b@x>", "in-reply-to": "<c@x>", "message-id": "<d@x>"]
        XCTAssertEqual(IMAPMapping.referencedMessageIDs(headers: headers), ["<c@x>", "<b@x>", "<root@x>"])
        XCTAssertEqual(IMAPMapping.rootThreadID(headers: headers, fallback: "f"), "<root@x>")
        XCTAssertEqual(IMAPMapping.rootThreadID(headers: ["message-id": "<d@x>"], fallback: "f"), "<d@x>")
        XCTAssertEqual(IMAPMapping.rootThreadID(headers: [:], fallback: "f"), "f")
    }

    func testSearchDate() {
        XCTAssertEqual(IMAPMapping.searchDate(Date(timeIntervalSince1970: 1_700_000_000)), "14-Nov-2023")
    }

    func testSyncStateRoundTrip() {
        var state = ICloudSyncState()
        state[.inbox] = .init(name: "INBOX", uidValidity: 1, uidNext: 30, highestModseq: 500, messages: 12)
        XCTAssertEqual(ICloudSyncState.decode(state.encoded), state)
        XCTAssertEqual(ICloudSyncState.decode(nil), ICloudSyncState())
    }

    func testSMTPUserNameIsAWholeAddress() {
        XCTAssertEqual(ICloudCredentials(username: "ana", password: "p").smtpUsername(account: "ana@me.com"), "ana@me.com")
        XCTAssertEqual(ICloudCredentials(username: "ana", password: "p").smtpUsername(account: "ana@ana.dev"), "ana@icloud.com")
        XCTAssertEqual(ICloudCredentials(username: "ana@icloud.com", password: "p").smtpUsername(account: "ana@ana.dev"), "ana@icloud.com")
    }
}

final class StoreFolderTests: XCTestCase {
    private func message(_ remoteID: String, messageID: String, thread: String) -> FetchedMessage {
        FetchedMessage(remoteID: remoteID, message: Message(
            id: "", account: "me@icloud.com", threadID: thread, date: Date(), fromName: "Ana", fromEmail: "ana@example.com",
            to: [], cc: [], replyTo: nil, subject: "Hi", snippet: "", bodyText: "", bodyHTML: nil,
            state: MailState(roles: [.inbox]), attachments: [], category: .people, verified: false,
            messageIDHeader: messageID, references: nil, listUnsubscribe: nil))
    }

    func testFolderListingRemapAndThreadLookup() throws {
        let store = Store(path: FileManager.default.temporaryDirectory.appendingPathComponent("mailer-test-\(UUID()).sqlite").path)
        let inbox1 = IMAPRemoteID(folder: "INBOX", uidValidity: 9, uid: 1).encoded
        let inbox2 = IMAPRemoteID(folder: "INBOX", uidValidity: 9, uid: 2).encoded
        let sent = IMAPRemoteID(folder: "Sent Messages", uidValidity: 4, uid: 1).encoded
        let saved = store.ingest([message(inbox1, messageID: "<a@x>", thread: "<a@x>"),
                                  message(inbox2, messageID: "<b@x>", thread: "<b@x>"),
                                  message(sent, messageID: "<c@x>", thread: "<a@x>")])

        XCTAssertEqual(Set(store.remoteIDs(account: "me@icloud.com", prefix: IMAPRemoteID.prefix(folder: "INBOX", uidValidity: 9)).keys),
                       [inbox1, inbox2])
        XCTAssertTrue(store.remoteIDs(account: "me@icloud.com", prefix: IMAPRemoteID.prefix(folder: "INBOX", uidValidity: 8)).isEmpty)

        let archived = IMAPRemoteID(folder: "Archive", uidValidity: 3, uid: 77).encoded
        store.remap(account: "me@icloud.com", from: inbox1, to: archived)
        XCTAssertEqual(store.localID(account: "me@icloud.com", remoteID: archived), saved[0].id, "a moved message keeps its local ID")
        XCTAssertNil(store.localID(account: "me@icloud.com", remoteID: inbox1))

        XCTAssertEqual(store.threadID(account: "me@icloud.com", messageIDs: ["<zzz@x>", "<c@x>"]), "<a@x>")
        XCTAssertNil(store.threadID(account: "me@icloud.com", messageIDs: ["<zzz@x>"]))
    }
}
