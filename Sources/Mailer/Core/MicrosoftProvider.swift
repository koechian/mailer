import Foundation

/// Where a Microsoft account's sync has reached: each synced folder's ID and
/// the delta link its change feed continues from. Kept as the account's
/// `syncState`.
struct MicrosoftSyncState: Codable, Equatable, Sendable {
    struct Folder: Codable, Equatable, Sendable {
        var id: String
        /// Nil until the folder's feed has been read to its end once.
        var deltaLink: String?
    }

    /// Keyed by the role's raw value (`inbox`, `sent`, …).
    var folders: [String: Folder] = [:]

    subscript(role: MailboxRole) -> Folder? {
        get { folders[role.rawValue] }
        set { folders[role.rawValue] = newValue }
    }

    func role(ofFolder id: String?) -> MailboxRole? {
        guard let id else { return nil }
        return folders.first { $0.value.id == id }.flatMap { MailboxRole(rawValue: $0.key) }
    }

    static func decode(_ json: String?) -> MicrosoftSyncState {
        json.flatMap { try? JSONDecoder().decode(MicrosoftSyncState.self, from: Data($0.utf8)) } ?? MicrosoftSyncState()
    }

    var encoded: String? { (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } }
}

/// A personal Microsoft account (Outlook.com, Hotmail, Live), through
/// Microsoft Graph.
///
/// * **Change feeds per folder.** Graph's delta query reports what was
///   added, changed or removed in one folder since the last call, so each
///   synced folder keeps its own delta link. The Inbox is asked every sync
///   (5 seconds; an empty answer is a few hundred bytes, about 1% of
///   Outlook's request budget), the other folders every 30 seconds. Graph
///   can only push changes to a public web server, which Mailer does not
///   have, so polling is the only way.
/// * **New accounts start empty.** The first read of each folder's feed only
///   records where it ends; nothing in it is downloaded.
/// * **Inbox and Other** follow Outlook's Focused Inbox: Focused is Inbox,
///   Other is Other.
/// * **Messages are downloaded as MIME** and read by the same parser as
///   iCloud mail, so headers, sender tick and categories work the same.
struct MicrosoftProvider: MailProvider {
    let account: String
    var events = SyncEvents()

    private var store: Store { .shared }
    private var api: GraphAPI { GraphAPI(email: account) }

    /// Synced folders by Graph's well-known names.
    static let wellKnownFolders: [(MailboxRole, String)] = [
        (.inbox, "inbox"), (.sent, "sentitems"), (.archive, "archive"),
        (.trash, "deleteditems"), (.spam, "junkemail"), (.drafts, "drafts")
    ]
    private static let otherFolderInterval: TimeInterval = 30

    // MARK: Accounts

    /// Records the synced folders' IDs. Their change feeds are read to the
    /// end on the first sync.
    static func connect(_ profile: MicrosoftProfile) async throws -> Account {
        let api = GraphAPI(email: profile.email)
        let store = Store.shared
        var account = store.accounts().first { $0.email == profile.email } ?? Account(email: profile.email)
        var state = MicrosoftSyncState.decode(account.syncState)
        for (role, name) in wellKnownFolders {
            guard let folder = try? await api.folder(name) else { continue }
            if state[role]?.id != folder.id { state[role] = .init(id: folder.id, deltaLink: nil) }
        }
        guard state[.inbox] != nil else { throw MailerError("Couldn't open the Outlook Inbox for \(profile.email).") }
        account.provider = .microsoft
        account.name = profile.name ?? account.name
        account.syncState = state.encoded
        account.sendAs = [SendAs(email: profile.email, name: profile.name ?? "", isDefault: true)]
        store.save(account)
        return account
    }

    @MainActor func isSignedIn() -> Bool { MicrosoftAuth.shared.hasToken(for: account) }

    func signOut() async { await MicrosoftAuth.shared.signOut(account) }

    /// Nothing to hold open: Graph has no push a Mac app can receive, so the
    /// sync engine's 5-second check is the live connection.
    func watch(onChange: @escaping @Sendable () async -> Void) async {}

    // MARK: Sync

    func synchronise() async throws {
        try await Performance.measure("sync.microsoft") { try await synchroniseOnce() }
    }

    private func synchroniseOnce() async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        var state = MicrosoftSyncState.decode(account.syncState)
        let now = Date()
        var arrived: [Message] = []
        var changed = false
        for (role, _) in Self.wellKnownFolders {
            guard let folder = state[role] else { continue }
            if role != .inbox, now.timeIntervalSince(await MicrosoftClock.shared.lastChecked(account.email, role)) < Self.otherFolderInterval {
                continue
            }
            do {
                let outcome = try await synchronise(role, folder, state: state)
                state[role] = outcome.folder
                arrived += outcome.arrived
                changed = changed || outcome.changed
            } catch GraphError.deltaExpired {
                // Too long since the last read: start the folder's feed again.
                // Its end is recorded without downloading; the Inbox check
                // against Outlook (reconcile) fills any gap.
                Log.warning("microsoft \(account.email): \(role.rawValue) change history expired; starting it again")
                state[role]?.deltaLink = nil
            }
            await MicrosoftClock.shared.noteChecked(account.email, role, at: now)
        }
        saveSyncState(state)
        if changed { await events.storeChanged() }
        // Junk too, so a sign-in code filed there is still found.
        let fresh = arrived.filter { ($0.isInInbox || $0.isInSpam) && $0.date.timeIntervalSinceNow > -15 * 60 }
        if !fresh.isEmpty { await events.mailArrived(fresh) }
    }

    private struct FolderOutcome: Sendable {
        var folder: MicrosoftSyncState.Folder
        var arrived: [Message] = []
        var changed = false
    }

    /// Reads one folder's change feed to its end and applies it. The new
    /// delta link is only kept once everything in the feed was applied, so a
    /// failed download is asked for again next time.
    private func synchronise(_ role: MailboxRole, _ folder: MicrosoftSyncState.Folder,
                             state: MicrosoftSyncState) async throws -> FolderOutcome {
        var outcome = FolderOutcome(folder: folder)
        let pinning = folder.deltaLink == nil
        var page: GraphAPI.Page<GraphAPI.MessageSummary>
        if let link = folder.deltaLink { page = try await api.page(link) } else { page = try await api.delta(folderID: folder.id) }
        var entries: [GraphAPI.MessageSummary] = []
        while true {
            entries += page.value
            if let next = page.nextLink {
                page = try await api.page(next)
            } else {
                outcome.folder.deltaLink = page.deltaLink ?? folder.deltaLink
                break
            }
        }
        // The first read only finds where the feed ends.
        guard !pinning else { return outcome }

        var present: [String: GraphAPI.MessageSummary] = [:]
        var removed: [String] = []
        for entry in entries {
            if entry.removed != nil { removed.append(entry.id) } else { present[entry.id] = entry }
        }
        let local = store.localIDs(account: account, remoteIDs: Array(present.keys) + removed)

        // Known messages: apply their state here, no download.
        for (id, summary) in present {
            guard let localID = local[id], let message = store.message(localID) else { continue }
            let next = Self.state(summary, role: state.role(ofFolder: summary.parentFolderId) ?? role)
            if next != message.state { store.setState(localID, next); outcome.changed = true }
            setPrimary(localID, summary)
        }

        // Unknown messages: download what belongs on screen. New mail in the
        // Inbox or Junk (or moved back to them), and recent Sent and Drafts;
        // older mail filed elsewhere stays on Outlook unless imported.
        let recent = Date().addingTimeInterval(-2 * 86400)
        let wanted = present.values.filter { summary in
            guard local[summary.id] == nil else { return false }
            switch role {
            case .inbox, .spam: return true
            case .sent, .drafts: return (summary.receivedDateTime ?? .distantPast) > recent
            default: return false
            }
        }
        let stored = try await download(wanted, state: state, fallbackRole: role)
        outcome.arrived = stored
        outcome.changed = outcome.changed || !stored.isEmpty

        // Gone from this folder: moved (another folder's feed will say where,
        // perhaps later) or deleted. Asked once each, so a message moved to a
        // folder checked less often is not dropped meanwhile.
        for id in removed where present[id] == nil {
            guard let localID = local[id] else { continue }
            do {
                let summary = try await api.summary(id)
                if let message = store.message(localID) {
                    let next = Self.state(summary, role: state.role(ofFolder: summary.parentFolderId) ?? .archive)
                    if next != message.state { store.setState(localID, next); outcome.changed = true }
                }
            } catch GraphError.notFound {
                store.delete(ids: [localID])
                outcome.changed = true
            }
        }
        return outcome
    }

    static func state(_ summary: GraphAPI.MessageSummary, role: MailboxRole) -> MailState {
        MailState(roles: [role], isUnread: summary.isRead == false, isFlagged: summary.flag?.flagStatus == "flagged",
                  tags: Set(summary.categories ?? []))
    }

    /// Focused Inbox's answer for an Inbox message: Focused is Mailer's
    /// Inbox, Other is Other.
    private func setPrimary(_ localID: String, _ summary: GraphAPI.MessageSummary) {
        guard let classification = summary.inferenceClassification?.lowercased() else { return }
        store.setPrimaryTab([localID: classification == "focused"])
    }

    /// Downloads messages as MIME, four at a time (Outlook's limit per
    /// mailbox), and stores them. Throws after storing the ones that arrived
    /// if any other download failed.
    private func download(_ summaries: [GraphAPI.MessageSummary], state: MicrosoftSyncState,
                          fallbackRole: MailboxRole, progress: (@Sendable (Int) async -> Void)? = nil) async throws -> [Message] {
        guard !summaries.isEmpty else { return [] }
        let api = self.api
        let email = account
        var saved: [Message] = []
        var failure: Error?
        for batch in stride(from: 0, to: summaries.count, by: 4).map({ Array(summaries[$0..<min($0 + 4, summaries.count)]) }) {
            let results = await withTaskGroup(of: Result<FetchedMessage?, Error>.self) { group in
                for summary in batch {
                    group.addTask {
                        do {
                            let raw = try await api.mime(summary.id)
                            let role = state.role(ofFolder: summary.parentFolderId) ?? fallbackRole
                            return .success(MessageParser.parse(mime: raw, remoteID: summary.id,
                                                                threadID: summary.conversationId ?? summary.id,
                                                                state: Self.state(summary, role: role),
                                                                receivedAt: summary.receivedDateTime, account: email))
                        } catch GraphError.notFound {
                            return .success(nil)
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                var collected: [Result<FetchedMessage?, Error>] = []
                for await r in group { collected.append(r) }
                return collected
            }
            var fetched: [FetchedMessage] = []
            for r in results {
                switch r {
                case .success(let m): if let m { fetched.append(m) }
                case .failure(let e): failure = e
                }
            }
            let stored = store.ingest(fetched)
            for (message, summary) in zip(stored, fetched.compactMap { f in summaries.first { $0.id == f.remoteID } }) {
                setPrimary(message.id, summary)
            }
            saved += stored
            await progress?(batch.count)
        }
        if let failure { throw failure }
        return saved
    }

    private func saveSyncState(_ state: MicrosoftSyncState) {
        guard var latest = store.accounts().first(where: { $0.email == account }), latest.syncState != state.encoded else { return }
        latest.syncState = state.encoded
        store.save(latest)
    }

    // MARK: Safety net

    /// Compares the Mac's Inbox with Outlook's newest 200 and repairs any
    /// difference, Focused Inbox's answers included.
    func reconcile() async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        let state = MicrosoftSyncState.decode(account.syncState)
        guard let inbox = state[.inbox], inbox.deltaLink != nil else { return }
        let listed = try await api.messages(folderID: inbox.id, since: nil).value
        let byID = Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let known = store.localIDs(account: self.account, remoteIDs: Array(byID.keys))
        var changed = false
        for (id, localID) in known {
            guard let summary = byID[id], let message = store.message(localID) else { continue }
            let next = Self.state(summary, role: .inbox)
            if next != message.state { store.setState(localID, next); changed = true }
            setPrimary(localID, summary)
        }
        let missing = listed.filter { known[$0.id] == nil }.prefix(40)
        changed = !(try await download(Array(missing), state: state, fallbackRole: .inbox)).isEmpty || changed

        // In the Mac's Inbox, not in Outlook's newest 200: ask where it went.
        let oldest = listed.compactMap(\.receivedDateTime).min() ?? .distantPast
        let local = store.messages(in: .inbox, account: self.account, limit: 400) + store.messages(in: .other, account: self.account, limit: 400)
        let remoteOf = store.remoteIDs(for: local.map(\.id))
        for message in local where message.date >= oldest {
            guard let remote = remoteOf[message.id], byID[remote] == nil else { continue }
            do {
                let summary = try await api.summary(remote)
                store.setState(message.id, Self.state(summary, role: state.role(ofFolder: summary.parentFolderId) ?? .archive))
            } catch GraphError.notFound {
                store.delete(ids: [message.id])
            }
            changed = true
        }
        if changed { await events.storeChanged() }
    }

    // MARK: Import of older mail

    func importMessages(since: Date?, progress: (@Sendable (SyncEngine.ImportProgress) async -> Void)?) async throws -> Int {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return 0 }
        let state = MicrosoftSyncState.decode(account.syncState)
        var wanted: [(MailboxRole, GraphAPI.MessageSummary)] = []
        for role in [MailboxRole.inbox, .archive, .sent] {
            guard let folder = state[role] else { continue }
            var page = try await api.messages(folderID: folder.id, since: since, top: 500)
            while true {
                let known = store.localIDs(account: self.account, remoteIDs: page.value.map(\.id))
                wanted += page.value.filter { known[$0.id] == nil }.map { (role, $0) }
                guard let next = page.nextLink else { break }
                page = try await api.page(next)
            }
        }
        let total = wanted.count
        let counter = ImportCounter()
        await progress?(SyncEngine.ImportProgress(done: 0, total: total))
        for chunk in stride(from: 0, to: wanted.count, by: 40).map({ Array(wanted[$0..<min($0 + 40, wanted.count)]) }) {
            _ = try await download(chunk.map(\.1), state: state, fallbackRole: chunk.first?.0 ?? .archive) { n in
                await progress?(SyncEngine.ImportProgress(done: await counter.add(n), total: total))
            }
            await events.storeChanged()
        }
        return total
    }

    private actor ImportCounter {
        var done = 0
        func add(_ n: Int) -> Int { done += n; return done }
    }

    func completeThread(_ threadID: String) async throws {
        guard let account = store.accounts().first(where: { $0.email == self.account }) else { return }
        let state = MicrosoftSyncState.decode(account.syncState)
        let listed = try await api.conversation(threadID).value
        let known = store.localIDs(account: self.account, remoteIDs: listed.map(\.id))
        let saved = try await download(listed.filter { known[$0.id] == nil }, state: state, fallbackRole: .archive)
        if !saved.isEmpty { await events.storeChanged() }
    }

    func searchRemote(_ query: SearchQuery, limit: Int) async throws -> Int {
        let q = query.graphQuery()
        guard !q.isEmpty,
              let account = store.accounts().first(where: { $0.email == self.account }) else { return 0 }
        let state = MicrosoftSyncState.decode(account.syncState)
        let listed = try await api.search(query: q, top: limit).value
        let known = store.localIDs(account: self.account, remoteIDs: listed.map(\.id))
        let missing = Array(listed.filter { known[$0.id] == nil }.prefix(limit))
        guard !missing.isEmpty else { return 0 }
        let saved = try await download(missing, state: state, fallbackRole: .archive)
        if !saved.isEmpty { await events.storeChanged() }
        return saved.count
    }

    // MARK: Changes

    /// One folder per message, as with IMAP.
    func normalised(_ state: MailState, to: [String]) -> MailState { IMAPMapping.normalised(state) }

    func push(from old: MailState, to new: MailState, remoteID: String) async throws {
        let readChanged = old.isUnread != new.isUnread
        let flagChanged = old.isFlagged != new.isFlagged
        if readChanged || flagChanged {
            try await api.update(remoteID, isRead: readChanged ? !new.isUnread : nil, flagged: flagChanged ? new.isFlagged : nil)
        }
        let target = IMAPMapping.role(of: new)
        guard target != IMAPMapping.role(of: old),
              let name = Self.wellKnownFolders.first(where: { $0.0 == target })?.1 else { return }
        // Immutable IDs survive the move, so the Mac's copy needs no re-pointing.
        try await api.move(remoteID, to: name)
    }

    // MARK: Sending

    /// Sends the MIME message as it is; Outlook files it in Sent Items. It
    /// goes out from the account's own address: Graph does not document
    /// sending from an Outlook.com alias.
    func send(_ mime: Data, threadID: String?) async throws {
        try await api.sendMIME(mime)
    }

    func saveDraft(_ draft: Draft, replyToRemoteID: String?, replacingRemoteID: String?) async throws -> SavedDraft {
        let payload = Self.draftPayload(draft)
        let saved: GraphAPI.CreatedMessage
        if let replacingRemoteID {
            do {
                saved = try await api.updateDraft(replacingRemoteID, payload)
            } catch GraphError.notFound {
                saved = try await createFreshDraft(draft, payload: payload, replyToRemoteID: replyToRemoteID)
            }
        } else {
            saved = try await createFreshDraft(draft, payload: payload, replyToRemoteID: replyToRemoteID)
        }
        return SavedDraft(remoteID: saved.id, threadID: saved.conversationId ?? draft.threadID, draftID: saved.id)
    }

    private func createFreshDraft(_ draft: Draft, payload: GraphAPI.DraftPayload, replyToRemoteID: String?) async throws -> GraphAPI.CreatedMessage {
        if let replyToRemoteID {
            let reply = try await api.createReplyDraft(to: replyToRemoteID, all: !Draft.split(draft.cc).isEmpty)
            return try await api.updateDraft(reply.id, payload)
        }
        return try await api.createDraft(payload)
    }

    static func draftPayload(_ draft: Draft) -> GraphAPI.DraftPayload {
        func recipients(_ field: String) -> [GraphAPI.DraftPayload.Recipient] {
            Draft.split(field).map { raw in
                let (name, email) = MessageParser.splitAddress(raw)
                return .init(emailAddress: .init(address: email, name: name.isEmpty ? nil : name))
            }
        }
        let hasMarkdown = ComposeMarkdown.hasFormatting(draft.body)
        return GraphAPI.DraftPayload(
            subject: draft.subject,
            body: .init(contentType: hasMarkdown ? "html" : "text",
                        content: hasMarkdown ? ComposeMarkdown.html(draft.body) : draft.body),
            toRecipients: recipients(draft.to),
            ccRecipients: recipients(draft.cc)
        )
    }

    func deleteDraft(remoteID: String, draftID: String?) async throws {
        do { try await api.deleteMessage(draftID ?? remoteID) }
        catch GraphError.notFound {}
    }

    func attachmentData(_ attachment: Attachment, remoteID: String) async throws -> Data {
        let raw = try await api.mime(remoteID)
        guard let part = MIMEParser.parse(raw).part(section: attachment.partID) else {
            throw MailerError("\(attachment.filename) is no longer in Outlook.")
        }
        return part.body
    }
}

/// When each Microsoft account's folders other than the Inbox were last
/// checked, across the provider values the sync engine makes per call.
actor MicrosoftClock {
    static let shared = MicrosoftClock()
    private var checked: [String: Date] = [:]

    func lastChecked(_ email: String, _ role: MailboxRole) -> Date { checked["\(email)|\(role.rawValue)"] ?? .distantPast }
    func noteChecked(_ email: String, _ role: MailboxRole, at date: Date) { checked["\(email)|\(role.rawValue)"] = date }
}
