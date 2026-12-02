import XCTest
import SQLite3
@testable import Mailer

final class SearchTests: XCTestCase {

    private func temporaryPath() -> String {
        FileManager.default.temporaryDirectory.appendingPathComponent("mailer-search-test-\(UUID()).sqlite").path
    }

    private func makeMessage(
        _ id: String,
        labels: Set<String> = ["INBOX"],
        fromName: String = "Ian Koech",
        fromEmail: String = "ian.koech@savannahinformatics.com",
        to: [String] = [],
        cc: [String] = [],
        subject: String = "Subject",
        body: String = "",
        html: String? = nil,
        attachments: [Attachment] = [],
        minutesAgo: Double = 1
    ) -> FetchedMessage {
        FetchedMessage(remoteID: id, message: Message(
            id: "", account: "ian.koech@savannahinformatics.com", threadID: id,
            date: Date().addingTimeInterval(-minutesAgo * 60),
            fromName: fromName, fromEmail: fromEmail, to: to, cc: cc, replyTo: nil,
            subject: subject, snippet: String(body.prefix(120)),
            bodyText: body, bodyHTML: html,
            state: GmailMapping.state(labels: labels, to: to, account: "ian.koech@savannahinformatics.com"),
            attachments: attachments, category: .people,
            verified: true, messageIDHeader: nil, references: nil, listUnsubscribe: nil))
    }

    private func remote(_ messages: [Message], _ store: Store) -> [String] {
        let map = store.remoteIDs(for: messages.map(\.id))
        return messages.map { map[$0.id] ?? "?" }
    }

    // MARK: - Attachment & Extension Search

    func testExtensionSearchFindsMIMEAndDriveChipsWithoutFalsePositives() {
        let store = Store(path: temporaryPath())
        let driveHTML = """
        <p>Hello Karlmax,</p>
        <p>Here is what you need for the Android integration.</p>
        <div class="gmail_chip gmail_drive_chip"><a href="https://drive.google.com/file/d/abc/view"><img src="x"><span dir="ltr">sladeid-android-sdk-1.0.0.aar</span></a></div>
        <p>The SDK is version 1.0.0. It is delivered as a single AAR file.</p>
        """
        store.ingest([
            makeMessage("mime-aar", labels: ["SENT"],
                        to: ["Karlmax Okoth <karlmax@safaricom.co.ke>"],
                        subject: "SDK build",
                        body: "Attached is the build.",
                        attachments: [Attachment(filename: "core-sdk-2.0.aar", mimeType: "application/octet-stream", size: 4200, attachmentID: "a1", partID: "1")],
                        minutesAgo: 20),
            makeMessage("drive-aar", labels: ["SENT"],
                        to: ["Bethwel <bkipruto@safaricom.co.ke>", "Karlmax <karlmax@safaricom.co.ke>"],
                        subject: "Android SDK",
                        body: "Hello Karlmax, Here is what you need for the Android integration. The SDK is delivered as a single AAR file.",
                        html: driveHTML,
                        minutesAgo: 10),
            makeMessage("plain-mention", labels: ["INBOX"],
                        fromName: "Faith", fromEmail: "faith@example.com",
                        subject: "Notes",
                        body: "Please upload legacy-sdk.aar to Artifactory.",
                        minutesAgo: 5),
            makeMessage("false-positive-aaron", labels: ["INBOX"],
                        fromName: "Bethwel Kiprop Kipruto", fromEmail: "bkipruto@safaricom.co.ke",
                        subject: "Re: Issuance of Slade ID Credentials",
                        body: "Hi @Ian, Aaron and AAR Insurance asked for credentials. Kind regards, Karlmax Okoth.",
                        attachments: [Attachment(filename: "Slide1.jpeg", mimeType: "image/jpeg", size: 62000, attachmentID: "a2", partID: "1")],
                        minutesAgo: 2)
        ])

        // `.aar` finds MIME attachment + Drive chip first, then plain `.aar` mention; excludes Aaron/AAR with Slide1.jpeg.
        let dotAAR = remote(store.search(".aar", account: nil), store)
        XCTAssertEqual(Set(dotAAR.prefix(2)), ["mime-aar", "drive-aar"])
        XCTAssertEqual(dotAAR.last, "plain-mention")
        XCTAssertFalse(dotAAR.contains("false-positive-aaron"), ".aar must not match Aaron or bare AAR")

        // Wildcard `*.aar` behaves identically to `.aar`.
        XCTAssertEqual(remote(store.search("*.aar", account: nil), store), dotAAR)

        // Live-typing prefix `.a` and `.aa` immediately surface `.aar` attachments without noise.
        XCTAssertEqual(Set(remote(store.search(".a", account: nil), store)), ["mime-aar", "drive-aar"])
        XCTAssertEqual(Set(remote(store.search(".aa", account: nil), store)), ["mime-aar", "drive-aar"])

        // Strict `ext:aar` and `filename:.aar` match only attachments & Drive chips (not plain body mentions).
        XCTAssertEqual(Set(remote(store.search("ext:aar", account: nil), store)), ["mime-aar", "drive-aar"])
        XCTAssertEqual(Set(remote(store.search("filename:.aar", account: nil), store)), ["mime-aar", "drive-aar"])

        // `karlmax .aar` combines recipient/body matching with extension matching.
        XCTAssertEqual(Set(remote(store.search("karlmax .aar", account: nil), store)), ["mime-aar", "drive-aar"])

        // `to:karlmax .aar` finds sent emails where Karlmax is a recipient.
        XCTAssertEqual(Set(remote(store.search("to:karlmax .aar", account: nil), store)), ["mime-aar", "drive-aar"])

        // `has:drive` finds the Gmail Drive chip.
        XCTAssertEqual(remote(store.search("has:drive", account: nil), store), ["drive-aar"])

        // Bare `aar` (no dot) still finds attachment matches AND body mentions, with attachments ranked above body.
        let bareAAR = remote(store.search("aar", account: nil), store)
        XCTAssertTrue(bareAAR.contains("mime-aar"))
        XCTAssertTrue(bareAAR.contains("drive-aar"))
        XCTAssertTrue(bareAAR.contains("false-positive-aaron"))
    }

    func testAttachmentFilenamesAliasesCamelCaseAndCompoundExtensions() {
        let store = Store(path: temporaryPath())
        store.ingest([
            makeMessage("jpeg", subject: "Slides", body: "See attached",
                        attachments: [Attachment(filename: "Slide1.jpeg", mimeType: "image/jpeg", size: 100, attachmentID: "1", partID: "1")]),
            makeMessage("camel", subject: "Quarterly", body: "Numbers inside",
                        attachments: [Attachment(filename: "Q4Report2026.pdf", mimeType: "application/pdf", size: 200, attachmentID: "2", partID: "1")]),
            makeMessage("targz", subject: "Backup", body: "Archive",
                        attachments: [Attachment(filename: "release-1.2.tar.gz", mimeType: "application/gzip", size: 300, attachmentID: "3", partID: "1")]),
            makeMessage("cal", subject: "Standup", body: "Daily sync",
                        attachments: [Attachment(filename: "invite.ics", mimeType: "text/calendar", size: 50, attachmentID: "4", partID: "1")]),
            makeMessage("plain", subject: "Hello", body: "No files here")
        ])

        // `.jpg` ↔ `.jpeg` alias works both ways.
        XCTAssertEqual(remote(store.search(".jpg", account: nil), store), ["jpeg"])
        XCTAssertEqual(remote(store.search(".jpeg", account: nil), store), ["jpeg"])
        XCTAssertEqual(remote(store.search("jpg", account: nil), store), ["jpeg"])

        // CamelCase & digit splitting in attachment filenames.
        XCTAssertEqual(remote(store.search("report", account: nil), store), ["camel"])
        XCTAssertEqual(remote(store.search("2026", account: nil), store), ["camel"])
        XCTAssertEqual(remote(store.search("2026.pdf", account: nil), store), ["camel"])
        XCTAssertEqual(remote(store.search("filename:report", account: nil), store), ["camel"])

        // Compound extension `.tar.gz`.
        XCTAssertEqual(remote(store.search(".tar.gz", account: nil), store), ["targz"])

        // `has:attachment` excludes pure calendar invites (`text/calendar`) and messages without files.
        XCTAssertEqual(Set(remote(store.search("has:attachment", account: nil), store)), ["jpeg", "camel", "targz"])
        XCTAssertEqual(Set(remote(store.messages(in: .inbox, account: nil, attachmentsOnly: true), store)), ["jpeg", "camel", "targz"])
        XCTAssertEqual(Set(remote(store.search("-has:attachment", account: nil), store)), ["cal", "plain"])
    }

    func testOperatorsRecipientsNegationAndMalformedQueries() {
        let store = Store(path: temporaryPath())
        store.ingest([
            makeMessage("m1", labels: ["SENT"],
                        fromName: "Ian", fromEmail: "ian.koech@savannahinformatics.com",
                        to: ["Karlmax <karlmax@safaricom.co.ke>"],
                        cc: ["Faith <faith@savannahinformatics.com>"],
                        subject: "Android Integration", body: "Ready for review", minutesAgo: 10),
            makeMessage("m2", labels: ["INBOX", "UNREAD", "STARRED"],
                        fromName: "Karlmax", fromEmail: "karlmax@safaricom.co.ke",
                        to: ["ian.koech@savannahinformatics.com"],
                        subject: "Re: Android Integration", body: "Looks good, newsletter omitted", minutesAgo: 5),
            makeMessage("m3", labels: ["TRASH"],
                        fromName: "Karlmax", fromEmail: "karlmax@safaricom.co.ke",
                        subject: "Old Android", body: "Deleted")
        ])

        XCTAssertEqual(remote(store.search("to:karlmax", account: nil), store), ["m1"])
        XCTAssertEqual(remote(store.search("cc:faith", account: nil), store), ["m1"])
        XCTAssertEqual(remote(store.search("from:karlmax", account: nil), store), ["m2"])
        XCTAssertEqual(remote(store.search("in:sent android", account: nil), store), ["m1"])
        XCTAssertEqual(remote(store.search("is:unread", account: nil), store), ["m2"])
        XCTAssertEqual(remote(store.search("is:pinned", account: nil), store), ["m2"])
        XCTAssertEqual(remote(store.search("android -newsletter", account: nil), store), ["m1"])
        XCTAssertEqual(remote(store.search("in:trash android", account: nil), store), ["m3"])
        XCTAssertEqual(Set(remote(store.search("in:anywhere android", account: nil), store)), ["m1", "m2", "m3"])
        XCTAssertEqual(remote(store.search("subject:\"Android Integration\" from:karlmax", account: nil), store), ["m2"])

        // Malformed / punctuation-only queries must never fail or crash.
        for weird in ["", "   ", ".", "..", "...", "-", "\"\"", "from:", "filename:", "ext:.", "()***", ":\"\"\""] {
            XCTAssertTrue(store.search(weird, account: nil).isEmpty, "expected empty for \(weird)")
        }
    }

    // MARK: - Provider Query Translation

    func testProviderQueryTranslations() {
        let q = SearchQuery.parse("karlmax .aar in:sent")
        XCTAssertTrue(q.gmailQuery().contains("karlmax"))
        XCTAssertTrue(q.gmailQuery().contains("(filename:aar OR \".aar\")"))
        XCTAssertTrue(q.gmailQuery().contains("in:sent"))
        XCTAssertTrue(q.graphQuery().contains("(attachment:aar OR \".aar\")"))
        XCTAssertTrue(q.imapCriteria().contains("TEXT \".aar\""))

        let strict = SearchQuery.parse("filename:.pdf from:alice has:attachment")
        XCTAssertTrue(strict.gmailQuery().contains("filename:pdf"))
        XCTAssertTrue(strict.gmailQuery().contains("from:alice"))
        XCTAssertTrue(strict.gmailQuery().contains("has:attachment"))
    }

    // MARK: - Schema v3 → v4 Migration

    func testMigratesVersion3DatabaseAndBackfillsAttachmentsAndRecipients() throws {
        let path = temporaryPath()
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let attJSON = #"[{"filename":"sladeid-android-sdk-1.0.0.aar","mimeType":"application/octet-stream","size":1024,"attachmentID":"a1","partID":"1"}]"#
        let v3 = """
        CREATE TABLE accounts(email TEXT PRIMARY KEY, name TEXT, picture TEXT, history_id TEXT,
            imported_since REAL, send_as TEXT, position INTEGER DEFAULT 0,
            provider TEXT NOT NULL DEFAULT 'gmail', sync_state TEXT);
        CREATE TABLE messages(id TEXT PRIMARY KEY, account TEXT NOT NULL, thread_id TEXT NOT NULL,
            date REAL NOT NULL, from_name TEXT, from_email TEXT, to_list TEXT, cc_list TEXT,
            reply_to TEXT, subject TEXT, snippet TEXT, attachments TEXT, category TEXT NOT NULL,
            verified INTEGER NOT NULL DEFAULT 0, message_id_header TEXT, refs TEXT, list_unsubscribe TEXT,
            is_unread INTEGER NOT NULL DEFAULT 0, is_flagged INTEGER NOT NULL DEFAULT 0,
            in_inbox INTEGER NOT NULL DEFAULT 0, in_sent INTEGER NOT NULL DEFAULT 0,
            in_drafts INTEGER NOT NULL DEFAULT 0, in_trash INTEGER NOT NULL DEFAULT 0,
            in_spam INTEGER NOT NULL DEFAULT 0, in_archive INTEGER NOT NULL DEFAULT 0,
            primary_tab INTEGER);
        CREATE TABLE message_bodies(message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE, text TEXT, html TEXT);
        CREATE TABLE message_tags(message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE, tag TEXT NOT NULL, PRIMARY KEY(message_id, tag)) WITHOUT ROWID;
        CREATE TABLE message_remote(account TEXT NOT NULL, remote_id TEXT NOT NULL, message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE, PRIMARY KEY(account, remote_id)) WITHOUT ROWID;
        CREATE VIRTUAL TABLE message_search USING fts5(subject, sender, body, tokenize = 'unicode61 remove_diacritics 2');
        CREATE TABLE codes(message_id TEXT PRIMARY KEY, code TEXT, sender TEXT, account TEXT, date REAL);
        INSERT INTO accounts(email, name, provider) VALUES('ian@x.com', 'Ian', 'gmail');
        INSERT INTO messages VALUES('m1', 'ian@x.com', 't1', 1700000000, 'Ian', 'ian@x.com', 'Karlmax <karlmax@x.com>', '',
            NULL, 'SDK delivery', 'Here is the file', '\(attJSON)', 'people', 1, NULL, NULL, NULL, 0, 0, 0, 1, 0, 0, 0, 0, NULL);
        INSERT INTO message_bodies VALUES('m1', 'Here is the file', '<p>Here is the file</p>');
        INSERT INTO message_remote VALUES('ian@x.com', 'r1', 'm1');
        INSERT INTO message_search(rowid, subject, sender, body) VALUES(1, 'SDK delivery', 'Ian ian@x.com', 'Here is the file');
        PRAGMA user_version = 3;
        """
        XCTAssertEqual(sqlite3_exec(db, v3, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let store = Store(path: path)
        XCTAssertEqual(store.search(".aar", account: nil).map(\.id), ["m1"], "v3→v4 migration backfills attachment extensions")
        XCTAssertEqual(store.search("karlmax", account: nil).map(\.id), ["m1"], "v3→v4 migration backfills recipients")
        XCTAssertEqual(store.search("karlmax .aar", account: nil).map(\.id), ["m1"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: (path as NSString).deletingPathExtension + "-v3-backup.sqlite"))
    }

    func testCloudLinkExtractionAndRowAttachmentMatching() {
        let html = """
        <p>Files:</p>
        <a href="https://www.dropbox.com/s/123/design-spec.pdf?dl=0">design-spec.pdf</a>
        <a href="https://drive.google.com/file/d/456/view">Click here to open</a>
        <a href="https://1drv.ms/u/s!abc">quarterly_budget.xlsx</a>
        """
        XCTAssertEqual(SearchIndex.inlineFiles(fromHTML: html), ["design-spec.pdf", "quarterly_budget.xlsx"])

        let q = SearchQuery.parse("karlmax .aar")
        XCTAssertTrue(q.matchesAttachment("sladeid-android-sdk-1.0.0.aar"))
        XCTAssertFalse(q.matchesAttachment("Slide1.jpeg"))
    }

    func testExtensionSearchPerformanceOver2000Messages() {
        let store = Store(path: temporaryPath())
        var batch: [FetchedMessage] = (0..<1999).map { i in
            makeMessage(
                "m\(i)",
                subject: "Weekly update \(i)",
                body: "Aaron and team reviewed report \(i) with lorem ipsum notes.",
                attachments: i % 3 == 0 ? [Attachment(filename: "report-\(i).pdf", mimeType: "application/pdf", size: 512, attachmentID: "a\(i)", partID: "1")] : [],
                minutesAgo: Double(i + 2)
            )
        }
        batch.append(makeMessage(
            "target-aar",
            labels: ["SENT"],
            to: ["Karlmax Okoth <karlmax@safaricom.co.ke>"],
            subject: "Android SDK",
            body: "Here is the build",
            attachments: [Attachment(filename: "sladeid-android-sdk-1.0.0.aar", mimeType: "application/octet-stream", size: 4096, attachmentID: "aar1", partID: "1")],
            minutesAgo: 1
        ))
        store.ingest(batch)

        let t0 = Date()
        let hits = store.search(".aar", account: nil)
        let t1 = Date()
        let combined = store.search("karlmax .aar", account: nil)
        let t2 = Date()
        XCTAssertEqual(remote(hits, store), ["target-aar"])
        XCTAssertEqual(remote(combined, store), ["target-aar"])
        print("MEASURED search(.aar) = \(Int(t1.timeIntervalSince(t0) * 1000)) ms, search(karlmax .aar) = \(Int(t2.timeIntervalSince(t1) * 1000)) ms")
        XCTAssertLessThan(t1.timeIntervalSince(t0), 0.1)
        XCTAssertLessThan(t2.timeIntervalSince(t1), 0.1)
    }
}
