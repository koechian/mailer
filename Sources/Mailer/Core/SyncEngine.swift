import Foundation

/// Keeps the Mac's copy of each account in step with its provider.
///
/// The providers (`MailProvider`) know how to talk to Gmail, iCloud or
/// Microsoft; this decides when they are asked, and makes sure the same
/// account never runs two syncs at once: calls that arrive while one is
/// running are folded into a single re-run. It also keeps one live
/// connection per account, and pauses an account its provider asked to slow
/// down.
actor SyncEngine {

    static let shared = SyncEngine()

    struct ImportProgress: Sendable { var done: Int; var total: Int }

    private var events = SyncEvents()
    private let store = Store.shared
    private var running: Set<String> = []
    private var rerun: Set<String> = []
    private var watchers: [String: Task<Void, Never>] = [:]
    /// Accounts their provider told to slow down, and until when (2026-11-12:
    /// a burst of downloads hit Gmail's per-user limit; polling on every 5 s
    /// kept it there).
    private var pausedUntil: [String: Date] = [:]

    func setHandlers(onNewMail: @escaping @Sendable ([Message]) async -> Void,
                     onStoreChanged: @escaping @Sendable () async -> Void) {
        events = SyncEvents(storeChanged: onStoreChanged, mailArrived: onNewMail)
    }

    private func provider(_ email: String) -> any MailProvider {
        MailProviders.make(email, events: events)
    }

    /// Paused when the provider asked to slow down, and whenever the account
    /// has no sign-in: without one every attempt fails, and the 5-second
    /// check logged two failures every 5 s until it was signed in again
    /// (2026-11-27).
    private func isPaused(_ provider: any MailProvider) async -> Bool {
        guard await provider.isSignedIn() else { return true }
        if let until = pausedUntil[provider.account], until > Date() { return true }
        pausedUntil[provider.account] = nil
        return false
    }

    private func pause(_ email: String, _ error: ProviderError) {
        guard pausedUntil[email] == nil else { return }
        pausedUntil[email] = Date().addingTimeInterval(60)
        Log.warning("\(email): \(error.localizedDescription) Pausing this account for 60 s.")
    }

    // MARK: Accounts

    /// Pins the starting point for a freshly signed-in Gmail account. Nothing
    /// older is fetched here.
    func connect(_ profile: GoogleProfile) async throws -> Account {
        try await GmailProvider.connect(profile)
    }

    func startLive(for emails: [String]) async {
        for email in emails where watchers[email] == nil {
            let provider = provider(email)
            watchers[email] = Task { await provider.watch { [weak self] in await self?.sync(email) } }
        }
        for (email, watcher) in watchers where !emails.contains(email) {
            watcher.cancel()
            watchers[email] = nil
        }
    }

    func stopLive(_ email: String) async {
        watchers[email]?.cancel()
        watchers[email] = nil
    }

    // MARK: Sync

    /// Applies everything the provider changed since the account's sync
    /// position.
    func sync(_ email: String) async {
        let provider = provider(email)
        if await isPaused(provider) { return }
        if running.contains(email) { rerun.insert(email); return }
        running.insert(email)
        defer { running.remove(email) }
        repeat {
            rerun.remove(email)
            do { try await provider.synchronise() }
            catch let error as ProviderError { pause(email, error); return }
            catch {
                Log.error("sync \(email) failed", error)
            }
        } while rerun.contains(email)
    }

    func syncAll() async {
        for account in store.accounts() { await sync(account.email) }
    }

    /// Compares the Mac's Inbox with the provider's and repairs any
    /// difference. Runs at launch, on wake and every two minutes.
    func reconcile(_ email: String) async {
        let provider = provider(email)
        if await isPaused(provider) { return }
        do { try await provider.reconcile() }
        catch let error as ProviderError { pause(email, error) }
        catch { Log.error("reconcile \(email) failed", error) }
    }

    func reconcileAll() async {
        for account in store.accounts() { await reconcile(account.email) }
    }

    /// Downloads older mail received after `since` (everything when nil),
    /// skipping what is already on the Mac. Runs in the background; new mail
    /// keeps arriving while it works.
    @discardableResult
    func importMessages(_ email: String, since: Date?, progress: (@Sendable (ImportProgress) async -> Void)?) async throws -> Int {
        try await provider(email).importMessages(since: since, progress: progress)
    }

    /// Fetches a whole conversation on demand (opening an older thread).
    func completeThread(_ threadID: String, email: String) async {
        do { try await provider(email).completeThread(threadID) }
        catch { Log.warning("completing a thread for \(email) failed — \(error.localizedDescription)") }
    }

    /// Searches connected provider(s) on the server for older or unimported mail
    /// matching `query`, saving any new matches into the local store.
    func searchRemote(_ query: SearchQuery, accounts: [String], limit: Int = 40) async throws -> Int {
        var added = 0
        var lastError: Error?
        for email in accounts {
            let provider = provider(email)
            if await isPaused(provider) { continue }
            do {
                added += try await provider.searchRemote(query, limit: limit)
            } catch let error as ProviderError {
                pause(email, error)
                lastError = error
            } catch {
                Log.warning("remote search for \(email) failed — \(error.localizedDescription)")
                lastError = error
            }
        }
        if added == 0, let lastError { throw lastError }
        return added
    }
}
