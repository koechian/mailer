import AppKit
import Observation
import SwiftUI

/// One row of the message list.
enum ListItem: Identifiable, Equatable {
    case section(String)
    /// A conversation: its newest message here, how many it holds, whether
    /// any of it is unread.
    case thread(Message, count: Int, unread: Bool)

    var id: String {
        switch self {
        case .section(let s): "s:\(s)"
        case .thread(let m, _, _): "t:\(m.account):\(m.threadID)"
        }
    }
}

struct Toast: Equatable, Identifiable {
    let id = UUID()
    var text: String
    var actionTitle: String = "Undo"
    var isUndo: Bool = true
    var action: (() -> Void)?

    var undo: (() -> Void)? { isUndo ? action : nil }

    init(text: String, undo: (() -> Void)? = nil) {
        self.text = text
        self.actionTitle = "Undo"
        self.isUndo = true
        self.action = undo
    }

    init(text: String, actionTitle: String, action: @escaping () -> Void) {
        self.text = text
        self.actionTitle = actionTitle
        self.isUndo = false
        self.action = action
    }

    static func == (a: Toast, b: Toast) -> Bool { a.id == b.id }
}

@MainActor
@Observable
final class AppModel {

    static let shared = AppModel()

    let store = Store.shared
    let isDemo = ProcessInfo.processInfo.environment["MAILER_DEMO"] == "1"

    // MARK: State

    enum ServerSearchState: Equatable {
        case idle
        case searching
        case done(added: Int)
        case failed(String)
    }

    var accounts: [Account] = []
    /// nil = every account together.
    var accountFilter: String? { didSet { resetServerSearch(); reload() } }
    var mailbox: Mailbox = .inbox { didSet { selecting = false; reload() } }
    /// A bucket opened from the Inbox ("Notifications"), or the Pinned stack.
    var searchText = "" { didSet { resetServerSearch(); reload() } }
    var unreadOnly = false { didSet { reload() } }
    var attachmentsOnly = false { didSet { reload() } }
    private(set) var serverSearch: ServerSearchState = .idle
    var searching: Bool { serverSearch == .searching }
    private var serverSearchTask: Task<Void, Never>?

    private(set) var items: [ListItem] = []
    private(set) var counts: [Mailbox: Int] = [:]
    private(set) var totalInMailbox = 0
    var selection: String? { didSet { loadThread() } }
    private(set) var thread: [Message] = []
    var composing: Draft?
    var toast: Toast?
    var lastSync: Date?
    var importProgress: [String: SyncEngine.ImportProgress] = [:]
    var codes: [FoundCode] = []
    var error: String?
    var addingAccount = false
    /// A new version is downloaded and installs when Mailer quits.
    var updateReady: Updates.Ready?
    /// Local MCP server state, shown in Settings → MCP Server.
    private(set) var mcpRunning = false
    private(set) var mcpActivePort: UInt16 = 0
    private(set) var mcpError: String?
    /// Accounts with no Google sign-in (revoked, expired, or issued to
    /// another Google project). Settings offers to sign them in again.
    private(set) var signedOut: Set<String> = []
    /// The menu bar icon: shown for five minutes after new Primary mail or a
    /// code arrives, then gone. See `MenuIconClock`.
    private(set) var menuIcon = MenuIconClock()
    var menuIconVisible: Bool { menuIcon.visible }
    /// The new Primary mail the menu lists while the icon is up, newest first.
    private(set) var recentMail: [Message] = []
    private var menuIconTimer: Task<Void, Never>?
    /// Set by the window when it first appears; reopens it after a close.
    var openMainWindow: (() -> Void)?


    private var pendingSends: [UUID: Task<Void, Never>] = [:]
    private var reloadScheduled = false

    // MARK: Start

    func start() {
        if isDemo { DemoData.seedIfEmpty(store) }
        accounts = store.accounts()
        codes = store.recentCodes()
        reload()
        // Demo only: a shorter icon window, so the timing can be watched.
        if isDemo, let s = ProcessInfo.processInfo.environment["MAILER_MENU_ICON_SECONDS"].flatMap(Double.init) {
            menuIcon.length = s
        }
        Notifier.shared.setUp()
        Notifier.shared.open = { [weak self] account, id in self?.open(account: account, messageID: id) }
        Notifier.shared.openDraft = { [weak self] account, id in self?.openDraft(account: account, messageID: id) }
        Notifier.shared.foundCode = { [weak self] code in
            self?.codes.insert(code, at: 0)
            self?.codes = Array((self?.codes ?? []).prefix(5))
            self?.showCodeIcon()
        }
        Notifier.shared.newMail = { [weak self] messages in self?.showMailIcon(messages) }
        // Once the code is copied — from the notification or the menu — the
        // code's part is done. New mail, if any, keeps the icon up.
        Notifier.shared.copied = { [weak self] in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 600_000_000)
                self?.codeCopied()
            }
        }
        syncMCPServer()
        guard !isDemo else {
            lastSync = Date()
            simulateArrivalIfAsked()
            return
        }
        Task {
            await SyncEngine.shared.setHandlers(
                onNewMail: { messages in
                    await MainActor.run {
                        let accounts = AppModel.shared.accounts
                        Notifier.shared.handle(messages, accounts: accounts)
                    }
                },
                onStoreChanged: {
                    await MainActor.run {
                        AppModel.shared.rescueNotSpam()
                        AppModel.shared.scheduleReload()
                    }
                })
            await SyncEngine.shared.startLive(for: accounts.map(\.email))
            Avatars.shared.requestContactsAccessIfUseful(accounts: accounts)
            await SyncEngine.shared.syncAll()
            await SyncEngine.shared.reconcileAll()
            lastSync = Date()
            await AddressBook.shared.refreshIfDue(accounts)
        }
        // Ask Gmail what changed every 5 seconds, beside the IMAP IDLE ping.
        // Measured on 2026-11-12: Gmail's IDLE ping came 7–47 s after a
        // message landed, and sometimes not at all, while a history check saw
        // it within the 5 s window. One history call per account costs 2 of
        // Gmail's 250 quota units a second, so this stays far inside the free
        // limits; it also catches changes outside the Inbox (sent from the
        // phone, archived on the web).
        Task {
            var tick = 0
            while true {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await SyncEngine.shared.syncAll()
                // Every two minutes, check the Inbox against Gmail itself, and
                // copy any address book a day old (`AddressBook`).
                tick += 1
                if tick % 24 == 0 {
                    await SyncEngine.shared.reconcileAll()
                    await AddressBook.shared.refreshIfDue(accounts)
                }
                lastSync = Date()
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task {
                await SyncEngine.shared.syncAll()
                await SyncEngine.shared.reconcileAll()
            }
        }
    }

    // MARK: Accounts

    /// Google sign-in, then the account starts empty and goes live. The
    /// caller asks about importing older mail afterwards.
    func connectAccount() async -> Account? {
        addingAccount = true
        defer { addingAccount = false }
        do {
            let profile = try await GoogleAuth.shared.signIn()
            let account = try await SyncEngine.shared.connect(profile)
            accounts = store.accounts()
            await SyncEngine.shared.startLive(for: accounts.map(\.email))
            Task { await AddressBook.shared.refresh(account) }
            lastSync = Date()
            reload()
            return account
        } catch is CancellationError {
            return nil
        } catch {
            Log.error("adding an account failed", error)
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Microsoft sign-in (Outlook.com, Hotmail, Live), then the account
    /// starts empty and goes live. With `existing`, signs that account in
    /// again: its mail and sync position stay.
    func connectMicrosoft(existing: Account? = nil) async -> Account? {
        addingAccount = true
        defer { addingAccount = false }
        do {
            let profile = try await MicrosoftAuth.shared.signIn(hint: existing?.email)
            if let existing, existing.email != profile.email {
                throw MailerError("That was \(profile.email). Sign in as \(existing.email) to reconnect it.")
            }
            let account = try await MicrosoftProvider.connect(profile)
            accounts = store.accounts()
            refreshSignedOut()
            await SyncEngine.shared.startLive(for: accounts.map(\.email))
            Task { await AddressBook.shared.refresh(account) }
            Avatars.shared.requestContactsAccessIfUseful(accounts: accounts)
            await SyncEngine.shared.sync(profile.email)
            lastSync = Date()
            reload()
            return account
        } catch is CancellationError {
            return nil
        } catch {
            Log.error("adding a Microsoft account failed", error)
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Checks an iCloud app-specific password by signing in, then connects
    /// the account: it starts empty and goes live, like a Gmail account.
    /// Signing an existing account in again keeps its mail and sync position.
    /// Throws a readable error for the sign-in sheet to show.
    func connectICloud(email: String, appleAccount: String?, password: String, name: String?) async throws -> Account {
        addingAccount = true
        defer { addingAccount = false }
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let password = password.trimmingCharacters(in: .whitespaces)
        do {
            let credentials = try await ICloudCredentials.verify(email: email, username: appleAccount, password: password)
            let account = try await ICloudProvider.connect(email: email, name: name, credentials: credentials)
            accounts = store.accounts()
            refreshSignedOut()
            await SyncEngine.shared.stopLive(email)
            await SyncEngine.shared.startLive(for: accounts.map(\.email))
            Avatars.shared.requestContactsAccessIfUseful(accounts: accounts)
            await SyncEngine.shared.sync(email)
            lastSync = Date()
            reload()
            return account
        } catch IMAPError.authFailed {
            throw MailerError("iCloud didn't accept that password. Use an app-specific password from account.apple.com, not your Apple Account password.")
        } catch {
            Log.error("adding iCloud account \(email) failed", error)
            throw error
        }
    }

    func refreshSignedOut() {
        signedOut = Set(accounts.filter { !MailProviders.make($0).isSignedIn() }.map(\.email))
    }

    /// Signs an existing account in again. Its mail and sync position stay,
    /// so it catches up from where it stopped; nothing is imported.
    func signInAgain(_ account: Account) async {
        addingAccount = true
        defer { addingAccount = false }
        do {
            let profile = try await GoogleAuth.shared.signIn(hint: account.email)
            _ = try await SyncEngine.shared.connect(profile)
            accounts = store.accounts()
            refreshSignedOut()
            // Its live connection may be waiting out a two-minute retry.
            await SyncEngine.shared.stopLive(profile.email)
            await SyncEngine.shared.startLive(for: accounts.map(\.email))
            await SyncEngine.shared.sync(profile.email)
            await SyncEngine.shared.reconcile(profile.email)
            lastSync = Date()
            reload()
        } catch is CancellationError {
            return
        } catch {
            Log.error("signing \(account.email) in again failed", error)
            self.error = error.localizedDescription
        }
    }

    enum ImportRange: String, CaseIterable, Identifiable {
        case none, week, month, quarter, year, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: "Don't import"
            case .week: "Last 7 days"
            case .month: "Last 30 days"
            case .quarter: "Last 3 months"
            case .year: "Last year"
            case .all: "Everything"
            }
        }
        /// The oldest arrival time to import; nil imports everything.
        var since: Date? {
            let calendar = Calendar.current
            let now = Date()
            switch self {
            case .none, .all: return nil
            case .week: return calendar.date(byAdding: .day, value: -7, to: now)
            case .month: return calendar.date(byAdding: .day, value: -30, to: now)
            case .quarter: return calendar.date(byAdding: .month, value: -3, to: now)
            case .year: return calendar.date(byAdding: .year, value: -1, to: now)
            }
        }
    }

    func startImport(_ email: String, range: ImportRange) {
        guard range != .none else { return }
        importProgress[email] = .init(done: 0, total: 0)
        Task {
            do {
                try await SyncEngine.shared.importMessages(email, since: range.since) { p in
                    await MainActor.run { AppModel.shared.importProgress[email] = p }
                }
                if var a = store.accounts().first(where: { $0.email == email }) {
                    a.importedSince = range == .all ? .distantPast : Date()
                    store.save(a)
                }
            } catch {
                Log.error("import for \(email) stopped", error)
                self.error = "Import stopped: \(error.localizedDescription)"
            }
            importProgress[email] = nil
            reload()
        }
    }

    func remove(_ account: Account) async {
        await SyncEngine.shared.stopLive(account.email)
        await MailProviders.make(account).signOut()
        store.removeAccount(account.email)
        accounts = store.accounts()
        if accountFilter == account.email { accountFilter = nil }
        reload()
    }

    func account(_ email: String) -> Account? { accounts.first { $0.email == email } }

    /// The provider that serves an account's mail.
    func provider(_ email: String) -> any MailProvider {
        account(email).map { MailProviders.make($0) } ?? MailProviders.make(email)
    }

    /// The rail's Inbox and account icons: straight to that Inbox (all
    /// accounts when nil), leaving search, select mode or another tab.
    func showInbox(account: String?) {
        searchText = ""
        selecting = false
        if accountFilter != account { accountFilter = account }
        if mailbox != .inbox { mailbox = .inbox } else { reload() }
    }

    // MARK: List

    /// Coalesces bursts of store changes (an import page, a sync) into one
    /// reload per run-loop turn.
    func scheduleReload() {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.reloadScheduled = false
            self?.reload()
        }
    }

    func reload() {
        let interval = Performance.begin("list.reload")
        defer { interval.end(["mailbox": mailbox.rawValue, "search": searchText.isEmpty ? "no" : "yes"]) }
        let account = accountFilter
        for box in Mailbox.allCases {
            counts[box] = box == .inbox || box == .other
                ? store.count(in: box, account: account, unreadOnly: true)
                : box == .drafts || box == .spam ? store.count(in: box, account: account) : 0
        }
        totalInMailbox = store.count(in: mailbox, account: account)

        let query = searchText.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty {
            let parsed = SearchQuery.parse(query)
            let hits = store.search(query, account: account, unreadOnly: unreadOnly, attachmentsOnly: attachmentsOnly)
            items = threads(hits, search: parsed).map { .thread($0.0, count: $0.1, unread: $0.2) }
            keepSelectionValid()
            return
        }

        // One list per mailbox, every email in it, newest first. The Inbox
        // is everything in Gmail's Inbox from every account — people,
        // notifications, newsletters, invitations together (owner,
        // 2026-11-12: "I have to look to different areas"; the Spark groups
        // and then rail icons were both tried and dropped).
        var messages = store.messages(in: mailbox, account: account, attachmentsOnly: attachmentsOnly)
        if unreadOnly { messages = messages.filter(\.isUnread) }
        items = withSections(threads(messages))
        keepSelectionValid()
        if selection != nil { thread = currentThread() }
    }

    // MARK: Server search

    private var searchableAccounts: [Account] {
        accounts.filter { a in
            (accountFilter == nil || a.email == accountFilter) && !signedOut.contains(a.email)
        }
    }

    var canSearchServer: Bool { !isDemo && !searchableAccounts.isEmpty }

    var serverSearchLabel: String {
        let providers = Set(searchableAccounts.map(\.provider))
        if providers.count == 1, let only = providers.first {
            return "Search older mail on \(only.title)"
        }
        return "Search older mail on server"
    }

    private func resetServerSearch() {
        serverSearchTask?.cancel()
        serverSearchTask = nil
        if serverSearch != .idle { serverSearch = .idle }
    }

    /// Queries the connected mail provider(s) for mail not yet saved on this Mac,
    /// ingests any matches into the local store, and refreshes the results.
    func searchServer() {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, canSearchServer else { return }
        var parsed = SearchQuery.parse(query)
        if unreadOnly && parsed.isUnread == nil { parsed.isUnread = true }
        if attachmentsOnly && parsed.hasAttachment == nil { parsed.hasAttachment = true }
        guard !parsed.isEmpty else { return }

        let targetEmails = searchableAccounts.map(\.email)
        serverSearchTask?.cancel()
        serverSearch = .searching
        serverSearchTask = Task { [weak self] in
            do {
                let added = try await SyncEngine.shared.searchRemote(parsed, accounts: targetEmails, limit: 40)
                guard !Task.isCancelled, let self,
                      self.searchText.trimmingCharacters(in: .whitespaces) == query else { return }
                self.serverSearch = .done(added: added)
                self.reload()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self,
                      self.searchText.trimmingCharacters(in: .whitespaces) == query else { return }
                self.serverSearch = .failed(error.localizedDescription)
            }
        }
    }

    /// One entry per conversation, newest first.
    private func threads(_ messages: [Message], search: SearchQuery? = nil) -> [(Message, Int, Bool)] {
        var order: [String] = []
        var groups: [String: [Message]] = [:]
        for m in messages {
            let key = "\(m.account):\(m.threadID)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(m)
        }
        return order.compactMap { key in
            // Search returns best match first, so pick the newest by date.
            guard let list = groups[key], var newest = list.max(by: { $0.date < $1.date }) else { return nil }
            if let search {
                // Surface matching attachments from any matched message in the thread.
                var seen: Set<String> = []
                var combined: [Attachment] = []
                for m in list {
                    for a in m.attachments where !a.filename.isEmpty && !a.mimeType.hasPrefix("text/calendar") {
                        let k = "\(a.filename.lowercased())::\(a.size)"
                        if seen.insert(k).inserted { combined.append(a) }
                    }
                }
                let matching = combined.filter { search.matchesAttachment($0.filename) }
                if !matching.isEmpty {
                    let rest = combined.filter { !search.matchesAttachment($0.filename) }
                    newest.attachments = matching + rest
                } else if newest.attachments.isEmpty && !combined.isEmpty {
                    newest.attachments = combined
                }
            }
            return (newest, list.count, list.contains(where: \.isUnread))
        }
    }

    private func withSections(_ threads: [(Message, Int, Bool)]) -> [ListItem] {
        var out: [ListItem] = []
        var last = ""
        for t in threads {
            let s = When.section(t.0.date)
            if s != last { out.append(.section(s)); last = s }
            out.append(.thread(t.0, count: t.1, unread: t.2))
        }
        return out
    }

    private func keepSelectionValid() {
        guard let selection else { return }
        let present = items.contains { if case .thread(let m, _, _) = $0 { return m.id == selection || m.threadID == thread.first?.threadID }; return false }
        if !present && !thread.isEmpty && store.message(selection) == nil { self.selection = nil }
    }

    var threadIDsInList: [Message] {
        items.compactMap { if case .thread(let m, _, _) = $0 { return m }; return nil }
    }

    // MARK: Reading

    private func currentThread() -> [Message] {
        guard let selection, let m = store.message(selection) else { return [] }
        return store.thread(m.threadID, account: m.account)
    }

    private func loadThread() {
        thread = Performance.measure("reader.thread_query") { currentThread() }
        guard let first = thread.last else { return }
        ReaderTiming.began(threadID: first.threadID, messages: thread.count,
                           withHTML: thread.filter { !($0.bodyHTML ?? "").isEmpty }.count)
        // A conversation that arrived as a lone reply: fetch the rest.
        if thread.count == 1, first.references != nil, !isDemo {
            Task { await SyncEngine.shared.completeThread(first.threadID, email: first.account) }
        }
        commit(changes(thread.filter(\.isUnread)) { $0.isUnread = false })
    }

    /// Brings the window forward, reopening it if it was closed.
    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains("main") == true }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
        }
    }

    // MARK: Menu bar icon

    /// A code arrived: the icon is up for five minutes, or until it's copied.
    func showCodeIcon() {
        menuIcon.code(at: Date())
        refreshMenuIcon()
        Log.write("menu bar icon: code, up for \(Int(menuIcon.length)) s")
    }

    /// New Primary mail arrived: the icon is up for five minutes from the
    /// latest one.
    func showMailIcon(_ messages: [Message]) {
        guard !messages.isEmpty else { return }
        let fresh = messages.sorted { $0.date > $1.date }
        recentMail = Array((fresh + recentMail.filter { old in !fresh.contains { $0.id == old.id } }).prefix(5))
        menuIcon.mail(at: Date())
        refreshMenuIcon()
        Log.write("menu bar icon: \(messages.count) new Primary email(s), up for \(Int(menuIcon.length)) s")
    }

    func codeCopied() {
        guard menuIcon.showsCode else { return }
        menuIcon.codeDone()
        refreshMenuIcon()
    }

    /// "Hide this icon", or the icon dragged off the menu bar.
    func hideMenuIcon() {
        guard menuIcon.visible else { return }
        menuIcon.clear()
        refreshMenuIcon()
    }

    /// Drops what has run out, then wakes at the next deadline to look again.
    private func refreshMenuIcon() {
        // Write only on a real change: every write redraws the menu bar.
        var clock = menuIcon
        clock.expire(at: Date())
        if clock != menuIcon { menuIcon = clock }
        if !menuIcon.showsMail, !recentMail.isEmpty { recentMail = [] }
        menuIconTimer?.cancel()
        guard let next = menuIcon.nextChange else { return }
        menuIconTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.05))
            guard !Task.isCancelled else { return }
            self?.refreshMenuIcon()
        }
    }

    /// Demo only: `MAILER_SIMULATE_MAIL=<seconds>` and
    /// `MAILER_SIMULATE_CODE=<seconds>` hand one sample email (a plain one,
    /// or the sign-in code) to the new-mail path after a delay, so the menu
    /// bar icon can be tested without sending real mail.
    private func simulateArrivalIfAsked() {
        let env = ProcessInfo.processInfo.environment
        let inbox = store.messages(in: .inbox, account: nil, limit: 50).compactMap { store.message($0.id) }
        func hasCode(_ m: Message) -> Bool { CodeFinder.find(subject: m.subject, text: m.bodyText, html: m.bodyHTML) != nil }
        for (key, wantsCode) in [("MAILER_SIMULATE_MAIL", false), ("MAILER_SIMULATE_CODE", true)] {
            guard let s = env[key].flatMap(Double.init) else { continue }
            guard let sample = inbox.first(where: { hasCode($0) == wantsCode }) else {
                Log.write("demo: no sample email for \(key)"); continue
            }
            Task {
                try? await Task.sleep(for: .seconds(s))
                Log.write("demo: simulating an arrival from \(sample.senderLabel)")
                var m = sample
                m.id = "simulated-\(UUID().uuidString)"
                m.date = Date()
                Notifier.shared.handle([m], accounts: accounts)
            }
        }
    }

    func open(account: String, messageID: String) {
        showMainWindow()
        searchText = ""
        if let m = store.message(messageID) {
            mailbox = m.isInInbox ? .inbox : m.isInSpam ? .spam : .archive
            selection = messageID
        }
    }

    func select(_ item: ListItem) {
        switch item {
        case .thread(let m, _, _):
            if mailbox == .drafts || m.state.roles.contains(.drafts) {
                openDraft(m)
            } else {
                selection = m.id
            }
        case .section: break
        }
    }

    /// Opens a saved draft in `ComposeView`, bringing Mailer to the front when
    /// triggered from a notification or external action.
    func openDraft(account: String, messageID: String) {
        showMainWindow()
        searchText = ""
        mailbox = .drafts
        if let full = store.message(messageID) { openDraft(full) }
    }

    func openDraft(_ m: Message) {
        guard let full = store.message(m.id) else { return }
        let acc = account(full.account) ?? Account(email: full.account)
        composing = Draft.fromDraftMessage(full, account: acc, remoteDraftID: store.remoteDraftID(for: full.id))
    }

    func move(_ delta: Int) {
        let list = threadIDsInList
        guard !list.isEmpty else { return }
        let idx = list.firstIndex { $0.id == selection || $0.threadID == thread.first?.threadID } ?? (delta > 0 ? -1 : list.count)
        let next = max(0, min(list.count - 1, idx + delta))
        selection = list[next].id
    }

    // MARK: Actions (on screen first, the provider in the background)

    var selectedThread: [Message] { thread }

    func archive() { archive(thread) }
    func archive(_ messages: [Message], title: String = "Archived") {
        act(on: messages, title: title) { $0.roles.subtract([.inbox]); $0.roles.insert(.archive) }
    }
    func moveToInbox() {
        act(on: thread, title: "Moved to Inbox") { $0.roles.subtract([.trash, .spam, .archive]); $0.roles.insert(.inbox) }
    }
    /// Back to the Inbox, and the senders with it: their later mail that the
    /// provider files in Spam is moved to the Inbox too (`rescueNotSpam`).
    func markNotSpam() {
        let senders = Self.senders(of: thread)
        store.setNotSpam(senders, true)
        act(on: thread, title: "Not spam", undo: { [weak self] in self?.store.setNotSpam(senders, false) }) {
            $0.roles.subtract([.trash, .spam, .archive]); $0.roles.insert(.inbox)
        }
    }
    func markSpam() {
        // Forgotten first, or the next sync would move the mail straight back.
        store.setNotSpam(Self.senders(of: thread), false)
        act(on: thread, title: "Marked as spam") { $0.roles.subtract([.inbox, .archive]); $0.roles.insert(.spam) }
    }

    /// Who wrote a conversation's messages, apart from the account itself.
    private static func senders(of messages: [Message]) -> [(account: String, sender: String)] {
        messages.filter { !$0.isSent && !$0.fromEmail.isEmpty }.map { ($0.account, $0.fromEmail) }
    }

    /// Moves spam from senders marked Not spam to the Inbox. Runs after every
    /// sync. Each message is tried once per run of the app: if the provider
    /// refuses the move, the next sync files it back in Spam, and trying again
    /// would fail, and report the failure, after every sync.
    func rescueNotSpam() {
        let found = store.spamFromNotSpamSenders().filter { !rescued.contains($0.id) }
        guard !found.isEmpty else { return }
        rescued.formUnion(found.map(\.id))
        commit(changes(found) { $0.roles.remove(.spam); $0.roles.insert(.inbox) })
    }
    @ObservationIgnored private var rescued: Set<String> = []

    func trash() { trash(thread) }
    func trash(_ messages: [Message], title: String = "Moved to Trash") {
        act(on: messages, title: title) { $0.roles.subtract([.inbox, .archive]); $0.roles.insert(.trash) }
    }

    func toggleUnread() {
        guard !thread.isEmpty else { return }
        if thread.contains(where: \.isUnread) { commit(changes(thread) { $0.isUnread = false }) }
        else if let last = thread.last { commit(changes([last]) { $0.isUnread = true }) }
    }

    func togglePin() {
        guard let last = thread.last else { return }
        let pinned = thread.contains(where: \.isFlagged)
        if pinned { commit(changes(thread) { $0.isFlagged = false }) }
        else { commit(changes([last]) { $0.isFlagged = true }) }
        toast = Toast(text: pinned ? "Unpinned" : "Pinned")
    }

    /// Moves messages somewhere (archive, Trash, back to the Inbox) with a
    /// toast whose Undo puts back exactly what each message had.
    private func act(on messages: [Message], title: String, undo: @escaping () -> Void = {}, _ edit: (inout MailState) -> Void) {
        guard !messages.isEmpty else { return }
        // Only the open conversation moves the reader on; a swiped or batch
        // row elsewhere in the list leaves what you're reading alone.
        let wasOpen = isOpen(messages)
        if wasOpen { advanceSelection() }
        let made = changes(messages, edit)
        let request = commit(made)
        toast = Toast(text: title) { [weak self] in
            guard let self else { return }
            // Wait for the original change to reach the provider first; sent
            // in parallel, the undo could land before it and be overwritten.
            self.commit(made.map(\.reversed), after: request)
            undo()
            if wasOpen { self.selection = messages.last?.id }
            self.reload()
        }
    }

    /// One message's state before and after an action.
    private struct StateChange: Sendable {
        let id: String
        let account: String
        let before: MailState
        let after: MailState
        var reversed: StateChange { StateChange(id: id, account: account, before: after, after: before) }
    }

    /// What an edit does to each message, as the provider will report it.
    /// Messages it leaves as they were are dropped.
    private func changes(_ messages: [Message], _ edit: (inout MailState) -> Void) -> [StateChange] {
        let providers = Dictionary(accounts.map { ($0.email, MailProviders.make($0)) }, uniquingKeysWith: { first, _ in first })
        return messages.compactMap { m in
            var state = m.state
            edit(&state)
            state = (providers[m.account] ?? MailProviders.make(m.account)).normalised(state, to: m.to)
            return state == m.state ? nil : StateChange(id: m.id, account: m.account, before: m.state, after: state)
        }
    }

    /// Shows the changes at once, then sends them to the provider, after an
    /// earlier request has finished when one is given.
    @discardableResult
    private func commit(_ changes: [StateChange], after earlier: Task<Void, Never>? = nil) -> Task<Void, Never>? {
        guard !changes.isEmpty else { return nil }
        for c in changes { store.setState(c.id, c.after) }
        scheduleReload()
        guard !isDemo else { return nil }
        let providers = Dictionary(accounts.map { ($0.email, MailProviders.make($0)) }, uniquingKeysWith: { first, _ in first })
        return Task {
            await earlier?.value
            // Read after the earlier change has finished: moving an IMAP
            // message gives it a new provider ID, which an Undo must use.
            let remote = store.remoteIDs(for: changes.map(\.id))
            for c in changes {
                guard let remoteID = remote[c.id] else { continue }
                let provider = providers[c.account] ?? MailProviders.make(c.account)
                do { try await provider.push(from: c.before, to: c.after, remoteID: remoteID) }
                catch { self.error = "Couldn't update \(self.account(c.account)?.provider.title ?? "your mail"): \(error.localizedDescription)" }
            }
        }
    }

    private func isOpen(_ messages: [Message]) -> Bool {
        guard let open = thread.first else { return false }
        return messages.contains { $0.account == open.account && $0.threadID == open.threadID }
    }

    // MARK: Swipe and batch

    /// A conversation in the list, as a stable key.
    static func key(_ m: Message) -> String { "\(m.account):\(m.threadID)" }

    /// Every message of a conversation that belongs to the list being shown.
    private func messages(ofThreadKeys keys: Set<String>) -> [Message] {
        threadIDsInList.filter { keys.contains(Self.key($0)) }
            .flatMap { store.thread($0.threadID, account: $0.account) }
    }

    func swipeArchive(_ m: Message) { archive(messages(ofThreadKeys: [Self.key(m)])) }
    func swipeTrash(_ m: Message) { trash(messages(ofThreadKeys: [Self.key(m)])) }

    /// Selecting several conversations at once. Off while `selecting` is false.
    var selecting = false { didSet { if !selecting { batch = []; batchAnchor = nil } } }
    var batch: Set<String> = []
    private var batchAnchor: String?

    /// Click toggles one; Shift-click selects the range from the last click.
    func toggleBatch(_ m: Message, range: Bool = false) {
        selecting = true
        let key = Self.key(m)
        let keys = threadIDsInList.map(Self.key)
        if range, let anchor = batchAnchor, let a = keys.firstIndex(of: anchor), let b = keys.firstIndex(of: key) {
            batch.formUnion(keys[min(a, b)...max(a, b)])
        } else if batch.contains(key) {
            batch.remove(key)
        } else {
            batch.insert(key)
        }
        batchAnchor = key
    }

    func selectAll() {
        selecting = true
        let all = Set(threadIDsInList.map(Self.key))
        batch = batch == all ? [] : all
    }

    func batchArchive() {
        let n = batch.count
        archive(messages(ofThreadKeys: batch), title: "Archived \(n) conversation\(n == 1 ? "" : "s")")
        selecting = false
    }

    func batchTrash() {
        let n = batch.count
        trash(messages(ofThreadKeys: batch), title: "Moved \(n) conversation\(n == 1 ? "" : "s") to Trash")
        selecting = false
    }

    func batchMarkRead() {
        commit(changes(messages(ofThreadKeys: batch).filter(\.isUnread)) { $0.isUnread = false })
        selecting = false
    }

    /// After archiving, the next conversation down opens — the Spark flow.
    private func advanceSelection() {
        let list = threadIDsInList
        guard let idx = list.firstIndex(where: { $0.threadID == thread.first?.threadID }) else { selection = nil; return }
        let next = idx + 1 < list.count ? list[idx + 1] : (idx > 0 ? list[idx - 1] : nil)
        selection = next?.id
    }

    // MARK: Writing

    func compose() {
        guard let account = account(accountFilter ?? "") ?? accounts.first else { return }
        let from = account.sendAs.first ?? SendAs(email: account.email, name: account.name ?? "", isDefault: true)
        composing = Draft(account: account.email, from: from)
    }

    func reply(all: Bool = false, prefill: String? = nil) {
        guard let m = thread.last, let account = account(m.account) else { return }
        var draft = Draft.reply(to: m, all: all, account: account)
        if let prefill { draft.body = prefill + draft.body }
        composing = draft
    }

    // MARK: Suggested replies

    /// Suggestions per message id, so reopening a conversation is instant.
    private(set) var suggestions: [String: [String]] = [:]
    private var suggesting: Set<String> = []

    /// The message a reply would answer: the newest one, when it's from
    /// someone else and is a person writing (not a notification).
    func replyTarget(in messages: [Message]) -> Message? {
        guard let last = messages.last, last.category == .people else { return nil }
        let mine = Set(accounts.flatMap { [$0.email] + $0.sendAs.map(\.email) })
        return mine.contains(last.fromEmail) ? nil : last
    }

    func loadSuggestions(for m: Message) {
        guard Preferences.shared.suggestReplies, suggestions[m.id] == nil, !suggesting.contains(m.id) else { return }
        suggesting.insert(m.id)
        let me = account(m.account)?.name ?? "me"
        Task {
            let replies = await Writer.shared.replies(to: m, myName: me)
            suggestions[m.id] = replies
            suggesting.remove(m.id)
        }
    }

    func isSuggesting(_ id: String) -> Bool { suggesting.contains(id) }

    func forward() {
        guard let m = thread.last, let account = account(m.account) else { return }
        composing = Draft.forward(m, account: account)
    }

    /// Every address Mailer can send from, across all accounts.
    var senders: [(account: String, from: SendAs)] {
        accounts.flatMap { a in
            (a.sendAs.isEmpty ? [SendAs(email: a.email, name: a.name ?? "", isDefault: true)] : a.sendAs).map { (a.email, $0) }
        }
    }

    /// Saves a draft to the provider (or locally in demo mode) and immediately
    /// updates the local store so it shows up in Drafts without waiting for sync.
    @discardableResult
    func saveDraft(_ draft: Draft, replyToRemoteID: String? = nil) async throws -> Message {
        let existingRemote = draft.savedMessageID.flatMap { store.remoteID(for: $0) }
        var effectiveDraft = draft
        if effectiveDraft.remoteDraftID == nil, let id = draft.savedMessageID {
            effectiveDraft.remoteDraftID = store.remoteDraftID(for: id)
        }
        let saved: SavedDraft?
        if isDemo {
            saved = SavedDraft(remoteID: existingRemote ?? "demo-draft-\(draft.id.uuidString.lowercased())",
                               threadID: draft.threadID, draftID: nil)
        } else {
            saved = try await provider(draft.account).saveDraft(effectiveDraft, replyToRemoteID: replyToRemoteID,
                                                                replacingRemoteID: existingRemote)
        }
        let message = store.saveLocalDraft(effectiveDraft, remoteID: saved?.remoteID,
                                           threadID: saved?.threadID ?? draft.threadID, draftID: saved?.draftID)
        scheduleReload()
        return message
    }

    /// Saves the draft currently open in `ComposeView` and closes the editor.
    func saveCurrentDraft(_ draft: Draft) {
        composing = nil
        Task {
            do {
                _ = try await saveDraft(draft)
                toast = Toast(text: "Saved to Drafts")
            } catch {
                Log.error("saving draft for \(draft.account) failed", error)
                self.error = "Couldn't save draft: \(error.localizedDescription)"
                self.composing = draft
            }
        }
    }

    /// Discards the open draft; if it was saved in Drafts, removes it locally
    /// and on the provider too.
    func discardDraft(_ draft: Draft) {
        composing = nil
        guard let savedID = draft.savedMessageID else { return }
        let remoteID = store.remoteID(for: savedID)
        let draftID = draft.remoteDraftID ?? store.remoteDraftID(for: savedID)
        store.delete(ids: [savedID])
        scheduleReload()
        guard !isDemo, let remoteID else { return }
        Task {
            try? await provider(draft.account).deleteDraft(remoteID: remoteID, draftID: draftID)
        }
    }

    /// Sends after a 5-second window in which Undo takes it back.
    func send(_ draft: Draft) {
        composing = nil
        let id = draft.id
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.pendingSends[id] = nil
            let savedID = draft.savedMessageID
            let savedRemoteID = savedID.flatMap { self.store.remoteID(for: $0) }
            let savedDraftID = draft.remoteDraftID ?? savedID.flatMap { self.store.remoteDraftID(for: $0) }
            if self.isDemo {
                if let savedID { self.store.delete(ids: [savedID]); self.scheduleReload() }
                self.toast = Toast(text: "Sent")
                return
            }
            do {
                let mime = try draft.mime()
                try await self.provider(draft.account).send(mime, threadID: draft.threadID)
                if let savedID {
                    self.store.delete(ids: [savedID])
                    self.scheduleReload()
                    if let savedRemoteID {
                        try? await self.provider(draft.account).deleteDraft(remoteID: savedRemoteID, draftID: savedDraftID)
                    }
                }
                self.toast = Toast(text: "Sent")
                await SyncEngine.shared.sync(draft.account)
            } catch {
                Log.error("sending from \(draft.account) failed", error)
                self.error = "Couldn't send: \(error.localizedDescription)"
                self.composing = draft
            }
        }
        pendingSends[id] = task
        toast = Toast(text: "Sending…") { [weak self] in
            task.cancel()
            self?.pendingSends[id] = nil
            self?.composing = draft
        }
    }

    // MARK: Attachments

    /// An attachment's bytes, fetched from the provider.
    func attachmentData(_ a: Attachment, of m: Message) async throws -> Data {
        if isDemo { return Data("Demo attachment".utf8) }
        guard let remoteID = store.remoteID(for: m.id) else {
            throw MailerError("\(a.filename) can't be downloaded.")
        }
        return try await provider(m.account).attachmentData(a, remoteID: remoteID)
    }

    // MARK: Export for AI

    /// Shows the Export for AI sheet for the open thread.
    var exportingThread = false

    /// The open thread, ready to export; the owner's addresses (every
    /// account and send-as address) are marked "(me)".
    func threadExport() -> ThreadExport {
        let me = Set(accounts.flatMap { [$0.email] + $0.sendAs.map(\.email) }.map { $0.lowercased() })
        return ThreadExport(thread: thread, me: me)
    }

    var currentThreadID: String? {
        if let id = composing?.threadID, !id.isEmpty { return id }
        if let id = thread.last?.threadID, !id.isEmpty { return id }
        return nil
    }

    var currentMessageID: String? {
        if let id = composing?.savedMessageID, !id.isEmpty { return id }
        if let id = thread.last?.id, !id.isEmpty { return id }
        return nil
    }

    func copyThreadID(_ threadID: String) {
        guard !threadID.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(threadID, forType: .string)
        toast = Toast(text: "Copied thread ID")
    }

    func copyMessageID(_ messageID: String) {
        guard !messageID.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(messageID, forType: .string)
        toast = Toast(text: "Copied message ID")
    }

    func copyCurrentThreadID() {
        guard let id = currentThreadID else { return }
        copyThreadID(id)
    }

    func copyCurrentMessageID() {
        guard let id = currentMessageID else { return }
        copyMessageID(id)
    }

    // MARK: Local MCP server

    func syncMCPServer() {
        let prefs = Preferences.shared
        guard prefs.mcpEnabled else {
            MCPServer.shared.stop()
            mcpRunning = false
            mcpActivePort = 0
            mcpError = nil
            return
        }
        let port = prefs.mcpPort
        let token = MCPServer.currentToken()
        let service = MCPService(backend: .live(model: self, prefs: prefs))
        Task {
            do {
                let bound = try await MCPServer.shared.start(port: port, token: token, service: service)
                self.mcpRunning = true
                self.mcpActivePort = bound
                self.mcpError = nil
            } catch {
                self.mcpRunning = false
                self.mcpActivePort = 0
                self.mcpError = error.localizedDescription
            }
        }
    }

    @discardableResult
    func regenerateMCPToken() -> String {
        let token = MCPServer.regenerateToken()
        MCPServer.shared.updateToken(token)
        toast = Toast(text: "MCP token regenerated")
        return token
    }

    /// Called when an external AI client creates or updates a draft via MCP.
    /// Never interrupts an email you're already writing; shows a clickable
    /// toast and macOS notification to open and review it.
    func notifyExternalDraft(_ message: Message) {
        let label = message.subject.isEmpty ? "(no subject)" : message.subject
        toast = Toast(text: "Draft ready: \(label)", actionTitle: "Open draft") { [weak self] in
            self?.openDraft(account: message.account, messageID: message.id)
        }
        Notifier.shared.postDraftReady(account: message.account, messageID: message.id,
                                       subject: message.subject, snippet: message.snippet)
    }

    func openAttachment(_ a: Attachment, of m: Message) {
        Task {
            do {
                let data = try await attachmentData(a, of: m)
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Mailer/\(m.id)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let url = dir.appendingPathComponent(a.filename.isEmpty ? "attachment" : a.filename)
                try data.write(to: url)
                NSWorkspace.shared.open(url)
            } catch {
                Log.error("opening an attachment failed", error)
                self.error = "Couldn't open \(a.filename): \(error.localizedDescription)"
            }
        }
    }
}
