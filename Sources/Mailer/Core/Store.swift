import Foundation
import SQLite3

/// Every message Mailer has seen, on this Mac, in one SQLite file.
///
/// This is where the speed comes from: opening, listing and searching mail
/// never wait on the network. Search is SQLite's FTS5 over subject, sender,
/// recipients, attachments and body, backed by an indexed `message_attachments`
/// table for exact extension and filename lookup.
///
/// The layout is the same for every provider:
/// * `messages`: one row per message, keyed by Mailer's own ID, with its
///   roles (Inbox, Sent…) and flags as indexed columns. No bodies, so a list
///   reads small rows.
/// * `message_bodies`: the text and HTML, read when a message is opened.
/// * `message_tags`: everything else a provider says about a message
///   (Gmail's categories and labels), and later Mailer's own sorting.
/// * `message_remote`: the provider's IDs for each message. Gmail's never
///   change; an IMAP message gets a new one when it moves folder, so the
///   local ID is what the rest of the app holds on to.
/// * `accounts`: one row per account, with its provider and where that
///   provider's sync has reached.
/// * `contacts`: the addresses each account has written to or heard from,
///   for suggesting recipients while you type (see `Contact`).
///
/// One connection, used from one serial queue. Every call is short (a single
/// indexed query), so the main thread may call straight in; the sync engine
/// writes in transactions of a page at a time.
final class Store: @unchecked Sendable {

    static let shared: Store = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            // Postline's folder name, kept so existing mail stays where it is.
            .appendingPathComponent("Postline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = ProcessInfo.processInfo.environment["MAILER_DEMO"] == "1" ? "demo.sqlite" : "mail.sqlite"
        return Store(path: dir.appendingPathComponent(name).path)
    }()

    static let schemaVersion = 5

    private var db: OpaquePointer?
    private let path: String
    private let queue = DispatchQueue(label: "mailer.store")
    private let key = DispatchSpecificKey<Bool>()

    init(path: String) {
        self.path = path
        queue.setSpecific(key: key, value: true)
        open()
        migrate()
        // Added after version 3 shipped; creating it is a no-op once it exists.
        exec("CREATE INDEX IF NOT EXISTS messages_message_id ON messages(account, message_id_header)")
        // Senders marked Not spam, per account. Also added after version 3.
        exec("""
        CREATE TABLE IF NOT EXISTS not_spam_senders(
            account TEXT NOT NULL, sender TEXT NOT NULL, PRIMARY KEY(account, sender)) WITHOUT ROWID
        """)
        // Provider draft resource IDs (Gmail's draft ID differs from its message ID).
        exec("""
        CREATE TABLE IF NOT EXISTS draft_meta(
            message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
            remote_draft_id TEXT)
        """)
    }

    deinit { sqlite3_close(db) }

    private func open() {
        sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
    }

    @discardableResult
    private func sync<T>(_ body: () -> T) -> T {
        DispatchQueue.getSpecific(key: key) == true ? body() : queue.sync(execute: body)
    }

    // MARK: Schema

    private static let schema = """
    CREATE TABLE IF NOT EXISTS accounts(
        email TEXT PRIMARY KEY, name TEXT, picture TEXT, history_id TEXT,
        imported_since REAL, send_as TEXT, position INTEGER DEFAULT 0,
        provider TEXT NOT NULL DEFAULT 'gmail', sync_state TEXT);
    CREATE TABLE IF NOT EXISTS messages(
        id TEXT PRIMARY KEY, account TEXT NOT NULL, thread_id TEXT NOT NULL,
        date REAL NOT NULL, from_name TEXT, from_email TEXT, to_list TEXT, cc_list TEXT,
        reply_to TEXT, subject TEXT, snippet TEXT, attachments TEXT, category TEXT NOT NULL,
        verified INTEGER NOT NULL DEFAULT 0, message_id_header TEXT, refs TEXT, list_unsubscribe TEXT,
        is_unread INTEGER NOT NULL DEFAULT 0, is_flagged INTEGER NOT NULL DEFAULT 0,
        in_inbox INTEGER NOT NULL DEFAULT 0, in_sent INTEGER NOT NULL DEFAULT 0,
        in_drafts INTEGER NOT NULL DEFAULT 0, in_trash INTEGER NOT NULL DEFAULT 0,
        in_spam INTEGER NOT NULL DEFAULT 0, in_archive INTEGER NOT NULL DEFAULT 0,
        primary_tab INTEGER);
    CREATE INDEX IF NOT EXISTS messages_date ON messages(date DESC);
    CREATE INDEX IF NOT EXISTS messages_thread ON messages(account, thread_id);
    CREATE INDEX IF NOT EXISTS messages_inbox ON messages(date DESC) WHERE in_inbox = 1;
    CREATE INDEX IF NOT EXISTS messages_message_id ON messages(account, message_id_header);
    CREATE TABLE IF NOT EXISTS message_bodies(
        message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE, text TEXT, html TEXT);
    CREATE TABLE IF NOT EXISTS message_tags(
        message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE, tag TEXT NOT NULL,
        PRIMARY KEY(message_id, tag)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS message_tags_tag ON message_tags(tag);
    CREATE TABLE IF NOT EXISTS message_remote(
        account TEXT NOT NULL, remote_id TEXT NOT NULL,
        message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        PRIMARY KEY(account, remote_id)) WITHOUT ROWID;
    CREATE INDEX IF NOT EXISTS message_remote_message ON message_remote(message_id);
    CREATE TABLE IF NOT EXISTS message_attachments(
        message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        filename TEXT NOT NULL,
        filename_lower TEXT NOT NULL,
        ext TEXT NOT NULL,
        mime_type TEXT NOT NULL,
        is_inline_link INTEGER NOT NULL DEFAULT 0);
    CREATE INDEX IF NOT EXISTS message_attachments_msg ON message_attachments(message_id);
    CREATE INDEX IF NOT EXISTS message_attachments_ext ON message_attachments(ext);
    CREATE VIRTUAL TABLE IF NOT EXISTS message_search USING fts5(
        subject, sender, recipients, attachments, body, tokenize = 'unicode61 remove_diacritics 2');
    CREATE TABLE IF NOT EXISTS codes(
        message_id TEXT PRIMARY KEY, code TEXT, sender TEXT, account TEXT, date REAL);
    """ + contactsSchema

    /// One row per account and address. `search_text` is
    /// `ContactSearch.searchText` of the name and address; `in_address_book`
    /// marks an address from the provider's contacts (Google Contacts).
    private static let contactsSchema = """
    CREATE TABLE IF NOT EXISTS contacts(
        account TEXT NOT NULL, email TEXT NOT NULL, name TEXT NOT NULL DEFAULT '',
        search_text TEXT NOT NULL, sent_count INTEGER NOT NULL DEFAULT 0,
        received_count INTEGER NOT NULL DEFAULT 0, in_address_book INTEGER NOT NULL DEFAULT 0,
        last_contacted REAL NOT NULL DEFAULT 0,
        PRIMARY KEY(account, email)) WITHOUT ROWID;
    """

    private func migrate() {
        let version = query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        guard version < Self.schemaVersion else { return }
        let tables = Set(query("SELECT name FROM sqlite_master WHERE type='table'") { $0.text(0) ?? "" })
        guard tables.contains("messages") else {
            exec(Self.schema)
            exec("PRAGMA user_version = \(Self.schemaVersion)")
            return
        }
        // A full copy first, kept beside the database, then each step brings
        // the file up one version, so a database from any earlier release
        // passes through all of them in order.
        let backup = backupPath(from: version)
        if FileManager.default.fileExists(atPath: backup) || run("VACUUM INTO ?", [backup]),
           version >= 2 || migrateFromVersion1(),
           version >= 3 || migrateToVersion3(),
           version >= 4 || migrateToVersion4(),
           migrateToVersion5() {
            return
        }
        // A failed migration leaves a database the app cannot read. The copy
        // made before it started keeps the old mail; this one starts empty.
        Log.error("store: migration failed; the previous database is kept at \(backup)")
        sqlite3_close(db)
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        open()
        exec(Self.schema)
        exec("PRAGMA user_version = \(Self.schemaVersion)")
    }

    /// Where the copy made before migrating a version `version` file goes.
    /// Version 1 files never recorded their version, so they read as 0.
    private func backupPath(from version: Int) -> String {
        (path as NSString).deletingPathExtension + "-v\(max(version, 1))-backup.sqlite"
    }

    /// Version 1 kept Gmail's labels as one string per message and the bodies
    /// in the message row. Copies every message into the version 2 layout;
    /// the local ID is the Gmail ID it already had.
    private func migrateFromVersion1() -> Bool {
        guard exec("BEGIN") else { return false }
        let ok = exec("""
            ALTER TABLE messages RENAME TO messages_v1;
            DROP INDEX IF EXISTS messages_date;
            DROP INDEX IF EXISTS messages_thread;
            DROP TABLE IF EXISTS messages_fts;
            """)
            && exec(Self.schema)
            && copyVersion1Messages()
            && exec("DROP TABLE messages_v1; PRAGMA user_version = 2;")
        guard ok, exec("COMMIT") else {
            exec("ROLLBACK")
            return false
        }
        Log.write("store: migrated to version 2")
        return true
    }

    /// Version 3 records each account's provider and that provider's sync
    /// position. Every account before it is Gmail.
    private func migrateToVersion3() -> Bool {
        let columns = Set(query("PRAGMA table_info(accounts)") { $0.text(1) ?? "" })
        guard exec("BEGIN") else { return false }
        let ok = (columns.contains("provider") || exec("ALTER TABLE accounts ADD COLUMN provider TEXT NOT NULL DEFAULT 'gmail'"))
            && (columns.contains("sync_state") || exec("ALTER TABLE accounts ADD COLUMN sync_state TEXT"))
            && exec("PRAGMA user_version = 3")
        guard ok, exec("COMMIT") else {
            exec("ROLLBACK")
            return false
        }
        Log.write("store: migrated to version 3")
        return true
    }

    /// Version 4 adds recipients and attachment filenames to `message_search`,
    /// plus an indexed `message_attachments` table (including inline cloud file
    /// chips like Gmail Drive chips) for fast exact extension and filename search.
    private func migrateToVersion4() -> Bool {
        let messageCols = Set(query("PRAGMA table_info(messages)") { $0.text(1) ?? "" })
        let tables = Set(query("SELECT name FROM sqlite_master WHERE type='table'") { $0.text(0) ?? "" })
        let canBackfill = messageCols.contains("subject")
            && messageCols.contains("from_name")
            && messageCols.contains("from_email")
            && messageCols.contains("to_list")
            && messageCols.contains("cc_list")
            && messageCols.contains("attachments")
            && tables.contains("message_bodies")
        guard exec("BEGIN") else { return false }
        var ok = exec("""
            DROP TABLE IF EXISTS message_search;
            CREATE VIRTUAL TABLE message_search USING fts5(
                subject, sender, recipients, attachments, body, tokenize = 'unicode61 remove_diacritics 2');
            CREATE TABLE IF NOT EXISTS message_attachments(
                message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                filename TEXT NOT NULL,
                filename_lower TEXT NOT NULL,
                ext TEXT NOT NULL,
                mime_type TEXT NOT NULL,
                is_inline_link INTEGER NOT NULL DEFAULT 0);
            CREATE INDEX IF NOT EXISTS message_attachments_msg ON message_attachments(message_id);
            CREATE INDEX IF NOT EXISTS message_attachments_ext ON message_attachments(ext);
            DELETE FROM message_attachments;
            """)
        if ok && canBackfill {
            ok = backfillSearchIndex()
        }
        ok = ok && exec("PRAGMA user_version = 4")
        guard ok, exec("COMMIT") else {
            exec("ROLLBACK")
            return false
        }
        Log.write("store: migrated to version 4")
        return true
    }

    /// Version 5 adds `contacts`, filled from the mail already on the Mac.
    private func migrateToVersion5() -> Bool {
        guard exec("BEGIN") else { return false }
        let ok = exec(Self.contactsSchema)
            && recordContacts(query("SELECT \(Self.summaryColumns) FROM messages", [], Self.row))
            && exec("PRAGMA user_version = 5")
        guard ok, exec("COMMIT") else {
            exec("ROLLBACK")
            return false
        }
        Log.write("store: migrated to version 5")
        return true
    }

    private func backfillSearchIndex() -> Bool {
        let sql = """
        SELECT m.rowid, m.id, m.subject, m.from_name, m.from_email, m.to_list, m.cc_list,
               m.attachments, b.text, b.html
        FROM messages m LEFT JOIN message_bodies b ON b.message_id = m.id
        """
        let stmt = prepare(sql, [])
        defer { sqlite3_finalize(stmt) }
        guard stmt != nil else { return false }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let s = Row(stmt: stmt)
            let rowid = s.int(0)
            let id = s.text(1) ?? ""
            let subject = s.text(2) ?? ""
            let fromName = s.text(3) ?? ""
            let fromEmail = s.text(4) ?? ""
            let to = Self.lines(s.text(5))
            let cc = Self.lines(s.text(6))
            let attachments = Self.decodeAttachments(s.text(7))
            let bodyText = s.text(8) ?? ""
            let bodyHTML = s.text(9)
            let files = SearchIndex.files(attachments: attachments, html: bodyHTML)
            guard writeSearchIndex(rowid: rowid, messageID: id, subject: subject,
                                   sender: "\(fromName) \(fromEmail)",
                                   recipients: (to + cc).joined(separator: " "),
                                   files: files, bodyText: bodyText)
            else { return false }
        }
        return true
    }

    private func copyVersion1Messages() -> Bool {
        let sql = """
        SELECT id, account, thread_id, date, from_name, from_email, to_list, cc_list, reply_to, subject,
               snippet, body_text, body_html, labels, attachments, category, verified, message_id_header,
               refs, list_unsubscribe, primary_tab
        FROM messages_v1
        """
        let stmt = prepare(sql, [])
        defer { sqlite3_finalize(stmt) }
        guard stmt != nil else { return false }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let s = Row(stmt: stmt)
            let account = s.text(1) ?? ""
            let to = Self.lines(s.text(6))
            let labels = Set((s.text(13) ?? "").split(separator: " ").map(String.init))
            let m = Message(
                id: s.text(0) ?? "", account: account, threadID: s.text(2) ?? "",
                date: Date(timeIntervalSince1970: s.double(3) ?? 0),
                fromName: s.text(4) ?? "", fromEmail: s.text(5) ?? "", to: to, cc: Self.lines(s.text(7)),
                replyTo: s.text(8), subject: s.text(9) ?? "", snippet: s.text(10) ?? "",
                bodyText: s.text(11) ?? "", bodyHTML: s.text(12),
                state: GmailMapping.state(labels: labels, to: to, account: account),
                attachments: Self.decodeAttachments(s.text(14)),
                category: MailCategory(rawValue: s.text(15) ?? "") ?? .people,
                verified: s.int(16) == 1, messageIDHeader: s.text(17), references: s.text(18),
                listUnsubscribe: s.text(19))
            guard write(m), run("INSERT INTO message_remote(account, remote_id, message_id) VALUES(?,?,?)", [account, m.id, m.id])
            else { return false }
            if let primary = s.double(20) {
                run("UPDATE messages SET primary_tab=? WHERE id=?", [Int(primary), m.id])
            }
        }
        return true
    }

    // MARK: Accounts

    func accounts() -> [Account] {
        sync {
            query("""
            SELECT email, name, picture, history_id, imported_since, send_as, provider, sync_state
            FROM accounts ORDER BY position, email
            """) { s in
                Account(email: s.text(0) ?? "", name: s.text(1), pictureURL: s.text(2).flatMap(URL.init(string:)),
                        historyID: s.text(3), importedSince: s.double(4).map(Date.init(timeIntervalSince1970:)),
                        sendAs: s.text(5).flatMap { try? JSONDecoder().decode([SendAs].self, from: Data($0.utf8)) } ?? [],
                        provider: s.text(6).flatMap(ProviderKind.init(rawValue:)) ?? .gmail,
                        syncState: s.text(7))
            }
        }
    }

    func save(_ a: Account) {
        sync {
            let sendAs = (try? JSONEncoder().encode(a.sendAs)).map { String(decoding: $0, as: UTF8.self) }
            run("""
            INSERT INTO accounts(email, name, picture, history_id, imported_since, send_as, provider, sync_state, position)
            VALUES(?,?,?,?,?,?,?,?, (SELECT COALESCE(MAX(position),0)+1 FROM accounts))
            ON CONFLICT(email) DO UPDATE SET name=excluded.name, picture=excluded.picture,
              history_id=excluded.history_id, imported_since=excluded.imported_since, send_as=excluded.send_as,
              provider=excluded.provider, sync_state=excluded.sync_state
            """, [a.email, a.name, a.pictureURL?.absoluteString, a.historyID,
                  a.importedSince?.timeIntervalSince1970, sendAs, a.provider.rawValue, a.syncState])
        }
    }

    func removeAccount(_ email: String) {
        sync {
            exec("BEGIN")
            run("DELETE FROM message_search WHERE rowid IN (SELECT rowid FROM messages WHERE account=?)", [email])
            run("DELETE FROM messages WHERE account=?", [email])
            run("DELETE FROM message_remote WHERE account=?", [email])
            run("DELETE FROM codes WHERE account=?", [email])
            run("DELETE FROM not_spam_senders WHERE account=?", [email])
            run("DELETE FROM contacts WHERE account=?", [email])
            run("DELETE FROM accounts WHERE email=?", [email])
            exec("COMMIT")
        }
    }

    // MARK: Writing messages

    /// Saves messages a provider delivered. A message the store already has
    /// (the same provider ID) keeps its local ID and is updated; a new one is
    /// given a local ID. Returns the messages with their local IDs, in order.
    @discardableResult
    func ingest(_ fetched: [FetchedMessage]) -> [Message] {
        guard !fetched.isEmpty else { return [] }
        return sync {
            exec("BEGIN")
            var saved: [Message] = []
            var new: [Message] = []
            for f in fetched {
                var m = f.message
                let existing = localIDLocked(account: m.account, remoteID: f.remoteID)
                m.id = existing ?? UUID().uuidString.lowercased()
                write(m)
                run("INSERT OR IGNORE INTO message_remote(account, remote_id, message_id) VALUES(?,?,?)",
                    [m.account, f.remoteID, m.id])
                saved.append(m)
                if existing == nil { new.append(m) }
            }
            // Only new messages count towards contacts, so fetching a message
            // again never counts it twice.
            recordContacts(new)
            exec("COMMIT")
            return saved
        }
    }

    private static let writeColumns = [
        "id", "account", "thread_id", "date", "from_name", "from_email", "to_list", "cc_list", "reply_to",
        "subject", "snippet", "attachments", "category", "verified", "message_id_header", "refs",
        "list_unsubscribe", "is_unread", "is_flagged"
    ] + MailboxRole.allCases.map(\.column)

    /// One message into `messages`, its body, tags and search entry. An
    /// update keeps the row (and so its search entry's rowid) in place.
    @discardableResult
    private func write(_ m: Message) -> Bool {
        let columns = Self.writeColumns
        let updates = columns.dropFirst().map { "\($0)=excluded.\($0)" }.joined(separator: ", ")
        let sql = """
        INSERT INTO messages(\(columns.joined(separator: ", "))) VALUES(\(columns.map { _ in "?" }.joined(separator: ",")))
        ON CONFLICT(id) DO UPDATE SET \(updates)
        """
        let values: [Any?] = [
            m.id, m.account, m.threadID, m.date.timeIntervalSince1970, m.fromName, m.fromEmail,
            m.to.joined(separator: "\n"), m.cc.joined(separator: "\n"), m.replyTo, m.subject, m.snippet,
            (try? JSONEncoder().encode(m.attachments)).map { String(decoding: $0, as: UTF8.self) },
            m.category.rawValue, m.verified, m.messageIDHeader, m.references, m.listUnsubscribe,
            m.state.isUnread, m.state.isFlagged
        ] + MailboxRole.allCases.map { m.state.roles.contains($0) }
        guard run(sql, values),
              run("INSERT OR REPLACE INTO message_bodies(message_id, text, html) VALUES(?,?,?)", [m.id, m.bodyText, m.bodyHTML]),
              writeTags(m.id, m.state.tags),
              let rowid = query("SELECT rowid FROM messages WHERE id=?", [m.id], { $0.int(0) }).first
        else { return false }
        let files = SearchIndex.files(attachments: m.attachments, html: m.bodyHTML)
        return writeSearchIndex(
            rowid: rowid, messageID: m.id, subject: m.subject,
            sender: "\(m.fromName) \(m.fromEmail)",
            recipients: (m.to + m.cc).joined(separator: " "),
            files: files, bodyText: m.bodyText)
    }

    @discardableResult
    private func writeSearchIndex(rowid: Int, messageID: String, subject: String, sender: String,
                                  recipients: String, files: [SearchIndex.IndexedFile], bodyText: String) -> Bool {
        guard run("DELETE FROM message_attachments WHERE message_id=?", [messageID]) else { return false }
        for f in files {
            guard run("""
                INSERT INTO message_attachments(message_id, filename, filename_lower, ext, mime_type, is_inline_link)
                VALUES(?,?,?,?,?,?)
                """, [messageID, f.filename, f.filenameLower, f.ext, f.mimeType, f.isInlineLink])
            else { return false }
        }
        let attachmentText = SearchIndex.attachmentSearchText(for: files)
        return run("DELETE FROM message_search WHERE rowid=?", [rowid])
            && run("INSERT INTO message_search(rowid, subject, sender, recipients, attachments, body) VALUES(?,?,?,?,?,?)",
                   [rowid, subject, sender, recipients, attachmentText, String(bodyText.prefix(50_000))])
    }

    @discardableResult
    private func writeTags(_ id: String, _ tags: Set<String>) -> Bool {
        guard run("DELETE FROM message_tags WHERE message_id=?", [id]) else { return false }
        for tag in tags.sorted() {
            guard run("INSERT INTO message_tags(message_id, tag) VALUES(?,?)", [id, tag]) else { return false }
        }
        return true
    }

    /// A message's roles, flags and tags, as a provider now reports them or
    /// as an action left them.
    func setState(_ id: String, _ state: MailState) {
        sync {
            let assignments = (["is_unread", "is_flagged"] + MailboxRole.allCases.map(\.column)).map { "\($0)=?" }
            let values: [Any?] = [state.isUnread, state.isFlagged] + MailboxRole.allCases.map { state.roles.contains($0) } + [id]
            exec("BEGIN")
            run("UPDATE messages SET \(assignments.joined(separator: ", ")) WHERE id=?", values)
            writeTags(id, state.tags)
            exec("COMMIT")
        }
    }

    func setDate(_ id: String, _ date: Date) {
        sync { run("UPDATE messages SET date=? WHERE id=?", [date.timeIntervalSince1970, id]) }
    }

    func delete(ids: [String]) {
        guard !ids.isEmpty else { return }
        sync {
            exec("BEGIN")
            for id in ids {
                run("DELETE FROM message_search WHERE rowid IN (SELECT rowid FROM messages WHERE id=?)", [id])
                run("DELETE FROM messages WHERE id=?", [id])
            }
            exec("COMMIT")
        }
    }

    // MARK: Drafts

    /// Saves or updates a draft in the local store so it appears in Drafts
    /// immediately (before the next provider sync) and maps cleanly to the
    /// provider's remote ID and draft resource ID.
    @discardableResult
    func saveLocalDraft(_ draft: Draft, remoteID: String?, threadID: String?, draftID: String?) -> Message {
        let messageID = draft.savedMessageID
            ?? remoteID.flatMap { self.localID(account: draft.account, remoteID: $0) }
            ?? UUID().uuidString.lowercased()
        let effectiveThreadID = threadID ?? draft.threadID ?? draft.messageToken
        let snippet = draft.body
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let message = Message(
            id: messageID, account: draft.account, threadID: effectiveThreadID,
            date: Date(), fromName: draft.from.name, fromEmail: draft.from.email,
            to: Draft.split(draft.to), cc: Draft.split(draft.cc), replyTo: nil,
            subject: draft.subject, snippet: String(snippet.prefix(160)),
            bodyText: draft.body, bodyHTML: ComposeMarkdown.html(draft.body),
            state: MailState(roles: [.drafts], isUnread: false, isFlagged: false, tags: []),
            attachments: [], category: .people, verified: true,
            messageIDHeader: draft.messageID, references: draft.references,
            listUnsubscribe: nil)
        sync {
            exec("BEGIN")
            write(message)
            if let remoteID {
                run("DELETE FROM message_remote WHERE message_id=?", [messageID])
                run("INSERT OR REPLACE INTO message_remote(account, remote_id, message_id) VALUES(?,?,?)",
                    [draft.account, remoteID, messageID])
            }
            if let draftID {
                run("INSERT OR REPLACE INTO draft_meta(message_id, remote_draft_id) VALUES(?,?)", [messageID, draftID])
            }
            exec("COMMIT")
        }
        return message
    }

    func remoteDraftID(for messageID: String) -> String? {
        sync { query("SELECT remote_draft_id FROM draft_meta WHERE message_id=?", [messageID]) { $0.text(0) }.first ?? nil }
    }

    /// Drafts belonging to a conversation, newest first.
    func drafts(forThread threadID: String, account: String) -> [Message] {
        sync {
            query("SELECT \(Self.summaryColumns) FROM messages WHERE account=? AND thread_id=? AND in_drafts = 1 ORDER BY date DESC",
                  [account, threadID], Self.row)
        }
    }

    /// Distinct accounts that hold messages in `threadID`.
    func accounts(holdingThread threadID: String) -> [String] {
        sync {
            query("SELECT DISTINCT account FROM messages WHERE thread_id=? ORDER BY account", [threadID]) { $0.text(0) ?? "" }
                .filter { !$0.isEmpty }
        }
    }

    /// Records Gmail's Primary tab for an account: the listed messages
    /// (Gmail IDs) are Primary, every other Inbox message since `since` is not.
    /// Sets the Inbox-or-Other answer for messages by local ID: true for
    /// Inbox, false for Other (Outlook's Focused Inbox answers per message).
    func setPrimaryTab(_ answers: [String: Bool]) {
        guard !answers.isEmpty else { return }
        sync {
            exec("BEGIN")
            for (id, primary) in answers { run("UPDATE messages SET primary_tab=? WHERE id=?", [primary ? 1 : 0, id]) }
            exec("COMMIT")
        }
    }

    func markPrimary(account: String, primary remoteIDs: Set<String>, since: Date) {
        // An empty answer is no answer. Gmail's `category:primary` search
        // found nothing on either of the owner's accounts, although 150 of
        // their 400 Inbox messages carry the Primary label, and marking all
        // 400 "not Primary" left the Inbox empty (2026-11-27). The messages go
        // back to being sorted by their own category labels instead.
        guard !remoteIDs.isEmpty else {
            sync {
                run("UPDATE messages SET primary_tab = NULL WHERE account=? AND in_inbox = 1 AND date >= ?",
                    [account, since.timeIntervalSince1970])
            }
            return
        }
        sync {
            run("""
            UPDATE messages SET primary_tab = CASE WHEN id IN (
                SELECT message_id FROM message_remote WHERE account=? AND remote_id IN (SELECT value FROM json_each(?))
            ) THEN 1 ELSE 0 END
            WHERE account=? AND in_inbox = 1 AND date >= ?
            """, [account, Self.json(Array(remoteIDs)), account, since.timeIntervalSince1970])
        }
    }

    // MARK: Provider IDs

    /// The local ID for a provider's message ID, if the store has it.
    func localID(account: String, remoteID: String) -> String? {
        sync { localIDLocked(account: account, remoteID: remoteID) }
    }

    private func localIDLocked(account: String, remoteID: String) -> String? {
        query("SELECT message_id FROM message_remote WHERE account=? AND remote_id=?", [account, remoteID]) { $0.text(0) }
            .first ?? nil
    }

    /// Provider ID → local ID, for the ones the store has.
    func localIDs(account: String, remoteIDs: [String]) -> [String: String] {
        guard !remoteIDs.isEmpty else { return [:] }
        return sync {
            Dictionary(query("""
                SELECT remote_id, message_id FROM message_remote
                WHERE account=? AND remote_id IN (SELECT value FROM json_each(?))
                """, [account, Self.json(remoteIDs)]) { ($0.text(0) ?? "", $0.text(1) ?? "") },
                uniquingKeysWith: { first, _ in first })
        }
    }

    /// Local ID → the provider's ID, for actions sent to the provider.
    func remoteIDs(for localIDs: [String]) -> [String: String] {
        guard !localIDs.isEmpty else { return [:] }
        return sync {
            Dictionary(query("""
                SELECT message_id, remote_id FROM message_remote
                WHERE message_id IN (SELECT value FROM json_each(?))
                """, [Self.json(localIDs)]) { ($0.text(0) ?? "", $0.text(1) ?? "") },
                uniquingKeysWith: { first, _ in first })
        }
    }

    func remoteID(for localID: String) -> String? { remoteIDs(for: [localID])[localID] }

    /// Every provider ID of an account starting with `prefix`, with its local
    /// ID. An IMAP provider's IDs start with the folder and UIDVALIDITY, so
    /// this lists what the Mac holds of one folder. A range over the primary
    /// key, so it stays fast however much mail there is.
    func remoteIDs(account: String, prefix: String) -> [String: String] {
        sync {
            Dictionary(query("""
                SELECT remote_id, message_id FROM message_remote
                WHERE account=? AND remote_id >= ? AND remote_id < ?
                """, [account, prefix, prefix + "\u{10FFFF}"]) { ($0.text(0) ?? "", $0.text(1) ?? "") },
                uniquingKeysWith: { first, _ in first })
        }
    }

    /// Points a message at its new provider ID (an IMAP message moved to
    /// another folder gets a new UID), keeping its local ID.
    func remap(account: String, from old: String, to new: String) {
        sync { run("UPDATE OR REPLACE message_remote SET remote_id=? WHERE account=? AND remote_id=?", [new, account, old]) }
    }

    /// The conversation of the first stored message whose Message-ID is one
    /// of `messageIDs`: for providers without thread IDs, a reply joins the
    /// conversation of the mail it answers.
    func threadID(account: String, messageIDs: [String]) -> String? {
        guard !messageIDs.isEmpty else { return nil }
        return sync {
            query("""
                SELECT thread_id FROM messages
                WHERE account=? AND message_id_header IN (SELECT value FROM json_each(?)) LIMIT 1
                """, [account, Self.json(messageIDs)]) { $0.text(0) }.first ?? nil
        }
    }

    /// The provider IDs of the messages the store has in a conversation.
    func threadRemoteIDs(_ threadID: String, account: String) -> Set<String> {
        sync {
            Set(query("""
                SELECT r.remote_id FROM message_remote r JOIN messages m ON m.id = r.message_id
                WHERE m.account=? AND m.thread_id=?
                """, [account, threadID]) { $0.text(0) ?? "" })
        }
    }

    // MARK: Reading messages

    private static let summaryColumns = ([
        "id", "account", "thread_id", "date", "from_name", "from_email", "to_list", "cc_list", "reply_to",
        "subject", "snippet", "attachments", "category", "verified", "message_id_header", "refs",
        "list_unsubscribe", "is_unread", "is_flagged"
    ] + MailboxRole.allCases.map(\.column)).map { "messages.\($0)" }.joined(separator: ", ")
        + ", (SELECT group_concat(tag, char(10)) FROM message_tags t WHERE t.message_id = messages.id)"

    private static let withBody = "\(summaryColumns), b.text, b.html FROM messages LEFT JOIN message_bodies b ON b.message_id = messages.id"

    /// One message, with its body.
    func message(_ id: String) -> Message? {
        sync { query("SELECT \(Self.withBody) WHERE messages.id=?", [id], Self.row).first }
    }

    /// Finds messages matching a Mailer local message ID, a provider remote ID,
    /// or an RFC 5322 `Message-ID` header (with or without angle brackets).
    /// Returns summary rows ordered by account and newest date first.
    func messages(matchingMessageID identifier: String, account: String? = nil) -> [Message] {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return sync {
            // 1. Mailer's local message ID (primary key).
            var localSQL = "SELECT \(Self.summaryColumns) FROM messages WHERE messages.id=?"
            var localArgs: [Any?] = [trimmed]
            if let account { localSQL += " AND messages.account=?"; localArgs.append(account) }
            let byLocal = query(localSQL, localArgs, Self.row)
            if !byLocal.isEmpty { return byLocal }

            // 2. Provider message ID (e.g. Gmail message ID, Graph ID).
            var remoteSQL = """
            SELECT \(Self.summaryColumns) FROM messages
            JOIN message_remote r ON r.message_id = messages.id
            WHERE r.remote_id=?
            """
            var remoteArgs: [Any?] = [trimmed]
            if let account { remoteSQL += " AND r.account=?"; remoteArgs.append(account) }
            remoteSQL += " ORDER BY messages.account, messages.date DESC"
            let byRemote = query(remoteSQL, remoteArgs, Self.row)
            if !byRemote.isEmpty { return byRemote }

            // 3. RFC 5322 Message-ID header, with or without `< >`.
            let bare = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            guard !bare.isEmpty else { return [] }
            let bracketed = "<\(bare)>"
            var headerSQL = "SELECT \(Self.summaryColumns) FROM messages WHERE messages.message_id_header IN (?, ?)"
            var headerArgs: [Any?] = [bare, bracketed]
            if let account { headerSQL += " AND messages.account=?"; headerArgs.append(account) }
            headerSQL += " ORDER BY messages.account, messages.date DESC"
            let byHeader = query(headerSQL, headerArgs, Self.row)
            if !byHeader.isEmpty { return byHeader }

            var lowerSQL = "SELECT \(Self.summaryColumns) FROM messages WHERE lower(messages.message_id_header) IN (?, ?)"
            var lowerArgs: [Any?] = [bare.lowercased(), bracketed.lowercased()]
            if let account { lowerSQL += " AND messages.account=?"; lowerArgs.append(account) }
            lowerSQL += " ORDER BY messages.account, messages.date DESC"
            return query(lowerSQL, lowerArgs, Self.row)
        }
    }

    /// A mailbox, newest first, without bodies.
    func messages(in mailbox: Mailbox, account: String?, attachmentsOnly: Bool = false, limit: Int = 600) -> [Message] {
        sync {
            var sql = "SELECT \(Self.summaryColumns) FROM messages WHERE \(mailbox.predicate)"
            var args: [Any?] = []
            if let account { sql += " AND account=?"; args.append(account) }
            if attachmentsOnly {
                sql += " AND EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.mime_type NOT LIKE 'text/calendar%')"
            }
            sql += " ORDER BY date DESC LIMIT \(limit)"
            return query(sql, args, Self.row)
        }
    }

    /// A conversation, oldest first, with bodies. Drafts are left out.
    func thread(_ threadID: String, account: String) -> [Message] {
        sync {
            query("SELECT \(Self.withBody) WHERE messages.account=? AND messages.thread_id=? AND messages.in_drafts = 0 ORDER BY messages.date ASC",
                  [account, threadID], Self.row)
        }
    }

    func count(in mailbox: Mailbox, account: String?, unreadOnly: Bool = false) -> Int {
        sync {
            var sql = "SELECT COUNT(*) FROM messages WHERE \(mailbox.predicate)"
            var args: [Any?] = []
            if unreadOnly { sql += " AND is_unread = 1" }
            if let account { sql += " AND account=?"; args.append(account) }
            return query(sql, args) { $0.int(0) }.first ?? 0
        }
    }

    // MARK: Senders marked Not spam

    /// Remembers, or forgets, senders whose mail on an account belongs in the
    /// Inbox even when the provider files it in Spam.
    func setNotSpam(_ senders: [(account: String, sender: String)], _ notSpam: Bool) {
        guard !senders.isEmpty else { return }
        let sql = notSpam
            ? "INSERT OR IGNORE INTO not_spam_senders(account, sender) VALUES(?,?)"
            : "DELETE FROM not_spam_senders WHERE account=? AND sender=?"
        sync {
            exec("BEGIN")
            for s in senders { run(sql, [s.account, s.sender.lowercased()]) }
            exec("COMMIT")
        }
    }

    /// Spam from senders marked Not spam on the same account.
    func spamFromNotSpamSenders() -> [Message] {
        sync {
            query("""
            SELECT \(Self.summaryColumns) FROM messages WHERE in_spam = 1 AND EXISTS (SELECT 1 FROM not_spam_senders n \
            WHERE n.account = messages.account AND n.sender = lower(messages.from_email))
            """, [], Self.row)
        }
    }

    /// Full-text and structured search over mail saved on this Mac — never the server.
    ///
    /// Searches subject, sender, recipients, attachment filenames (including inline
    /// cloud file chips like Google Drive links) and body. Leading-dot queries like
    /// `.aar` or `.pdf` target file extensions first (via the indexed
    /// `message_attachments` table) and then literal filename mentions, without
    /// matching unrelated words like "Aaron".
    func search(_ text: String, account: String?, unreadOnly: Bool = false, attachmentsOnly: Bool = false, limit: Int = 200) -> [Message] {
        let parsed = SearchQuery.parse(text)
        guard !parsed.isEmpty else { return [] }
        return sync {
            let positiveExts = parsed.extensions.filter { !$0.negated }
            let primary = runSearch(parsed, account: account, unreadOnly: unreadOnly,
                                    attachmentsOnly: attachmentsOnly, extensionMode: .attachments, limit: limit)
            guard !positiveExts.isEmpty,
                  primary.count < limit,
                  positiveExts.allSatisfy({ !$0.strictAttachmentOnly && $0.ext.count >= 2 }) else {
                return primary
            }
            let seen = Set(primary.map(\.id))
            let fallback = runSearch(parsed, account: account, unreadOnly: unreadOnly,
                                     attachmentsOnly: attachmentsOnly, extensionMode: .literalBody,
                                     limit: max(limit, 200))
                .filter { !seen.contains($0.id) }
            if fallback.isEmpty { return primary }
            return Array((primary + fallback).prefix(limit))
        }
    }

    private enum ExtensionSearchMode {
        /// Match extensions against `message_attachments` (MIME + inline cloud chips).
        case attachments
        /// Match extensions against exact FTS token + verified literal `.ext` in subject/body.
        case literalBody
    }

    private func runSearch(_ parsed: SearchQuery, account: String?, unreadOnly: Bool,
                           attachmentsOnly: Bool, extensionMode: ExtensionSearchMode, limit: Int) -> [Message] {
        var ftsClauses: [String] = []
        var whereClauses: [String] = []
        var args: [Any?] = []
        var orderExprs: [String] = []
        var orderArgs: [Any?] = []

        // Positive plain FTS terms (non-filename-substring) and column terms.
        var filenameOrTextTerms: [SearchQuery.Term] = []
        for t in parsed.terms {
            if t.negated {
                if let expr = Self.ftsExpression(t.text, prefix: !t.isPhrase) {
                    whereClauses.append("messages.rowid NOT IN (SELECT rowid FROM message_search WHERE message_search MATCH ?)")
                    args.append(expr)
                }
            } else if t.matchesAttachmentSubstring {
                filenameOrTextTerms.append(t)
            } else if let expr = Self.ftsExpression(t.text, prefix: !t.isPhrase) {
                ftsClauses.append(expr)
            }
        }
        for ct in parsed.columnTerms {
            guard let expr = Self.ftsExpression(ct.text, prefix: !ct.isPhrase) else { continue }
            let scoped = "\(ct.column.rawValue):\(expr)"
            if ct.negated {
                whereClauses.append("messages.rowid NOT IN (SELECT rowid FROM message_search WHERE message_search MATCH ?)")
                args.append(scoped)
            } else {
                ftsClauses.append(scoped)
            }
        }

        // Extension filters.
        let positiveExts = parsed.extensions.filter { !$0.negated }
        let negatedExts = parsed.extensions.filter { $0.negated }

        for ef in negatedExts {
            let (cond, cArgs) = Self.attachmentExtensionSQL(ef)
            whereClauses.append("NOT EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND \(cond))")
            args.append(contentsOf: cArgs)
        }

        switch extensionMode {
        case .attachments:
            for ef in positiveExts {
                let (cond, cArgs) = Self.attachmentExtensionSQL(ef)
                whereClauses.append("EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND \(cond))")
                args.append(contentsOf: cArgs)
            }
            if !positiveExts.isEmpty {
                var exactParts: [String] = []
                for ef in positiveExts {
                    let (cond, cArgs) = Self.attachmentExactExtensionSQL(ef)
                    exactParts.append("EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND \(cond))")
                    orderArgs.append(contentsOf: cArgs)
                }
                orderExprs.append("CASE WHEN \(exactParts.joined(separator: " AND ")) THEN 0 ELSE 1 END ASC")
            }
        case .literalBody:
            for ef in positiveExts {
                // Exact token match (no `*` prefix) so `.aar` never pulls in `Aaron`.
                if let exactToken = Self.ftsExpression(ef.ext, prefix: false) {
                    ftsClauses.append(exactToken)
                }
            }
        }

        // Filename-like terms (`invoice.pdf`, `2026.pdf`, `figma.com`): match either FTS5 or attachment substring.
        for t in filenameOrTextTerms {
            let like = "%\(Self.escapeLike(t.text.lowercased()))%"
            if let expr = Self.ftsExpression(t.text, prefix: true) {
                whereClauses.append("""
                    (messages.rowid IN (SELECT rowid FROM message_search WHERE message_search MATCH ?)
                     OR EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.filename_lower LIKE ? ESCAPE '\\'))
                    """)
                args.append(expr)
                args.append(like)
            } else {
                whereClauses.append("EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.filename_lower LIKE ? ESCAPE '\\')")
                args.append(like)
            }
            orderExprs.append("CASE WHEN EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.filename_lower LIKE ? ESCAPE '\\') THEN 0 ELSE 1 END ASC")
            orderArgs.append(like)
        }

        // Explicit `filename:` filters.
        for ff in parsed.filenames {
            let like = "%\(Self.escapeLike(ff.pattern))%"
            let clause: String
            var fArgs: [Any?] = [like]
            if let ext = SearchQuery.normalizeExtension(ff.pattern), !ext.contains("."), let next = Self.nextPrefix(ext) {
                let exacts = SearchQuery.exactAndAliasExtensions(for: ext)
                let placeholders = exacts.map { _ in "?" }.joined(separator: ",")
                clause = "(ma.filename_lower LIKE ? ESCAPE '\\' OR ma.ext IN (\(placeholders)) OR (ma.ext >= ? AND ma.ext < ?))"
                fArgs.append(contentsOf: exacts)
                fArgs.append(ext)
                fArgs.append(next)
            } else {
                clause = "ma.filename_lower LIKE ? ESCAPE '\\'"
            }
            let prefix = ff.negated ? "NOT EXISTS" : "EXISTS"
            whereClauses.append("\(prefix) (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND \(clause))")
            args.append(contentsOf: fArgs)
        }

        // `has:attachment` / UI attachmentsOnly toggle / `has:drive`.
        let requireAttachment = attachmentsOnly || parsed.hasAttachment == true
        if requireAttachment {
            whereClauses.append("EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.mime_type NOT LIKE 'text/calendar%')")
        } else if parsed.hasAttachment == false {
            whereClauses.append("NOT EXISTS (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.mime_type NOT LIKE 'text/calendar%')")
        }
        if let hasLink = parsed.hasInlineLink {
            let prefix = hasLink ? "EXISTS" : "NOT EXISTS"
            whereClauses.append("\(prefix) (SELECT 1 FROM message_attachments ma WHERE ma.message_id = messages.id AND ma.is_inline_link = 1)")
        }

        // Mailbox scope & trash/spam rules.
        if let scope = parsed.scope {
            if let mailbox = scope.mailbox {
                whereClauses.append("(\(mailbox.predicate))")
            }
        } else {
            whereClauses.append("messages.in_trash = 0 AND messages.in_spam = 0")
        }

        if let account { whereClauses.append("messages.account=?"); args.append(account) }
        if unreadOnly || parsed.isUnread == true { whereClauses.append("messages.is_unread = 1") }
        else if parsed.isUnread == false { whereClauses.append("messages.is_unread = 0") }
        if parsed.isFlagged == true { whereClauses.append("messages.is_flagged = 1") }
        else if parsed.isFlagged == false { whereClauses.append("messages.is_flagged = 0") }
        if let after = parsed.after { whereClauses.append("messages.date >= ?"); args.append(after.timeIntervalSince1970) }
        if let before = parsed.before { whereClauses.append("messages.date < ?"); args.append(before.timeIntervalSince1970) }

        let useFTS = !ftsClauses.isEmpty
        var sql: String
        var finalArgs: [Any?] = []

        switch extensionMode {
        case .attachments:
            if useFTS {
                sql = "SELECT \(Self.summaryColumns) FROM message_search JOIN messages ON messages.rowid = message_search.rowid WHERE message_search MATCH ?"
                finalArgs.append(ftsClauses.joined(separator: " "))
                if !whereClauses.isEmpty { sql += " AND " + whereClauses.joined(separator: " AND ") }
                finalArgs.append(contentsOf: args)
                // Weights: subject=6, sender=3, recipients=3, attachments=8, body=1.
                orderExprs.append("bm25(message_search, 6.0, 3.0, 3.0, 8.0, 1.0) + (julianday('now') - julianday(messages.date, 'unixepoch')) / 365.0 ASC")
            } else {
                guard !whereClauses.isEmpty else { return [] }
                sql = "SELECT \(Self.summaryColumns) FROM messages WHERE " + whereClauses.joined(separator: " AND ")
                finalArgs.append(contentsOf: args)
                orderExprs.append("messages.date DESC")
            }
            sql += " ORDER BY " + orderExprs.joined(separator: ", ") + " LIMIT \(limit)"
            finalArgs.append(contentsOf: orderArgs)
            return query(sql, finalArgs, Self.row)

        case .literalBody:
            guard useFTS else { return [] }
            sql = "SELECT \(Self.withBody) JOIN message_search ON message_search.rowid = messages.rowid WHERE message_search MATCH ?"
            finalArgs.append(ftsClauses.joined(separator: " "))
            if !whereClauses.isEmpty { sql += " AND " + whereClauses.joined(separator: " AND ") }
            finalArgs.append(contentsOf: args)
            orderExprs.append("bm25(message_search, 6.0, 3.0, 3.0, 8.0, 1.0) + (julianday('now') - julianday(messages.date, 'unixepoch')) / 365.0 ASC")
            sql += " ORDER BY " + orderExprs.joined(separator: ", ") + " LIMIT \(limit)"
            finalArgs.append(contentsOf: orderArgs)
            let candidates = query(sql, finalArgs, Self.row)
            return candidates.compactMap { m in
                let allMatch = positiveExts.allSatisfy { ef in
                    SearchIndex.containsLiteralExtension(ef.ext, in: m.subject)
                        || SearchIndex.containsLiteralExtension(ef.ext, in: m.bodyText)
                        || m.attachments.contains { SearchQuery(raw: "", extensions: [ef]).matchesAttachment($0.filename) }
                }
                guard allMatch else { return nil }
                var summary = m
                summary.bodyText = ""
                summary.bodyHTML = nil
                return summary
            }
        }
    }

    /// Splits a term into FTS5-safe tokens wrapped as a quoted phrase (with optional `*` prefix).
    private static func ftsExpression(_ text: String, prefix: Bool) -> String? {
        let pieces = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !pieces.isEmpty else { return nil }
        let phrase = pieces.joined(separator: " ").replacingOccurrences(of: "\"", with: "")
        return prefix ? "\"\(phrase)\"*" : "\"\(phrase)\""
    }

    private static func attachmentExactExtensionSQL(_ ef: SearchQuery.ExtensionFilter) -> (String, [Any?]) {
        if ef.isCompound {
            return ("ma.filename_lower LIKE ? ESCAPE '\\'", ["%.\(escapeLike(ef.ext))"])
        }
        let exacts = SearchQuery.exactAndAliasExtensions(for: ef.ext)
        let placeholders = exacts.map { _ in "?" }.joined(separator: ",")
        return ("ma.ext IN (\(placeholders))", exacts)
    }

    private static func attachmentExtensionSQL(_ ef: SearchQuery.ExtensionFilter) -> (String, [Any?]) {
        if ef.isCompound {
            return ("ma.filename_lower LIKE ? ESCAPE '\\'", ["%.\(escapeLike(ef.ext))"])
        }
        let exacts = SearchQuery.exactAndAliasExtensions(for: ef.ext)
        let placeholders = exacts.map { _ in "?" }.joined(separator: ",")
        if let next = nextPrefix(ef.ext) {
            var args: [Any?] = exacts
            args.append(ef.ext)
            args.append(next)
            return ("(ma.ext IN (\(placeholders)) OR (ma.ext >= ? AND ma.ext < ?))", args)
        }
        return ("ma.ext IN (\(placeholders))", exacts)
    }

    /// Next lexicographic ASCII string for a B-tree prefix range (`ext >= ? AND ext < ?`).
    private static func nextPrefix(_ s: String) -> String? {
        var scalars = Array(s.unicodeScalars)
        guard let last = scalars.popLast(), let incremented = UnicodeScalar(last.value + 1) else { return nil }
        scalars.append(incremented)
        return String(String.UnicodeScalarView(scalars))
    }

    private static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    // MARK: Contacts

    /// Adds what `messages` say about each account's contacts. Runs inside
    /// the caller's transaction.
    @discardableResult
    private func recordContacts(_ messages: [Message]) -> Bool {
        let sightings = messages.flatMap { m in ContactHarvest.sightings(in: m).map { (m.account, $0) } }
        for (key, tally) in ContactTally.tallies(sightings) {
            guard run(Self.recordContactSQL, [
                key.account, key.email, tally.name, ContactSearch.searchText(name: tally.name, email: key.email),
                tally.sentCount, tally.receivedCount, tally.lastContacted.timeIntervalSince1970
            ]) else { return false }
        }
        return true
    }

    /// Counts add up. The newest name seen in mail replaces the one kept,
    /// except a name from the address book, which only an empty one gives way
    /// to. (Every expression reads the row as it was before the update.)
    private static let recordContactSQL = """
    INSERT INTO contacts(account, email, name, search_text, sent_count, received_count, last_contacted)
    VALUES(?,?,?,?,?,?,?)
    ON CONFLICT(account, email) DO UPDATE SET
      sent_count = sent_count + excluded.sent_count,
      received_count = received_count + excluded.received_count,
      last_contacted = MAX(last_contacted, excluded.last_contacted),
      name = CASE WHEN \(takesNewName) THEN excluded.name ELSE name END,
      search_text = CASE WHEN \(takesNewName) THEN excluded.search_text ELSE search_text END
    """

    private static let takesNewName = """
    excluded.name <> '' AND (name = '' OR (in_address_book = 0 AND excluded.last_contacted >= last_contacted))
    """

    /// Replaces an account's address book (its Google Contacts) with
    /// `entries`. Addresses that have left it and were never written to or
    /// heard from are removed; the rest keep their mail history.
    func replaceAddressBook(account: String, entries: [Contact]) {
        sync {
            exec("BEGIN")
            run("UPDATE contacts SET in_address_book = 0 WHERE account=?", [account])
            for entry in entries {
                run(Self.addressBookSQL, [account, entry.email, entry.name,
                                          ContactSearch.searchText(name: entry.name, email: entry.email)])
            }
            run("""
            DELETE FROM contacts WHERE account=? AND in_address_book = 0 AND sent_count = 0 AND received_count = 0
            """, [account])
            exec("COMMIT")
        }
    }

    private static let addressBookSQL = """
    INSERT INTO contacts(account, email, name, search_text, in_address_book) VALUES(?,?,?,?,1)
    ON CONFLICT(account, email) DO UPDATE SET in_address_book = 1,
      name = CASE WHEN excluded.name <> '' THEN excluded.name ELSE name END,
      search_text = CASE WHEN excluded.name <> '' THEN excluded.search_text ELSE search_text END
    """

    /// An account's contacts whose name or address has a word starting with
    /// each word of `query`, best first (`contactRank`).
    func contacts(matching query: String, account: String, limit: Int = 8, now: Date = Date()) -> [Contact] {
        let terms = ContactSearch.terms(query)
        guard !terms.isEmpty else { return [] }
        let filters = terms.map { _ in "search_text LIKE ? ESCAPE '\\'" }.joined(separator: " AND ")
        let t = now.timeIntervalSince1970
        let args: [Any?] = [account] + terms.map { "% \(Self.escapeLike($0))%" } + [t, t, limit]
        return sync {
            self.query("""
            SELECT email, name FROM contacts WHERE account=? AND \(filters)
            ORDER BY \(Self.contactRank) DESC, email LIMIT ?
            """, args) { Contact(email: $0.text(0) ?? "", name: $0.text(1) ?? "") }
        }
    }

    /// Frequency over age: a sent message counts 4, a received one 1, being
    /// in the address book 3; divided by 1 + months since last contact. An
    /// address only in the address book counts as last contacted a year ago.
    /// Both parameters are now, in seconds since 1970.
    private static let contactRank = """
    ((sent_count * 4.0 + received_count + in_address_book * 3.0)
      / (1.0 + MAX(0.0, ? - (CASE WHEN last_contacted > 0 THEN last_contacted ELSE ? - 31536000.0 END)) / 2592000.0))
    """

    // MARK: Codes

    func saveCode(_ c: FoundCode) {
        sync { run("INSERT OR REPLACE INTO codes(message_id, code, sender, account, date) VALUES(?,?,?,?,?)",
                   [c.messageID, c.code, c.sender, c.account, c.date.timeIntervalSince1970]) }
    }

    func recentCodes(limit: Int = 5) -> [FoundCode] {
        sync {
            query("SELECT code, sender, message_id, account, date FROM codes ORDER BY date DESC LIMIT \(limit)") { s in
                FoundCode(code: s.text(0) ?? "", sender: s.text(1) ?? "", messageID: s.text(2) ?? "",
                          account: s.text(3) ?? "", date: Date(timeIntervalSince1970: s.double(4) ?? 0))
            }
        }
    }

    // MARK: Row mapping

    /// Columns as `summaryColumns` lists them, then optionally the body.
    private static func row(_ s: Row) -> Message {
        let roleStart: Int32 = 19
        var roles: Set<MailboxRole> = []
        for (offset, role) in MailboxRole.allCases.enumerated() where s.int(roleStart + Int32(offset)) == 1 {
            roles.insert(role)
        }
        let tagsColumn = roleStart + Int32(MailboxRole.allCases.count)
        let bodyColumn = tagsColumn + 1
        let hasBody = s.columnCount > bodyColumn
        return Message(
            id: s.text(0) ?? "", account: s.text(1) ?? "", threadID: s.text(2) ?? "",
            date: Date(timeIntervalSince1970: s.double(3) ?? 0),
            fromName: s.text(4) ?? "", fromEmail: s.text(5) ?? "",
            to: lines(s.text(6)), cc: lines(s.text(7)),
            replyTo: s.text(8), subject: s.text(9) ?? "", snippet: s.text(10) ?? "",
            bodyText: hasBody ? s.text(bodyColumn) ?? "" : "",
            bodyHTML: hasBody ? s.text(bodyColumn + 1) : nil,
            state: MailState(roles: roles, isUnread: s.int(17) == 1, isFlagged: s.int(18) == 1,
                             tags: Set(lines(s.text(tagsColumn)))),
            attachments: decodeAttachments(s.text(11)),
            category: MailCategory(rawValue: s.text(12) ?? "") ?? .people,
            verified: s.int(13) == 1, messageIDHeader: s.text(14), references: s.text(15),
            listUnsubscribe: s.text(16))
    }

    private static func lines(_ s: String?) -> [String] {
        (s ?? "").split(separator: "\n").map(String.init)
    }

    private static func decodeAttachments(_ s: String?) -> [Attachment] {
        s.flatMap { try? JSONDecoder().decode([Attachment].self, from: Data($0.utf8)) } ?? []
    }

    private static func json(_ values: [String]) -> String {
        (try? JSONEncoder().encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    // MARK: SQLite plumbing

    struct Row {
        let stmt: OpaquePointer?
        var columnCount: Int32 { sqlite3_column_count(stmt) }
        func text(_ i: Int32) -> String? {
            guard sqlite3_column_type(stmt, i) != SQLITE_NULL, let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }
        func double(_ i: Int32) -> Double? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, i)
        }
        func int(_ i: Int32) -> Int { Int(sqlite3_column_int64(stmt, i)) }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepare(_ sql: String, _ args: [Any?]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            NSLog("Mailer: SQL error \(String(cString: sqlite3_errmsg(db))) in \(sql.prefix(80))")
            return nil
        }
        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            switch arg {
            case nil: sqlite3_bind_null(stmt, idx)
            case let v as String: sqlite3_bind_text(stmt, idx, v, -1, Self.transient)
            case let v as Int: sqlite3_bind_int64(stmt, idx, Int64(v))
            case let v as Double: sqlite3_bind_double(stmt, idx, v)
            case let v as Bool: sqlite3_bind_int(stmt, idx, v ? 1 : 0)
            default: sqlite3_bind_text(stmt, idx, "\(arg!)", -1, Self.transient)
            }
        }
        return stmt
    }

    @discardableResult
    private func run(_ sql: String, _ args: [Any?] = []) -> Bool {
        let stmt = prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        guard stmt != nil else { return false }
        if sqlite3_step(stmt) != SQLITE_DONE {
            NSLog("Mailer: SQL step error \(String(cString: sqlite3_errmsg(db)))")
            return false
        }
        return true
    }

    private func query<T>(_ sql: String, _ args: [Any?] = [], _ map: (Row) -> T) -> [T] {
        let stmt = prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(map(Row(stmt: stmt))) }
        return out
    }

    @discardableResult
    private func exec(_ sql: String) -> Bool {
        var err: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK else {
            if let err {
                NSLog("Mailer: SQL exec error \(String(cString: err))")
                sqlite3_free(err)
            }
            return false
        }
        return true
    }
}
