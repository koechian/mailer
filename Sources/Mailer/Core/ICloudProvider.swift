import Foundation

/// An iCloud Mail account, over IMAP (imap.mail.me.com) and SMTP
/// (smtp.mail.me.com), signed in with an app-specific password.
///
/// * **Folders, not labels.** Inbox, Sent, Archive, Trash, Junk and Drafts
///   are synced; each message is in one of them. Archiving moves a message
///   to Archive.
/// * **New accounts start empty**, as with Gmail: connecting records each
///   folder's next UID, and only mail after it is downloaded unless older
///   mail is imported.
/// * **Cheap checks.** Every sync asks the Inbox's counters (one STATUS on
///   a connection kept open) and opens the folder only when something
///   changed: new UIDs are downloaded, CONDSTORE reports flag changes since
///   the last mod-sequence, and a smaller message count triggers a deletion
///   check. Other folders are checked every 30 seconds; an IDLE connection
///   on the Inbox calls for a sync the moment mail lands.
/// * **Everything goes to the Inbox.** iCloud does not expose its
///   categories over IMAP, so nothing is split off to Other.
struct ICloudProvider: MailProvider {
    let account: String
    var events = SyncEvents()

    private var store: Store { .shared }
    private var session: ICloudSession { .shared(account) }

    /// The folders kept in step, the Inbox first.
    static let syncedRoles: [MailboxRole] = [.inbox, .sent, .archive, .trash, .spam, .drafts]
    /// Folders an import brings older mail in from.
    private static let importedRoles: [MailboxRole] = [.inbox, .archive, .sent]
    private static let otherFolderInterval: TimeInterval = 30
    /// Mail fetched in one FETCH: at most this many messages, or this many
    /// bytes, whichever comes first.
    private static let batchCount = 25
    private static let batchBytes = 8_000_000

    // MARK: Accounts

    /// Saves the sign-in and pins each folder's starting point. Nothing older
    /// is fetched here.
    static func connect(email: String, name: String?, credentials: ICloudCredentials) async throws -> Account {
        let email = email.lowercased()
        let client = try await credentials.openConnection(email: email)
        defer { Task { await client.disconnect() } }
        let folders = IMAPMapping.folders(try await client.listMailboxes())
        let store = Store.shared
        var account = store.accounts().first { $0.email == email } ?? Account(email: email)
        var state = ICloudSyncState.decode(account.syncState)
        for role in syncedRoles {
            guard let name = folders[role] else { continue }
            let status = try await client.status(name)
            // A folder already being synced (signing in again) keeps its place.
            if let saved = state[role], saved.name == name, saved.uidValidity == status.uidValidity { continue }
            state[role] = .init(name: name, uidValidity: status.uidValidity, uidNext: status.uidNext,
                                highestModseq: status.highestModseq, messages: status.exists)
        }
        credentials.save(for: email)
        account.provider = .icloud
        account.name = name?.isEmpty == false ? name : account.name
        account.syncState = state.encoded
        account.sendAs = [SendAs(email: email, name: account.name ?? "", isDefault: true)]
        store.save(account)
        return account
    }

    @MainActor func isSignedIn() -> Bool { ICloudCredentials.load(account) != nil }

    func signOut() async {
        ICloudCredentials.delete(account)
        await session.disconnect()
    }

    func watch(onChange: @escaping @Sendable () async -> Void) async {
        let email = account
        await LiveWatcher(email: email, open: {
            guard let credentials = ICloudCredentials.load(email) else {
                throw MailerError("\(email) is signed out.")
            }
            return try await credentials.openConnection(email: email)
        }, renewal: 5 * 60, onChange: onChange).run()
    }

    // MARK: Sync

    func synchronise() async throws {
        try await Performance.measure("sync.icloud") { try await synchroniseOnce() }
    }

    private func synchroniseOnce() async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        let before = ICloudSyncState.decode(account.syncState)
        let now = Date()
        var due: [MailboxRole] = []
        for role in Self.syncedRoles where before[role] != nil {
            let last = await session.lastChecked[role] ?? .distantPast
            if role == .inbox || now.timeIntervalSince(last) >= Self.otherFolderInterval { due.append(role) }
        }
        let provider = self
        let roles = due
        let outcome = try await session.run { client in
            var state = before
            var arrived: [Message] = []
            var changed = false
            for role in roles {
                guard let saved = state[role] else { continue }
                let result = try await provider.synchronise(role, saved, client: client)
                state[role] = result.folder
                arrived += result.arrived
                changed = changed || result.changed
            }
            return (state, arrived, changed)
        }
        for role in due { await session.noteChecked(role, at: now) }
        if outcome.0 != before { saveSyncState(outcome.0) }
        if outcome.2 { await events.storeChanged() }
        let fresh = outcome.1.filter { ($0.isInInbox || $0.isInSpam) && $0.date.timeIntervalSinceNow > -15 * 60 }
        if !fresh.isEmpty { await events.mailArrived(fresh) }
    }

    private struct FolderOutcome: Sendable {
        var folder: ICloudSyncState.Folder
        var arrived: [Message] = []
        var changed = false
    }

    /// Brings one folder up to date. Must run inside `session.run`.
    private func synchronise(_ role: MailboxRole, _ saved: ICloudSyncState.Folder, client: IMAPClient) async throws -> FolderOutcome {
        let status = try await client.status(saved.name)
        let prefix = IMAPRemoteID.prefix(folder: saved.name, uidValidity: saved.uidValidity)
        var folder = saved
        folder.messages = status.exists

        guard status.uidValidity == saved.uidValidity else {
            // The folder was recreated or renumbered: every UID held for it
            // is meaningless. Forget them and start again from now.
            let held = store.remoteIDs(account: account, prefix: prefix)
            store.delete(ids: Array(held.values))
            Log.warning("icloud \(account): \(saved.name) changed UIDVALIDITY; starting it again from now")
            return FolderOutcome(folder: .init(name: saved.name, uidValidity: status.uidValidity, uidNext: status.uidNext,
                                               highestModseq: status.highestModseq, messages: status.exists),
                                 changed: !held.isEmpty)
        }

        let hasNew = status.uidNext > saved.uidNext
        let hasFlagChanges = status.highestModseq.map { $0 > (saved.highestModseq ?? 0) } ?? false
        let shrank = status.exists < saved.messages
        guard hasNew || hasFlagChanges || shrank else { return FolderOutcome(folder: folder) }

        try await client.select(saved.name)
        var outcome = FolderOutcome(folder: folder)
        if hasNew {
            let listed = try await client.fetch(set: "\(saved.uidNext):*", items: "UID FLAGS RFC822.SIZE")
                .filter { ($0.uid ?? 0) >= saved.uidNext }
            let held = store.remoteIDs(account: account, prefix: prefix)
            let unknown = listed.filter { held[remoteID(in: saved, uid: $0.uid ?? 0)] == nil }
            let stored = try await download(unknown, from: saved, role: role, client: client)
            outcome.arrived = stored
            outcome.changed = outcome.changed || !stored.isEmpty
            let highest = listed.compactMap(\.uid).max() ?? 0
            outcome.folder.uidNext = max(status.uidNext, highest &+ 1)
        }
        if hasFlagChanges, let since = saved.highestModseq, saved.uidNext > 1 {
            let edits = try await client.fetch(set: "1:\(saved.uidNext - 1)", items: "UID FLAGS", changedSince: since)
            outcome.changed = applyFlags(edits, folder: saved, role: role) || outcome.changed
        }
        if shrank {
            outcome.changed = try await pruneDeleted(saved, client: client) || outcome.changed
        }
        outcome.folder.highestModseq = status.highestModseq
        return outcome
    }

    private func remoteID(in folder: ICloudSyncState.Folder, uid: UInt32) -> String {
        IMAPRemoteID(folder: folder.name, uidValidity: folder.uidValidity, uid: uid).encoded
    }

    /// Applies flag changes to the messages the Mac holds. True if any changed.
    private func applyFlags(_ edits: [IMAPFetchedMessage], folder: ICloudSyncState.Folder, role: MailboxRole) -> Bool {
        let byRemote = Dictionary(edits.compactMap { m in m.uid.map { (remoteID(in: folder, uid: $0), m) } },
                                  uniquingKeysWith: { _, last in last })
        let local = store.localIDs(account: account, remoteIDs: Array(byRemote.keys))
        var changed = false
        for (remote, id) in local {
            guard let flags = byRemote[remote]?.flags, let message = store.message(id) else { continue }
            let state = IMAPMapping.state(flags: flags, role: role)
            if state != message.state { store.setState(id, state); changed = true }
        }
        return changed
    }

    /// Deletes from the Mac what is no longer in the folder (deleted, or
    /// moved elsewhere by another device; a moved message comes back as new
    /// mail in its new folder). The folder must be selected. True if any.
    private func pruneDeleted(_ folder: ICloudSyncState.Folder, client: IMAPClient) async throws -> Bool {
        let held = store.remoteIDs(account: account, prefix: IMAPRemoteID.prefix(folder: folder.name, uidValidity: folder.uidValidity))
        guard !held.isEmpty else { return false }
        let present = Set(try await client.searchUIDs("ALL"))
        let gone = held.filter { remote, _ in IMAPRemoteID(encoded: remote).map { !present.contains($0.uid) } ?? false }
        store.delete(ids: Array(gone.values))
        return !gone.isEmpty
    }

    /// Downloads whole messages in batches and stores each batch as it
    /// arrives. The folder must be selected. A failure throws after the
    /// batches before it are stored, so the folder's position is not moved
    /// past mail that never arrived.
    private func download(_ listed: [IMAPFetchedMessage], from folder: ICloudSyncState.Folder, role: MailboxRole,
                          client: IMAPClient, threadID forcedThread: String? = nil,
                          progress: (@Sendable (Int) async -> Void)? = nil) async throws -> [Message] {
        var saved: [Message] = []
        var threads: [String: String] = [:]   // Message-ID → conversation, for replies in the same batch
        for batch in Self.batches(listed) {
            let fetched = try await client.fetch(batch, items: "UID FLAGS INTERNALDATE BODY.PEEK[]")
            var parsed: [FetchedMessage] = []
            for m in fetched {
                guard let uid = m.uid, let raw = m.sections["BODY[]"] else { continue }
                var f = MessageParser.parse(mime: raw, remoteID: remoteID(in: folder, uid: uid), threadID: "",
                                            state: IMAPMapping.state(flags: m.flags ?? [], role: role),
                                            receivedAt: m.internalDate, account: account,
                                            trustedAuthServers: ["icloud.com"])
                f.message.threadID = forcedThread ?? conversation(of: raw, fallback: f.remoteID, batch: threads)
                if let id = f.message.messageIDHeader.flatMap({ IMAPMapping.messageIDs(in: $0).first }) {
                    threads[id] = f.message.threadID
                }
                parsed.append(f)
            }
            saved += store.ingest(parsed)
            await progress?(batch.count)
        }
        return saved
    }

    /// The conversation a message belongs to: that of the nearest message it
    /// answers that is on the Mac (or earlier in this download), otherwise
    /// the root of its References.
    private func conversation(of raw: Data, fallback: String, batch: [String: String]) -> String {
        let headers = MIMEParser.headerMap(MIMEParser.parse(headerOnly(raw)).headers)
        let referenced = IMAPMapping.referencedMessageIDs(headers: headers)
        if let inBatch = referenced.lazy.compactMap({ batch[$0] }).first { return inBatch }
        if let known = store.threadID(account: account, messageIDs: referenced) { return known }
        return IMAPMapping.rootThreadID(headers: headers, fallback: fallback)
    }

    /// The header block of a raw message, so finding its conversation does
    /// not parse the body a second time.
    private func headerOnly(_ raw: Data) -> Data {
        for separator in [Data("\r\n\r\n".utf8), Data("\n\n".utf8)] {
            if let r = raw.range(of: separator) { return raw[raw.startIndex..<r.upperBound] }
        }
        return raw
    }

    /// Splits messages into FETCH batches by count and size.
    private static func batches(_ listed: [IMAPFetchedMessage]) -> [[UInt32]] {
        var out: [[UInt32]] = []
        var current: [UInt32] = []
        var bytes = 0
        for m in listed {
            guard let uid = m.uid else { continue }
            let size = m.size ?? 0
            if !current.isEmpty, current.count >= batchCount || bytes + size > batchBytes {
                out.append(current)
                current = []
                bytes = 0
            }
            current.append(uid)
            bytes += size
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private func saveSyncState(_ state: ICloudSyncState) {
        // Read again just before writing, so a change made meanwhile (an
        // import finishing) is not overwritten with an older copy.
        guard var latest = store.accounts().first(where: { $0.email == account }) else { return }
        latest.syncState = state.encoded
        store.save(latest)
    }

    // MARK: Safety net

    /// Removes mail deleted or moved elsewhere: the Inbox on every run (two
    /// minutes), the other folders every ten.
    func reconcile() async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        let state = ICloudSyncState.decode(account.syncState)
        let now = Date()
        var due: [MailboxRole] = []
        for role in Self.syncedRoles where state[role] != nil {
            let last = await session.lastDeletionCheck[role] ?? .distantPast
            if role == .inbox || now.timeIntervalSince(last) >= 600 { due.append(role) }
        }
        let provider = self
        let roles = due
        let changed = try await session.run { client in
            var changed = false
            for role in roles {
                guard let folder = state[role] else { continue }
                let status = try await client.select(folder.name)
                guard status.uidValidity == folder.uidValidity else { continue }   // the next sync starts it again
                changed = try await provider.pruneDeleted(folder, client: client) || changed
            }
            return changed
        }
        for role in due { await session.noteDeletionCheck(role, at: now) }
        if changed { await events.storeChanged() }
    }

    // MARK: Import of older mail

    /// Downloads older mail from the Inbox, Archive and Sent on a connection
    /// of its own, so new mail keeps arriving on the shared one while it
    /// works.
    func importMessages(since: Date?, progress: (@Sendable (SyncEngine.ImportProgress) async -> Void)?) async throws -> Int {
        guard let account = store.accounts().first(where: { $0.email == self.account }),
              let credentials = ICloudCredentials.load(self.account) else { return 0 }
        let state = ICloudSyncState.decode(account.syncState)
        let client = try await credentials.openConnection(email: self.account)
        defer { Task { await client.disconnect() } }

        let criteria = since.map { "SINCE \(IMAPMapping.searchDate($0))" } ?? "ALL"
        var plan: [(MailboxRole, ICloudSyncState.Folder, [IMAPFetchedMessage])] = []
        for role in Self.importedRoles {
            guard let saved = state[role] else { continue }
            let status = try await client.select(saved.name)
            let folder = ICloudSyncState.Folder(name: saved.name, uidValidity: status.uidValidity, uidNext: status.uidNext,
                                                highestModseq: status.highestModseq, messages: status.exists)
            let held = store.remoteIDs(account: self.account, prefix: IMAPRemoteID.prefix(folder: folder.name, uidValidity: folder.uidValidity))
            let uids = try await client.searchUIDs(criteria).filter { held[remoteID(in: folder, uid: $0)] == nil }
            guard !uids.isEmpty else { continue }
            // Sizes, so batches stay small; newest first.
            let listed = try await client.fetch(uids, items: "UID RFC822.SIZE").sorted { ($0.uid ?? 0) > ($1.uid ?? 0) }
            plan.append((role, folder, listed))
        }
        let total = plan.reduce(0) { $0 + $1.2.count }
        let counter = ImportCounter()
        await progress?(SyncEngine.ImportProgress(done: 0, total: total))
        for (role, folder, listed) in plan {
            try await client.select(folder.name)
            _ = try await download(listed, from: folder, role: role, client: client) { count in
                let done = await counter.add(count)
                await progress?(SyncEngine.ImportProgress(done: done, total: total))
                await events.storeChanged()
            }
        }
        return total
    }

    private actor ImportCounter {
        var done = 0
        func add(_ n: Int) -> Int { done += n; return done }
    }

    /// Fetches the messages a conversation refers to that the Mac lacks,
    /// from the Inbox, Archive and Sent, by Message-ID.
    func completeThread(_ threadID: String) async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        let state = ICloudSyncState.decode(account.syncState)
        let messages = store.thread(threadID, account: self.account)
        let present = Set(messages.compactMap(\.messageIDHeader))
        let wanted = Array(Set(messages.flatMap { IMAPMapping.messageIDs(in: $0.references ?? "") }).subtracting(present).prefix(10))
        guard !wanted.isEmpty else { return }
        // OR HEADER Message-ID a OR HEADER Message-ID b HEADER Message-ID c
        let terms = wanted.map { "HEADER Message-ID \(IMAPClient.quoted($0))" }
        let criteria = terms.dropLast().reduce(terms.last!) { "OR \($1) \($0)" }
        let provider = self
        let saved = try await session.run { client in
            var saved: [Message] = []
            for role in Self.importedRoles {
                guard let folder = state[role] else { continue }
                let status = try await client.select(folder.name)
                guard status.uidValidity == folder.uidValidity else { continue }
                let held = provider.store.remoteIDs(account: provider.account,
                                                    prefix: IMAPRemoteID.prefix(folder: folder.name, uidValidity: folder.uidValidity))
                let uids = try await client.searchUIDs(criteria).filter { held[provider.remoteID(in: folder, uid: $0)] == nil }
                guard !uids.isEmpty else { continue }
                let listed = try await client.fetch(uids, items: "UID RFC822.SIZE")
                saved += try await provider.download(listed, from: folder, role: role, client: client, threadID: threadID)
            }
            return saved
        }
        if !saved.isEmpty { await events.storeChanged() }
    }

    func searchRemote(_ query: SearchQuery, limit: Int) async throws -> Int {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return 0 }
        let state = ICloudSyncState.decode(account.syncState)
        let criteria = query.imapCriteria()
        let roles: [MailboxRole]
        switch query.scope {
        case .inbox, .other: roles = [.inbox]
        case .sent: roles = [.sent]
        case .drafts: roles = [.drafts]
        case .archive: roles = [.archive]
        case .trash: roles = [.trash]
        case .spam: roles = [.spam]
        case .pinned, .anywhere, nil: roles = Self.importedRoles
        }
        let provider = self
        let saved = try await session.run { client in
            var saved: [Message] = []
            var remaining = limit
            for role in roles where remaining > 0 {
                guard let folder = state[role] else { continue }
                let status = try await client.select(folder.name)
                guard status.uidValidity == folder.uidValidity else { continue }
                let held = provider.store.remoteIDs(account: provider.account,
                                                    prefix: IMAPRemoteID.prefix(folder: folder.name, uidValidity: folder.uidValidity))
                let uids = try await client.searchUIDs(criteria)
                    .filter { held[provider.remoteID(in: folder, uid: $0)] == nil }
                    .sorted(by: >)
                let slice = Array(uids.prefix(remaining))
                guard !slice.isEmpty else { continue }
                let listed = try await client.fetch(slice, items: "UID RFC822.SIZE")
                let downloaded = try await provider.download(listed, from: folder, role: role, client: client)
                saved += downloaded
                remaining -= downloaded.count
            }
            return saved
        }
        if !saved.isEmpty { await events.storeChanged() }
        return saved.count
    }

    // MARK: Changes

    func normalised(_ state: MailState, to: [String]) -> MailState { IMAPMapping.normalised(state) }

    /// Sets changed flags, then moves the message if its folder changed, and
    /// points the Mac's copy at its UID in the new folder. All inside the
    /// session, so a sync cannot see the moved message before it is
    /// re-pointed and download it as new mail.
    func push(from old: MailState, to new: MailState, remoteID: String) async throws {
        guard let remote = IMAPRemoteID(encoded: remoteID),
              let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        var state = ICloudSyncState.decode(account.syncState)
        let flags = IMAPMapping.flagChanges(from: old, to: new)
        let targetRole = IMAPMapping.role(of: new)
        let moving = targetRole != IMAPMapping.role(of: old)
        let provider = self
        let folders = state
        let created = try await session.run { client -> ICloudSyncState.Folder? in
            try await client.select(remote.folder)
            try await client.store([remote.uid], add: true, flags: flags.add)
            try await client.store([remote.uid], add: false, flags: flags.remove)
            guard moving else { return nil }
            var created: ICloudSyncState.Folder?
            var target = folders[targetRole]?.name
            if target == nil, targetRole == .archive {
                // A new iCloud account has no Archive until mail is first archived.
                try await client.create("Archive")
                let status = try await client.status("Archive")
                created = .init(name: "Archive", uidValidity: status.uidValidity, uidNext: status.uidNext,
                                highestModseq: status.highestModseq, messages: status.exists)
                target = "Archive"
            }
            guard let target else { throw MailerError("This iCloud account has no \(targetRole.rawValue) folder.") }
            if let moved = try await client.move([remote.uid], to: target), let uid = moved.uids[remote.uid] {
                provider.store.remap(account: provider.account, from: remoteID,
                                     to: IMAPRemoteID(folder: target, uidValidity: moved.uidValidity, uid: uid).encoded)
            }
            return created
        }
        if let created {
            state[.archive] = created
            saveSyncState(state)
        }
    }

    // MARK: Sending

    /// Sends over SMTP, then makes sure a copy is in Sent: iCloud may file
    /// one itself (reports differ), so Mailer looks for it by Message-ID a
    /// few seconds later and saves one only if it is missing.
    func send(_ mime: Data, threadID: String?) async throws {
        guard let credentials = ICloudCredentials.load(account) else {
            throw MailerError("\(account) is signed out. Sign in again from Settings.")
        }
        let headers = MIMEParser.headerMap(MIMEParser.parse(mime).headers)
        let from = SMTPClient.address(headers["from"] ?? account)
        let recipients = (MessageParser.addressList(headers["to"]) + MessageParser.addressList(headers["cc"]))
            .map(SMTPClient.address).filter { !$0.isEmpty }
        let smtp = SMTPClient(host: ICloudCredentials.smtpHost, username: credentials.smtpUsername(account: account),
                              password: credentials.password)
        try await smtp.send(mime, from: from, to: recipients)

        guard let messageID = headers["message-id"],
              let sent = ICloudSyncState.decode(store.accounts().first { $0.email == account }?.syncState)[.sent] else { return }
        let session = self.session
        let email = account
        Task.detached {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            do {
                try await session.run { client in
                    try await client.select(sent.name)
                    let found = try await client.searchUIDs("HEADER Message-ID \(IMAPClient.quoted(messageID))")
                    if found.isEmpty { try await client.append(mime, to: sent.name, flags: ["\\Seen"]) }
                }
            } catch {
                Log.warning("icloud \(email): couldn't check for the sent copy — \(error.localizedDescription)")
            }
        }
    }

    func saveDraft(_ draft: Draft, replyToRemoteID: String?, replacingRemoteID: String?) async throws -> SavedDraft {
        guard let accountRow = store.accounts().first(where: { $0.email == self.account }) else {
            throw MailerError("\(account) is not connected.")
        }
        var state = ICloudSyncState.decode(accountRow.syncState)
        let mime = try draft.mime()
        let messageID = draft.messageID
        let existing = replacingRemoteID.flatMap(IMAPRemoteID.init(encoded:))
        let folderName = state[.drafts]?.name ?? "Drafts"
        let hasFolder = state[.drafts] != nil

        let result = try await session.run { client -> (remoteID: String, created: ICloudSyncState.Folder?) in
            var created: ICloudSyncState.Folder?
            if !hasFolder {
                try? await client.create(folderName)
                let status = try await client.status(folderName)
                created = .init(name: folderName, uidValidity: status.uidValidity, uidNext: status.uidNext,
                                highestModseq: status.highestModseq, messages: status.exists)
            }
            let appended = try await client.append(mime, to: folderName, flags: ["\\Draft", "\\Seen"])
            if let existing {
                try await client.select(existing.folder)
                try await client.store([existing.uid], add: true, flags: ["\\Deleted"])
                try await client.expunge([existing.uid])
            }
            if let appended {
                return (IMAPRemoteID(folder: folderName, uidValidity: appended.uidValidity, uid: appended.uid).encoded, created)
            }
            let status = try await client.select(folderName)
            let uid = try await client.searchUIDs("HEADER Message-ID \(IMAPClient.quoted(messageID))").last ?? status.uidNext
            return (IMAPRemoteID(folder: folderName, uidValidity: status.uidValidity, uid: uid).encoded, created)
        }
        if let created = result.created {
            state[.drafts] = created
            saveSyncState(state)
        }
        return SavedDraft(remoteID: result.remoteID, threadID: draft.threadID, draftID: nil)
    }

    func deleteDraft(remoteID: String, draftID: String?) async throws {
        guard let remote = IMAPRemoteID(encoded: remoteID) else { return }
        try await session.run { client in
            try await client.select(remote.folder)
            try await client.store([remote.uid], add: true, flags: ["\\Deleted"])
            try await client.expunge([remote.uid])
        }
    }

    /// One attachment, fetched by its MIME section: the part's own header
    /// (for its transfer encoding) and its content, rather than the whole
    /// message.
    func attachmentData(_ attachment: Attachment, remoteID: String) async throws -> Data {
        guard let remote = IMAPRemoteID(encoded: remoteID) else { throw MailerError("\(attachment.filename) can't be downloaded.") }
        let section = attachment.partID
        return try await session.run { client in
            try await client.select(remote.folder)
            if section.isEmpty || section == "1" || !section.allSatisfy({ $0.isNumber || $0 == "." }) {
                // A single-part message has no part header of its own: parse it whole.
                guard let raw = try await client.fetch([remote.uid], items: "UID BODY.PEEK[]").first?.sections["BODY[]"],
                      let part = MIMEParser.parse(raw).part(section: section.isEmpty ? "1" : section)
                else { throw MailerError("\(attachment.filename) is no longer on iCloud.") }
                return part.body
            }
            let fetched = try await client.fetch([remote.uid], items: "UID BODY.PEEK[\(section).MIME] BODY.PEEK[\(section)]").first
            guard let body = fetched?.sections["BODY[\(section)]"] else {
                throw MailerError("\(attachment.filename) is no longer on iCloud.")
            }
            let header = MIMEParser.headerMap(MIMEParser.parse(fetched?.sections["BODY[\(section).MIME]"] ?? Data()).headers)
            return MIMEParser.decodeTransfer(body, encoding: header["content-transfer-encoding"])
        }
    }
}

extension ICloudCredentials {
    /// SMTP signs in with a whole address. A user name without a domain is
    /// the part before the @ of the account's @icloud.com, @me.com or
    /// @mac.com address.
    func smtpUsername(account: String) -> String {
        guard !username.contains("@") else { return username }
        let domain = account.split(separator: "@").last.map(String.init) ?? "icloud.com"
        return ["icloud.com", "me.com", "mac.com"].contains(domain) ? "\(username)@\(domain)" : "\(username)@icloud.com"
    }
}
